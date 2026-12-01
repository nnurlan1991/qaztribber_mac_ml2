import Foundation

/// Детокенизатор головы. Словарь приходит из manifest как массив строк.
/// Для SentencePiece-словарей повторяет `SentencePieceProcessor.decode`:
/// `▁` превращается в пробел, ведущий пробел убирается, токены `<0xNN>` собираются в байты UTF-8.
public struct Tokenizer: Sendable {
    public let vocab: [String]
    public let sentencePiece: Bool
    public var blankID: Int { vocab.count }

    public init(vocab: [String], sentencePiece: Bool) {
        self.vocab = vocab
        self.sentencePiece = sentencePiece
    }

    public func piece(_ id: Int) -> String {
        id >= 0 && id < vocab.count ? vocab[id] : ""
    }

    public func decode(_ ids: [Int]) -> String {
        guard sentencePiece else {
            return ids.map(piece).joined()
        }
        var bytes: [UInt8] = []
        for id in ids {
            let p = piece(id)
            if let byte = Self.byteValue(p) {
                bytes.append(byte)
            } else if Self.isControl(p) {
                continue
            } else {
                bytes.append(contentsOf: Array(p.replacingOccurrences(of: "▁", with: " ").utf8))
            }
        }
        var text = String(decoding: bytes, as: UTF8.self)
        if text.hasPrefix(" ") { text.removeFirst() }
        return text
    }

    static func isControl(_ piece: String) -> Bool {
        piece == "<unk>" || piece == "<s>" || piece == "</s>" || piece == "<pad>"
    }

    static func byteValue(_ piece: String) -> UInt8? {
        guard piece.count == 6, piece.hasPrefix("<0x"), piece.hasSuffix(">") else { return nil }
        let hex = piece.dropFirst(3).dropLast()
        return UInt8(hex, radix: 16)
    }

    /// Начинает ли токен новое слово (для таймкодов слов, как `frames_to_words`).
    public func startsWord(_ id: Int) -> Bool {
        let p = piece(id)
        return p.hasPrefix("▁") || p == " "
    }
}
