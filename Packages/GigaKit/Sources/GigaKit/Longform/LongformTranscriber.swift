import Foundation

public struct Segment: Codable, Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var text: String
    public var words: [Word]?
    public init(start: Double, end: Double, text: String, words: [Word]?) {
        self.start = start; self.end = end; self.text = text; self.words = words
    }
}

/// Результат распознавания одной головы.
public struct HeadTranscript: Codable, Sendable, Equatable {
    public var segments: [Segment]
    public var text: String { segments.map(\.text).filter { !$0.isEmpty }.joined(separator: " ") }
    public init(segments: [Segment]) { self.segments = segments }
}

/// Результат распознавания: обе головы (`e2e`, `raw`).
public struct Transcript: Codable, Sendable, Equatable {
    public var heads: [String: HeadTranscript]
    public var language: String
    public var duration: Double
    public init(heads: [String: HeadTranscript], language: String, duration: Double) {
        self.heads = heads; self.language = language; self.duration = duration
    }
    public func text(_ head: String) -> String { heads[head]?.text ?? "" }
}

/// Управление долгой задачей: пауза, отмена, прогресс.
public protocol TaskControl: Sendable {
    /// Вызывается между сегментами; может ждать (пауза, приоритет диктовки) или бросить CancellationError.
    func checkpoint() async throws
    func progress(processedSec: Double, totalSec: Double) async
    /// Этапы распознавания для строки состояния. Реализация по умолчанию ничего не делает.
    func stage(_ stage: TranscribeStage) async
}

public extension TaskControl {
    func stage(_ stage: TranscribeStage) async {}
}

/// Этап распознавания длинной записи.
public enum TranscribeStage: Sendable, Equatable {
    /// Поиск речи (VAD) в записи длиной `totalSec`.
    case detectingSpeech(totalSec: Double)
    /// Запись разбита на `count` фрагментов (для коротких записей один фрагмент без VAD).
    case segmented(count: Int, totalSec: Double)
    /// Распознаётся фрагмент `index` (с 1) из `count`, границы в секундах.
    case segment(index: Int, count: Int, start: Double, end: Double)
}

/// Порт `transcribe_longform`: VAD-сегментация, затем распознавание каждого сегмента с полным контекстом.
public enum LongformTranscriber {
    public static let longformThresholdSec = 30.0

    /// Короткий фрагмент целиком (порт `transcribe` с полным контекстом).
    public static func recognizeSegment(model: GigaModel, samples: [Float], language: String, wordTimestamps: Bool,
                                        offset: Double = 0, start: Double = 0, end: Double? = nil) throws -> [String: Segment] {
        let recognizer = try StreamingRecognizer(model: model, language: language, futureContextMs: nil, wordTimestamps: false)
        _ = try recognizer.transcribePartial(samples, final: true)
        var result: [String: Segment] = [:]
        for name in model.headNames {
            let (tokens, frames) = recognizer.decoded(head: name)
            let tokenizer = model.heads[name]!.tokenizer
            var words: [Word]?
            if wordTimestamps {
                // Шаг кадров как compute_frame_shift: длительность / число кадров энкодера.
                let encFrames = max(1, recognizer.encodedFrames)
                let shift = Double(samples.count) / Double(model.manifest.features.sampleRate) / Double(encFrames)
                words = framesToWords(tokenizer: tokenizer, tokens: tokens, frames: frames, frameShift: shift).map {
                    Word(text: $0.text, start: (($0.start + offset) * 1000).rounded() / 1000,
                         end: (($0.end + offset) * 1000).rounded() / 1000)
                }
            }
            result[name] = Segment(start: start, end: end ?? Double(samples.count) / 16_000,
                                   text: tokenizer.decode(tokens), words: words)
        }
        return result
    }

    public static func transcribe(model: GigaModel, samples: [Float], language: String, wordTimestamps: Bool = true,
                                  options: SegmentationOptions = SegmentationOptions(),
                                  control: TaskControl? = nil) async throws -> Transcript {
        let sr = Double(model.manifest.features.sampleRate)
        let total = Double(samples.count) / sr
        var heads: [String: [Segment]] = Dictionary(uniqueKeysWithValues: model.headNames.map { ($0, []) })

        let boundaries: [(Double, Double)]
        if total <= longformThresholdSec {
            boundaries = samples.isEmpty ? [] : [(0, total)]
        } else {
            try await control?.checkpoint()
            await control?.stage(.detectingSpeech(totalSec: total))
            let vad = try model.vad()
            let probs = try vad.speechProbabilities(samples)
            boundaries = Segmentation.boundaries(probs: probs, stepSec: vad.config.stepSec, total: total, options: options)
        }
        await control?.stage(.segmented(count: boundaries.count, totalSec: total))
        await control?.progress(processedSec: 0, totalSec: total)
        for (i, (start, end)) in boundaries.enumerated() {
            try await control?.checkpoint()
            await control?.stage(.segment(index: i + 1, count: boundaries.count, start: start, end: end))
            let lo = Int((start * sr).rounded(.toNearestOrEven))
            let hi = min(samples.count, Int((end * sr).rounded(.toNearestOrEven)))
            guard hi > lo else { continue }
            let piece = Array(samples[lo..<hi])
            let segments = try recognizeSegment(model: model, samples: piece, language: language,
                                                wordTimestamps: wordTimestamps, offset: start, start: start, end: end)
            for (name, segment) in segments { heads[name, default: []].append(segment) }
            await control?.progress(processedSec: end, totalSec: total)
        }
        await control?.progress(processedSec: total, totalSec: total)
        return Transcript(heads: heads.mapValues { HeadTranscript(segments: $0) }, language: language, duration: total)
    }
}
