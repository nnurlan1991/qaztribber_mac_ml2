@preconcurrency import AVFoundation

/// Преобразует PCM-буферы любого формата во Float32 16 кГц моно через `AVAudioConverter`.
public final class Resampler: @unchecked Sendable {
    public static let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    private let converter: AVAudioConverter?
    private let inputFormat: AVAudioFormat

    public init(inputFormat: AVAudioFormat) throws {
        self.inputFormat = inputFormat
        let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputFormat.sampleRate,
                                 channels: 1, interleaved: false)!
        if mono.sampleRate == Self.targetFormat.sampleRate {
            converter = nil
        } else {
            guard let c = AVAudioConverter(from: mono, to: Self.targetFormat) else {
                throw AudioError.unsupportedFormat("\(inputFormat)")
            }
            c.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            c.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
            converter = c
        }
    }

    /// Конвертирует один буфер. `final = true` сбрасывает остаток в конвертере.
    public func convert(_ buffer: AVAudioPCMBuffer, final: Bool = false) throws -> [Float] {
        let source = try downmix(buffer)
        guard let converter else {
            return Array(UnsafeBufferPointer(start: source.floatChannelData![0], count: Int(source.frameLength)))
        }
        let ratio = Self.targetFormat.sampleRate / source.format.sampleRate
        let capacity = AVAudioFrameCount(Double(source.frameLength) * ratio) + 4096
        var result: [Float] = []
        var consumed = false
        while true {
            guard let out = AVAudioPCMBuffer(pcmFormat: Self.targetFormat, frameCapacity: capacity) else { break }
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, inputStatus in
                if consumed {
                    inputStatus.pointee = final ? .endOfStream : .noDataNow
                    return nil
                }
                consumed = true
                inputStatus.pointee = .haveData
                return source
            }
            if let error { throw AudioError.decodeFailed(error.localizedDescription) }
            if out.frameLength > 0 {
                result.append(contentsOf: UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
            }
            if status == .endOfStream || status == .inputRanDry || status == .error { break }
            if out.frameLength == 0 { break }
        }
        if final { converter.reset() }
        return result
    }

    private var monoFormat: AVAudioFormat?

    /// Сводит каналы к моно усреднением (как ffmpeg) в формате Float32 исходной частоты.
    private func downmix(_ buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        let fmt = buffer.format
        if fmt.channelCount == 1 && fmt.commonFormat == .pcmFormatFloat32 && !fmt.isInterleaved {
            return buffer
        }
        // Сначала в Float32 неинтерливный с теми же каналами.
        let floatFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: fmt.sampleRate,
                                        channels: fmt.channelCount, interleaved: false)!
        var floatBuffer = buffer
        if fmt != floatFormat {
            guard let c = AVAudioConverter(from: fmt, to: floatFormat),
                  let b = AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: buffer.frameLength) else {
                throw AudioError.unsupportedFormat("\(fmt)")
            }
            try c.convert(to: b, from: buffer)
            floatBuffer = b
        }
        let channels = Int(floatFormat.channelCount)
        let frames = Int(floatBuffer.frameLength)
        let mono = monoFormat ?? AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: fmt.sampleRate, channels: 1, interleaved: false)!
        monoFormat = mono
        guard let out = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(frames)) else {
            throw AudioError.unsupportedFormat("\(fmt)")
        }
        out.frameLength = AVAudioFrameCount(frames)
        let dst = out.floatChannelData![0]
        let src = floatBuffer.floatChannelData!
        let scale = 1 / Float(channels)
        for i in 0..<frames {
            var sum: Float = 0
            for c in 0..<channels { sum += src[c][i] }
            dst[i] = sum * scale
        }
        return out
    }
}
