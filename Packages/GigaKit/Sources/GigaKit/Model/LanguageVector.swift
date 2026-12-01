import Foundation

/// Порт `gigaam.language.LanguageEmbedding._vector`.
/// Слот 0 это `auto`, слоты 1...N это языки из конфига модели.
/// Тег вида `kk-ru` даёт смесь, вектор нормируется на сумму. `kz` маппится в `kk`.
public struct LanguageVector: Sendable {
    public let languages: [String]
    public let slotCount: Int

    public init(languages: [String], slotCount: Int) {
        self.languages = languages
        self.slotCount = slotCount
    }

    public enum Error: Swift.Error, LocalizedError {
        case unknownLanguage(String)
        public var errorDescription: String? {
            switch self {
            case .unknownLanguage(let code): return "Неизвестный язык: \(code)"
            }
        }
    }

    public func slot(for code: String) -> Int? {
        let normalized = Self.normalize(code)
        if normalized == "auto" { return 0 }
        return languages.firstIndex(of: normalized).map { $0 + 1 }
    }

    public static func normalize(_ code: String) -> String {
        let value = code.trimmingCharacters(in: .whitespaces).lowercased()
        return value == "kz" ? "kk" : value
    }

    /// Вектор длины `slotCount` для тега (`auto`, `kk`, `kk-ru`, ...).
    public func vector(for tag: String) throws -> [Float] {
        var vector = [Float](repeating: 0, count: slotCount)
        for part in tag.split(separator: "-") {
            let code = String(part)
            guard let index = slot(for: code), index < slotCount else {
                throw Error.unknownLanguage(code)
            }
            vector[index] += 1
        }
        let sum = vector.reduce(0, +)
        guard sum > 0 else { throw Error.unknownLanguage(tag) }
        return vector.map { $0 / sum }
    }
}
