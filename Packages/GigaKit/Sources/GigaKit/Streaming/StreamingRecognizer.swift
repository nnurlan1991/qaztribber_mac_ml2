import Foundation

/// Частичный результат одной головы.
public struct PartialResult: Sendable, Equatable {
    /// Новый подтверждённый текст с прошлого вызова.
    public var text: String
    /// Весь подтверждённый текст с начала высказывания.
    public var confirmed: String
    /// Черновик: незаконченное последнее слово (показывается приглушённо).
    public var draft: String
    /// Новые законченные слова с таймкодами (если включены).
    public var words: [Word]
}

/// Порт `OnnxGigaAMStreaming`: потоковое распознавание одного моно-потока 16 кГц.
/// В режиме `streaming = false` копит аудио и распознаёт его с полным контекстом при `flush()`.
public final class StreamingRecognizer: @unchecked Sendable {
    public let model: GigaModel
    public let language: String
    public let futureContextMs: Int?
    public let wordTimestamps: Bool
    private let chunk: Int?
    private let languageVector: [Float]
    private var encoderState: GigaModel.EncoderState
    private var decoderStates: [String: DecoderState] = [:]
    private var wave: [Float] = []
    public private(set) var samples = 0
    public private(set) var encodedFrames = 0
    private var finished = false

    /// - Parameters:
    ///   - futureContextMs: 160, 320 или 640; `nil` выключает потоковый режим (полный контекст).
    public init(model: GigaModel, language: String, futureContextMs: Int?, wordTimestamps: Bool = false) throws {
        self.model = model
        self.language = language
        self.wordTimestamps = wordTimestamps
        if let ms = futureContextMs {
            guard model.context(ms: ms) != nil else {
                throw OnnxError.runtime("Неподдерживаемая задержка \(ms) мс")
            }
            chunk = Int(Double(ms) / model.manifest.encoder.frameShiftMs)
            self.futureContextMs = ms
        } else {
            chunk = nil
            self.futureContextMs = nil
        }
        languageVector = try model.languageVector.vector(for: language)
        encoderState = model.makeEncoderState()
        for name in model.headNames { decoderStates[name] = DecoderState() }
    }

    public var durationSec: Double { Double(samples) / Double(model.manifest.features.sampleRate) }

    /// Добавляет пакет аудио и возвращает новый текст по головам.
    public func transcribePartial(_ waveform: [Float], final: Bool = false) throws -> [String: PartialResult] {
        if finished {
            return Dictionary(uniqueKeysWithValues: model.headNames.map {
                ($0, PartialResult(text: "", confirmed: decoderStates[$0]!.published, draft: "", words: []))
            })
        }
        samples += waveform.count
        wave.append(contentsOf: waveform)
        // Порт GigaAMStreaming._features: считаем только полные кадры, хвост оставляем.
        let p = model.manifest.features
        let frames = wave.count >= p.nFFT ? (wave.count - p.nFFT) / p.hopLength + 1 : 0
        if frames > 0 {
            let count = (frames - 1) * p.hopLength + p.nFFT
            let (features, n) = model.mel.compute(Array(wave[0..<count]))
            model.appendFeatures(features, frames: n, to: &encoderState)
            wave.removeFirst(frames * p.hopLength)
        }
        let (encoded, encodedFrames) = try model.encode(state: &encoderState, final: final, chunk: chunk, language: languageVector)
        self.encodedFrames += encodedFrames
        if encodedFrames > 0 {
            for name in model.headNames {
                try model.heads[name]!.decode(encoded: encoded, dim: model.manifest.encoder.encoderDim,
                                              frames: encodedFrames, state: &decoderStates[name]!)
            }
        }
        return publish(final: final)
    }

    public func flush() throws -> [String: PartialResult] {
        try transcribePartial([], final: true)
    }

    /// Токены и кадры головы (для таймкодов после flush).
    public func decoded(head: String) -> (tokens: [Int], frames: [Int]) {
        let s = decoderStates[head]!
        return (s.tokens, s.frames)
    }

    private func publish(final: Bool) -> [String: PartialResult] {
        finished = final
        var result: [String: PartialResult] = [:]
        for name in model.headNames {
            let tokenizer = model.heads[name]!.tokenizer
            var state = decoderStates[name]!
            var count = state.tokens.count
            if !final {
                // Подтверждённая часть заканчивается на последней границе слова.
                count = 0
                for index in stride(from: state.tokens.count - 1, through: 0, by: -1) {
                    let piece = tokenizer.piece(state.tokens[index])
                    if piece == " " || piece.hasPrefix("▁") {
                        count = piece == " " ? index + 1 : index
                        break
                    }
                }
            }
            var text = tokenizer.decode(Array(state.tokens[0..<count]))
            let fullText = tokenizer.decode(state.tokens)
            var words: [Word] = []
            if wordTimestamps {
                let all = framesToWords(tokenizer: tokenizer, tokens: Array(state.tokens[0..<count]),
                                        frames: Array(state.frames[0..<count]), frameShift: model.frameShiftSec)
                words = Array(all.dropFirst(state.publishedWords))
                state.publishedWords += words.count
                if final {
                    let end = durationSec
                    words = words.map { var w = $0; w.end = min(w.end, end); return w }
                }
            }
            if !final {
                while text.hasSuffix("\u{FFFD}") { text.removeLast() }
            }
            let new = text.hasPrefix(state.published) ? String(text.dropFirst(state.published.count)) : text
            if text.count >= state.published.count { state.published = text }
            var draft = fullText.hasPrefix(state.published) ? String(fullText.dropFirst(state.published.count)) : ""
            while draft.hasSuffix("\u{FFFD}") { draft.removeLast() }
            result[name] = PartialResult(text: new, confirmed: state.published, draft: final ? "" : draft, words: words)
            decoderStates[name] = state
        }
        return result
    }
}
