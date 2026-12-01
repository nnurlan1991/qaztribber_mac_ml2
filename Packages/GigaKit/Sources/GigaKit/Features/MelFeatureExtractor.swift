import Accelerate
import Foundation

/// Параметры признаков из manifest (порт `gigaam.preprocess.FeatureExtractor`).
public struct FeatureParams: Codable, Sendable, Equatable {
    public var sampleRate: Int
    public var nMels: Int
    public var hopLength: Int
    public var winLength: Int
    public var nFFT: Int
    public var center: Bool
    public var melScale: String
    public var melNorm: String?
    public var window: String
    public var power: Double
    public var fMin: Double
    public var fMax: Double?
    public var clampMin: Double
    public var clampMax: Double

    public init(sampleRate: Int, nMels: Int, hopLength: Int, winLength: Int, nFFT: Int, center: Bool,
                melScale: String, melNorm: String?, window: String, power: Double, fMin: Double,
                fMax: Double?, clampMin: Double, clampMax: Double) {
        self.sampleRate = sampleRate; self.nMels = nMels; self.hopLength = hopLength
        self.winLength = winLength; self.nFFT = nFFT; self.center = center; self.melScale = melScale
        self.melNorm = melNorm; self.window = window; self.power = power; self.fMin = fMin
        self.fMax = fMax; self.clampMin = clampMin; self.clampMax = clampMax
    }

    enum CodingKeys: String, CodingKey {
        case sampleRate = "sample_rate", nMels = "n_mels", hopLength = "hop_length"
        case winLength = "win_length", nFFT = "n_fft", center, melScale = "mel_scale"
        case melNorm = "mel_norm", window, power, fMin = "f_min", fMax = "f_max"
        case clampMin = "clamp_min", clampMax = "clamp_max"
    }
}

/// Лог-мел признаки на vDSP: STFT с окном Ханна (periodic), |X|^2, мел-фильтры HTK, log(clamp).
/// Выход: массив кадров в порядке [mel][frame] (как тензор `[n_mels, frames]` в PyTorch).
public final class MelFeatureExtractor: @unchecked Sendable {
    public let params: FeatureParams
    private let window: [Float]
    private let filterbank: [Float]  // [nMels][nFreqs]
    private let nFreqs: Int
    private let dft: vDSP.DiscreteFourierTransform<Float>

    public init(params: FeatureParams) {
        precondition(params.window == "hann", "Поддерживается только окно Ханна")
        precondition(params.power == 2, "Поддерживается только power = 2")
        precondition(params.melNorm == nil, "Нормировка мел-фильтров не поддерживается")
        self.params = params
        nFreqs = params.nFFT / 2 + 1
        // torch.hann_window(win_length, periodic=True), дополненное нулями до n_fft по центру.
        var w = [Float](repeating: 0, count: params.nFFT)
        let offset = (params.nFFT - params.winLength) / 2
        for i in 0..<params.winLength {
            w[offset + i] = Float(0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(params.winLength)))
        }
        window = w
        filterbank = Self.melFilterbank(
            nFreqs: params.nFFT / 2 + 1, fMin: params.fMin,
            fMax: params.fMax ?? Double(params.sampleRate / 2),
            nMels: params.nMels, sampleRate: params.sampleRate, htk: params.melScale == "htk")
        do {
            dft = try vDSP.DiscreteFourierTransform(previous: nil, count: params.nFFT, direction: .forward,
                                                    transformType: .complexReal, ofType: Float.self)
        } catch {
            fatalError("vDSP не поддерживает n_fft = \(params.nFFT)")
        }
    }

    /// Число кадров для `count` сэмплов.
    public func frameCount(samples count: Int) -> Int {
        if params.center { return count / params.hopLength + 1 }
        guard count >= params.nFFT else { return 0 }
        return (count - params.nFFT) / params.hopLength + 1
    }

    /// Признаки `[nMels * frames]` в порядке mel-major и число кадров.
    public func compute(_ samples: [Float]) -> (features: [Float], frames: Int) {
        let signal: [Float]
        if params.center {
            signal = Self.reflectPad(samples, pad: params.nFFT / 2)
        } else {
            signal = samples
        }
        let frames = signal.count >= params.nFFT ? (signal.count - params.nFFT) / params.hopLength + 1 : 0
        var out = [Float](repeating: 0, count: params.nMels * frames)
        guard frames > 0 else { return (out, 0) }

        let n = params.nFFT
        let half = n / 2
        var frame = [Float](repeating: 0, count: n)
        var evens = [Float](repeating: 0, count: half)
        var odds = [Float](repeating: 0, count: half)
        var outReal = [Float](repeating: 0, count: half)
        var outImag = [Float](repeating: 0, count: half)
        var power = [Float](repeating: 0, count: nFreqs)
        var mel = [Float](repeating: 0, count: params.nMels)
        let lo = Float(params.clampMin), hi = Float(params.clampMax)

        signal.withUnsafeBufferPointer { sig in
            for t in 0..<frames {
                let start = t * params.hopLength
                vDSP.multiply(UnsafeBufferPointer(rebasing: sig[start..<(start + n)]), window, result: &frame)
                for i in 0..<half {
                    evens[i] = frame[2 * i]
                    odds[i] = frame[2 * i + 1]
                }
                dft.transform(inputReal: evens, inputImaginary: odds, outputReal: &outReal, outputImaginary: &outImag)
                // vDSP возвращает 2·X; DC в real[0], Найквист в imag[0].
                power[0] = (outReal[0] * 0.5) * (outReal[0] * 0.5)
                power[half] = (outImag[0] * 0.5) * (outImag[0] * 0.5)
                for k in 1..<half {
                    let re = outReal[k] * 0.5, im = outImag[k] * 0.5
                    power[k] = re * re + im * im
                }
                filterbank.withUnsafeBufferPointer { fb in
                    power.withUnsafeBufferPointer { p in
                        mel.withUnsafeMutableBufferPointer { m in
                            cblas_sgemv(CblasRowMajor, CblasNoTrans, Int32(params.nMels), Int32(nFreqs), 1,
                                        fb.baseAddress, Int32(nFreqs), p.baseAddress, 1, 0, m.baseAddress, 1)
                        }
                    }
                }
                for j in 0..<params.nMels {
                    out[j * frames + t] = logf(min(max(mel[j], lo), hi))
                }
            }
        }
        return (out, frames)
    }

    static func reflectPad(_ x: [Float], pad: Int) -> [Float] {
        guard x.count > pad else { return x }
        var out = [Float]()
        out.reserveCapacity(x.count + 2 * pad)
        for i in stride(from: pad, through: 1, by: -1) { out.append(x[i]) }
        out.append(contentsOf: x)
        for i in 0..<pad { out.append(x[x.count - 2 - i]) }
        return out
    }

    /// Порт `torchaudio.functional.melscale_fbanks` (norm=None). Возвращает [nMels][nFreqs].
    static func melFilterbank(nFreqs: Int, fMin: Double, fMax: Double, nMels: Int, sampleRate: Int, htk: Bool) -> [Float] {
        func hzToMel(_ f: Double) -> Double {
            if htk { return 2595 * log10(1 + f / 700) }
            let fSp = 200.0 / 3, minLogHz = 1000.0, minLogMel = minLogHz / fSp, logstep = log(6.4) / 27
            return f >= minLogHz ? minLogMel + log(f / minLogHz) / logstep : f / fSp
        }
        func melToHz(_ m: Double) -> Double {
            if htk { return 700 * (pow(10, m / 2595) - 1) }
            let fSp = 200.0 / 3, minLogHz = 1000.0, minLogMel = minLogHz / fSp, logstep = log(6.4) / 27
            return m >= minLogMel ? minLogHz * exp(logstep * (m - minLogMel)) : fSp * m
        }
        let allFreqs = (0..<nFreqs).map { Double(sampleRate / 2) * Double($0) / Double(nFreqs - 1) }
        let mMin = hzToMel(fMin), mMax = hzToMel(fMax)
        let fPts = (0..<(nMels + 2)).map { melToHz(mMin + (mMax - mMin) * Double($0) / Double(nMels + 1)) }
        var fb = [Float](repeating: 0, count: nMels * nFreqs)
        for m in 0..<nMels {
            let fDiffDown = fPts[m + 1] - fPts[m]
            let fDiffUp = fPts[m + 2] - fPts[m + 1]
            for k in 0..<nFreqs {
                let down = (allFreqs[k] - fPts[m]) / fDiffDown
                let up = (fPts[m + 2] - allFreqs[k]) / fDiffUp
                fb[m * nFreqs + k] = Float(max(0, min(down, up)))
            }
        }
        return fb
    }
}
