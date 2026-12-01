import CryptoKit
import Foundation

/// Описание экспортированной модели (`manifest.json`, пишет tools/export_model.py).
/// Swift-код не знает о модели ничего, кроме этого файла.
public struct ModelManifest: Codable, Sendable {
    public struct IOSpec: Codable, Sendable {
        public var name: String
        public var dtype: String
        public var shape: [ShapeDim]
    }

    /// Размерность: число или символьное имя (динамическая ось).
    public enum ShapeDim: Codable, Sendable {
        case fixed(Int)
        case dynamic(String)
        public init(from decoder: any Swift.Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let v = try? c.decode(Int.self) { self = .fixed(v) } else { self = .dynamic(try c.decode(String.self)) }
        }
        public func encode(to encoder: any Swift.Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .fixed(let v): try c.encode(v)
            case .dynamic(let s): try c.encode(s)
            }
        }
        public var value: Int? { if case .fixed(let v) = self { return v } else { return nil } }
    }

    public struct Graph: Codable, Sendable {
        public var file: String
        public var inputs: [IOSpec]
        public var outputs: [IOSpec]
    }

    public struct StateSpec: Codable, Sendable {
        public var shape: [Int]
        public var dtype: String
        public var count: Int { shape.reduce(1, *) }
    }

    public struct Encoder: Codable, Sendable {
        public var variants: [String: Graph]
        public var subsamplingFactor: Int
        public var frameShiftMs: Double
        public var encoderDim: Int
        public var states: [StateSpec]
        enum CodingKeys: String, CodingKey {
            case variants, subsamplingFactor = "subsampling_factor", frameShiftMs = "frame_shift_ms"
            case encoderDim = "encoder_dim", states
        }
    }

    public struct Frontend: Codable, Sendable {
        public var file: String
        public var states: [StateSpec]
        public var inputs: [IOSpec]
        public var outputs: [IOSpec]
    }

    public struct StreamingContext: Codable, Sendable {
        public var futureContextMs: Int
        public var leftContext: Int
        enum CodingKeys: String, CodingKey { case futureContextMs = "future_context_ms", leftContext = "left_context" }
    }

    public struct Streaming: Codable, Sendable {
        public var contexts: [StreamingContext]
        public var defaultFutureContextMs: Int
        enum CodingKeys: String, CodingKey { case contexts, defaultFutureContextMs = "default_future_context_ms" }
    }

    public struct Head: Codable, Sendable {
        public var vocab: [String]
        public var sentencepiece: Bool
        public var blankID: Int
        public var predHidden: Int
        public var predRNNLayers: Int
        public var maxSymbols: Int
        public var decoder: Graph
        public var joint: Graph
        enum CodingKeys: String, CodingKey {
            case vocab, sentencepiece, blankID = "blank_id", predHidden = "pred_hidden"
            case predRNNLayers = "pred_rnn_layers", maxSymbols = "max_symbols", decoder, joint
        }
    }

    public struct VAD: Codable, Sendable {
        public var file: String
        public var features: FeatureParams
        public var subsamplingFactor: Int
        public var windowSec: Double
        enum CodingKeys: String, CodingKey {
            case file, features, subsamplingFactor = "subsampling_factor", windowSec = "window_sec"
        }
        public var config: VADConfig {
            VADConfig(file: file, features: features, subsamplingFactor: subsamplingFactor, windowSec: windowSec)
        }
    }

    public var format: Int
    public var modelName: String
    public var features: FeatureParams
    public var languages: [String]
    public var languageNamesRu: [String: String]
    public var languageSlots: Int
    public var defaultLanguage: String
    public var encoder: Encoder
    public var frontend: Frontend
    public var streaming: Streaming
    public var heads: [String: Head]
    public var vad: VAD
    public var files: [String: String]

    enum CodingKeys: String, CodingKey {
        case format, modelName = "model_name", features, languages, languageNamesRu = "language_names_ru"
        case languageSlots = "language_slots", defaultLanguage = "default_language", encoder, frontend
        case streaming, heads, vad, files
    }

    public static func load(from directory: URL) throws -> ModelManifest {
        let data = try Data(contentsOf: directory.appendingPathComponent("manifest.json"))
        return try JSONDecoder().decode(ModelManifest.self, from: data)
    }

    public var languageVector: LanguageVector { LanguageVector(languages: languages, slotCount: languageSlots) }

    /// Доступные варианты точности энкодера в порядке предпочтения.
    public var precisionVariants: [String] {
        ["int8", "fp16", "fp32"].filter { encoder.variants[$0] != nil }
    }
}

/// Состояние установленной модели для экрана «Модель».
public enum ModelStatus: Sendable, Equatable {
    case ready(ModelManifest.Summary)
    case notInstalled
    case damaged(String)
}

extension ModelManifest {
    public struct Summary: Sendable, Equatable {
        public var modelName: String
        public var languages: [String]
        public var variants: [String]
        public var sizeBytes: Int64
    }

    public var summary: Summary {
        Summary(modelName: modelName, languages: languages, variants: precisionVariants, sizeBytes: 0)
    }
}

public enum ModelInstaller {
    public static let modelFolderName = "multilingual_v2_rnnt"

    /// Проверяет наличие и sha256 файлов. `verifyHashes = false` проверяет только наличие и размер.
    public static func status(of directory: URL, verifyHashes: Bool) -> ModelStatus {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.appendingPathComponent("manifest.json").path) else {
            return .notInstalled
        }
        let manifest: ModelManifest
        do { manifest = try ModelManifest.load(from: directory) } catch {
            return .damaged("manifest.json не читается: \(error.localizedDescription)")
        }
        var total: Int64 = 0
        for (name, digest) in manifest.files {
            let url = directory.appendingPathComponent(name)
            guard let attrs = try? fm.attributesOfItem(atPath: url.path), let size = attrs[.size] as? NSNumber else {
                return .damaged("Нет файла \(name)")
            }
            total += size.int64Value
            if verifyHashes, (try? sha256(of: url)) != digest {
                return .damaged("Не совпадает контрольная сумма \(name)")
            }
        }
        var summary = manifest.summary
        summary.sizeBytes = total
        return .ready(summary)
    }

    public static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Копирует папку модели (клонирование APFS, если возможно) и проверяет её.
    public static func install(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.appendingPathComponent("manifest.json").path) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "В выбранной папке нет manifest.json"])
        }
        let manifest = try ModelManifest.load(from: source)
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).installing")
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        for name in manifest.files.keys.sorted() + ["manifest.json"] {
            try fm.copyItem(at: source.appendingPathComponent(name), to: staging.appendingPathComponent(name))
        }
        if case .damaged(let reason) = status(of: staging, verifyHashes: true) {
            try? fm.removeItem(at: staging)
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: reason])
        }
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: staging, to: destination)
    }
}
