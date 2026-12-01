import Foundation

/// Состояние жадного декодера одной головы между пакетами (порт `DecoderStreamState`).
public struct DecoderState: Sendable {
    var previous: Int?
    var hidden: ([Float], [Float])?
    var frameOffset = 0
    public internal(set) var tokens: [Int] = []
    public internal(set) var frames: [Int] = []
    var prediction: [Float]?
    var predictionHidden: ([Float], [Float])?
    var published = ""
    var publishedWords = 0

    public init() {}
}

/// Жадный поиск RNN-T для одной головы (порт `RNNTGreedyDecoding.decode` для batch = 1,
/// с окном в 8 кадров для joint, как в эталоне).
public final class RNNTHeadDecoder: @unchecked Sendable {
    public let name: String
    public let tokenizer: Tokenizer
    let head: ModelManifest.Head
    let decoder: OnnxSession
    let joint: OnnxSession
    let window: Int

    public init(name: String, head: ModelManifest.Head, directory: URL) throws {
        self.name = name
        self.head = head
        tokenizer = Tokenizer(vocab: head.vocab, sentencePiece: head.sentencepiece)
        decoder = try OnnxSession(path: directory.appendingPathComponent(head.decoder.file), provider: .cpu, threads: 1)
        joint = try OnnxSession(path: directory.appendingPathComponent(head.joint.file), provider: .cpu, threads: 1)
        // Окно работает, только если ось кадров joint динамическая.
        let frameDim = joint.input(named: "enc")?.shape.dropFirst(2).first ?? 1
        window = frameDim < 0 ? 8 : 1
    }

    private func predict(label: Int?, state: ([Float], [Float])?) throws -> ([Float], ([Float], [Float])) {
        let layers = head.predRNNLayers, hidden = head.predHidden
        let zeros = [Float](repeating: 0, count: layers * hidden)
        let (h, c) = state ?? (zeros, zeros)
        let out = try decoder.run([
            "x": Tensor(int64: [Int64(label ?? head.blankID)], shape: [1, 1]),
            "hi": Tensor(float: h, shape: [layers, 1, hidden]),
            "ci": Tensor(float: c, shape: [layers, 1, hidden]),
        ])
        return (out["dec"]!.floats, (out["ho"]!.floats, out["co"]!.floats))
    }

    /// Декодирует кадры энкодера `encoded` ([dim][frames]) и дописывает токены в `state`.
    public func decode(encoded: [Float], dim: Int, frames T: Int, state: inout DecoderState) throws {
        guard T > 0 else { return }
        let blank = head.blankID
        let vocabSize = blank + 1
        var position = 0
        var repeats = 0
        var enc = [Float](repeating: 0, count: dim * window)
        while position < T && head.maxSymbols > 0 {
            if state.prediction == nil {
                let (g, h) = try predict(label: state.previous, state: state.previous == nil ? nil : state.hidden)
                state.prediction = g
                state.predictionHidden = h
            }
            // enc: [1, dim, window] из кадров position..position+window-1 (обрезка по T-1).
            for w in 0..<window {
                let t = min(position + w, T - 1)
                for d in 0..<dim { enc[d * window + w] = encoded[d * T + t] }
            }
            let out = try joint.run([
                "enc": Tensor(float: enc, shape: [1, dim, window]),
                "dec": Tensor(float: state.prediction!, shape: [1, head.predHidden, 1]),
            ])
            let logits = out["joint"]!.floats  // [1, window, 1, V]
            let count = min(window, T - position)
            var emitted: (delta: Int, token: Int)?
            for delta in 0..<count {
                let base = delta * vocabSize
                var best = 0
                var bestValue = logits[base]
                for v in 1..<vocabSize where logits[base + v] > bestValue {
                    bestValue = logits[base + v]
                    best = v
                }
                if best != blank { emitted = (delta, best); break }
            }
            guard let (delta, token) = emitted else {
                position += count
                repeats = 0
                continue
            }
            position += delta
            repeats = delta > 0 ? 1 : repeats + 1
            state.tokens.append(token)
            state.frames.append(position + state.frameOffset)
            state.previous = token
            state.hidden = state.predictionHidden
            state.prediction = nil
            state.predictionHidden = nil
            if repeats >= head.maxSymbols {
                position += 1
                repeats = 0
            }
        }
        state.frameOffset += T
    }
}

public struct Word: Codable, Sendable, Equatable, Hashable {
    public var text: String
    public var start: Double
    public var end: Double
    public init(text: String, start: Double, end: Double) {
        self.text = text; self.start = start; self.end = end
    }
}

/// Порт `frames_to_words`.
public func framesToWords(tokenizer: Tokenizer, tokens: [Int], frames: [Int], frameShift: Double) -> [Word] {
    var words: [Word] = []
    var chars: [Int] = []
    var current: [Int] = []
    func commit() {
        defer { chars.removeAll(); current.removeAll() }
        guard !chars.isEmpty else { return }
        let text = wordText(tokenizer, chars).trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        words.append(Word(text: text, start: Double(current.first!) * frameShift, end: Double(current.last! + 1) * frameShift))
    }
    for (token, frame) in zip(tokens, frames) {
        let piece = tokenizer.piece(token)
        if piece.hasPrefix("▁") {
            commit()
        } else if piece == " " {
            commit()
            continue
        }
        chars.append(token)
        current.append(frame)
    }
    commit()
    return words
}

/// Текст слова из токенов (как "".join(id_to_str) без ведущего ▁, с поддержкой байтовых токенов).
private func wordText(_ tokenizer: Tokenizer, _ ids: [Int]) -> String {
    guard tokenizer.sentencePiece else { return ids.map(tokenizer.piece).joined() }
    var bytes: [UInt8] = []
    for (i, id) in ids.enumerated() {
        var p = tokenizer.piece(id)
        if let b = Tokenizer.byteValue(p) { bytes.append(b); continue }
        if i == 0 && p.hasPrefix("▁") { p.removeFirst() }
        bytes.append(contentsOf: Array(p.utf8))
    }
    return String(decoding: bytes, as: UTF8.self)
}
