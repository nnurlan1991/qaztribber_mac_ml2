import Foundation

/// Параметры VAD из manifest.
public struct VADConfig: Codable, Sendable {
    public var file: String
    public var features: FeatureParams
    public var subsamplingFactor: Int
    public var windowSec: Double

    enum CodingKeys: String, CodingKey {
        case file, features, subsamplingFactor = "subsampling_factor", windowSec = "window_sec"
    }

    public init(file: String, features: FeatureParams, subsamplingFactor: Int, windowSec: Double) {
        self.file = file; self.features = features
        self.subsamplingFactor = subsamplingFactor; self.windowSec = windowSec
    }

    public var stepSec: Double { Double(subsamplingFactor * features.hopLength) / Double(features.sampleRate) }
}

/// Порт `gigaam.vad_utils`: вероятности речи по независимым окнам 10 с и сегментация длинных записей.
public final class VoiceActivityDetector: @unchecked Sendable {
    public let config: VADConfig
    private let session: OnnxSession
    private let mel: MelFeatureExtractor
    public var batchSize = 32

    public init(config: VADConfig, directory: URL) throws {
        self.config = config
        session = try OnnxSession(path: directory.appendingPathComponent(config.file), provider: .cpu, threads: 2)
        mel = MelFeatureExtractor(params: config.features)
    }

    /// Вероятности речи с шагом `stepSec` (порт `speech_probabilities`).
    public func speechProbabilities(_ audio: [Float], isCancelled: () -> Bool = { false }) throws -> [Float] {
        let p = config.features
        let minSamples = p.center ? p.nFFT / 2 + 1 : p.nFFT
        if audio.count < minSamples { return [] }
        precondition(!p.center && p.nFFT == p.winLength, "VAD ожидает center=False и n_fft == win_length")
        let frames = mel.frameCount(samples: audio.count)
        let hop = p.hopLength
        let stepSamples = config.subsamplingFactor * hop
        let windowSteps = Int((config.windowSec * Double(p.sampleRate) / Double(stepSamples)).rounded(.toNearestOrEven))
        let window = windowSteps * config.subsamplingFactor
        let complete = frames / window
        let tailFrames = frames % window
        let nMels = p.nMels

        func featureFrames(_ start: Int, _ count: Int) -> [Float] {
            let s = start * hop
            let n = (count - 1) * hop + p.nFFT
            let slice = Array(audio[s..<min(audio.count, s + n)])
            return mel.compute(slice).features
        }

        var probs: [Float] = []
        probs.reserveCapacity(frames / config.subsamplingFactor + 1)
        var begin = 0
        while begin < complete {
            if isCancelled() { throw CancellationError() }
            let batch = min(batchSize, complete - begin)
            let count = batch * window
            let features = featureFrames(begin * window, count)  // [nMels][count]
            var input = [Float](repeating: 0, count: batch * nMels * window)
            for b in 0..<batch {
                for m in 0..<nMels {
                    let src = m * count + b * window
                    let dst = (b * nMels + m) * window
                    input.replaceSubrange(dst..<(dst + window), with: features[src..<(src + window)])
                }
            }
            let out = try session.run([
                "features": Tensor(float: input, shape: [batch, nMels, window]),
                "lengths": Tensor(int64: [Int64](repeating: Int64(window), count: batch), shape: [batch]),
            ])
            probs.append(contentsOf: out["logits"]!.floats.map(Self.sigmoid))
            begin += batch
        }
        if tailFrames > 0 {
            let features = featureFrames(complete * window, tailFrames)
            let out = try session.run([
                "features": Tensor(float: features, shape: [1, nMels, tailFrames]),
                "lengths": Tensor(int64: [Int64(tailFrames)], shape: [1]),
            ])
            probs.append(contentsOf: out["logits"]!.floats.map(Self.sigmoid))
        }
        return probs
    }

    static func sigmoid(_ x: Float) -> Float { 1 / (1 + expf(-x)) }
}

/// Параметры сегментации, значения по умолчанию как в `transcribe_longform`.
public struct SegmentationOptions: Sendable {
    public var mergeGap = 0.7
    public var pad = 0.2
    public var strictLimitDuration = 30.0
    public var threshold: Float = 0.5
    public var negThreshold: Float = 0.35
    public var minSpeechDuration = 0.1
    public var minSilenceDuration = 0.1
    public init() {}
}

public enum Segmentation {
    /// Порт `speech_timestamps`.
    public static func speechTimestamps(probs: [Float], stepSec: Double, duration: Double, options o: SegmentationOptions) -> [(Double, Double)] {
        let minSilenceSteps = Int((o.minSilenceDuration / stepSec - 1e-9).rounded(.up))
        let stepsPerSec = 1 / stepSec
        var speeches: [(Double, Double)] = []
        var triggered = false, start = 0
        var tempEnd: Int?
        for (step, prob) in probs.enumerated() {
            if prob >= o.threshold {
                tempEnd = nil
                if !triggered { triggered = true; start = step }
                continue
            }
            if prob < o.negThreshold && triggered {
                if tempEnd == nil { tempEnd = step }
                if step - tempEnd! + 1 < minSilenceSteps { continue }
                if Double(tempEnd! - start) * stepSec > o.minSpeechDuration {
                    speeches.append((Double(start) / stepsPerSec, Double(tempEnd!) / stepsPerSec))
                }
                tempEnd = nil
                triggered = false
            }
        }
        if triggered && duration - Double(start) / stepsPerSec > o.minSpeechDuration {
            speeches.append((Double(start) / stepsPerSec, duration))
        }
        return speeches
    }

    /// Порт `_min_prob_cuts`.
    static func minProbCuts(start: Double, end: Double, probs: [Float], stepsPerSec: Double, limit: Double, margin: Double) -> [Double] {
        if end - start <= limit { return [] }
        let parts = Int(((end - start) / limit).rounded(.up))
        let lo = Int(((start + margin) * stepsPerSec - 1e-9).rounded(.up))
        let hi = Int(((end - margin) * stepsPerSec - 1e-9).rounded(.up))
        var steps: [Int] = []
        if lo < hi {
            for k in lo..<hi {
                let t = Double(k) / stepsPerSec
                if Int(((t - start) / limit).rounded(.up)) + Int(((end - t) / limit).rounded(.up)) == parts {
                    steps.append(k)
                }
            }
        }
        if steps.isEmpty {
            return (1..<parts).map { start + (end - start) * Double($0) / Double(parts) }
        }
        // min по вероятности, при равенстве первый (как Python min).
        var best = steps[0]
        for k in steps where k < probs.count && probs[k] < probs[best] { best = k }
        let cut = Double(best) / stepsPerSec
        return minProbCuts(start: start, end: cut, probs: probs, stepsPerSec: stepsPerSec, limit: limit, margin: margin)
            + [cut]
            + minProbCuts(start: cut, end: end, probs: probs, stepsPerSec: stepsPerSec, limit: limit, margin: margin)
    }

    /// Порт `segment_audio_file`: границы сегментов в секундах.
    public static func boundaries(probs: [Float], stepSec: Double, total: Double, options o: SegmentationOptions) -> [(Double, Double)] {
        let speech = speechTimestamps(probs: probs, stepSec: stepSec, duration: total, options: o)
        let inner = o.strictLimitDuration - max(2 * o.pad, o.mergeGap) - 1e-3
        let margin = 0.1 * o.strictLimitDuration
        var segs: [(Double, Double)] = []
        for (start, end) in speech {
            let cuts = minProbCuts(start: start, end: end, probs: probs, stepsPerSec: 1 / stepSec, limit: inner, margin: margin)
            let edges = [start] + cuts + [end]
            for i in 0..<(edges.count - 1) { segs.append((edges[i], edges[i + 1])) }
        }
        var groups: [(Int, Int)] = []
        for q in 0..<segs.count {
            if !groups.isEmpty && segs[q].0 - segs[q - 1].1 <= o.mergeGap + 1e-9 {
                groups[groups.count - 1].1 = q
            } else {
                groups.append((q, q))
            }
        }
        var result: [(Double, Double)] = []
        for (i, j) in groups {
            var start = max(0, segs[i].0 - o.pad)
            let end = min(total, segs[j].1 + o.pad)
            var k = i
            while end - start > o.strictLimitDuration + 1e-9 {
                var cands: [(Double, Double, Int)] = []
                for m in k..<j {
                    let mid = (segs[m].1 + segs[m + 1].0) / 2
                    if mid - start > o.strictLimitDuration + 1e-9 { break }
                    cands.append((segs[m + 1].0 - segs[m].1, mid, m))
                }
                guard let best = cands.max(by: { a, b in
                    a.0 != b.0 ? a.0 < b.0 : (a.1 != b.1 ? a.1 < b.1 : a.2 < b.2)
                }) else { break }
                result.append((start, best.1))
                start = best.1
                k = best.2 + 1
            }
            result.append((start, end))
        }
        return result
    }
}
