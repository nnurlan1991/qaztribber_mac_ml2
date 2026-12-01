import Foundation
import os

/// Загруженная в память модель: фронтенд, шаг энкодера, головы и VAD.
/// Не потокобезопасна: используется из `RecognitionEngine` (actor) или из одного потока.
public final class GigaModel: @unchecked Sendable {
    public let directory: URL
    public let manifest: ModelManifest
    public let precision: String
    let frontend: OnnxSession
    let encoder: OnnxSession
    public let heads: [String: RNNTHeadDecoder]
    public let headNames: [String]
    let mel: MelFeatureExtractor
    public let languageVector: LanguageVector
    private var vadModel: VoiceActivityDetector?
    static let log = Logger(subsystem: "kz.aidilab.gigakit", category: "model")

    public var encoderProvider: ExecutionProvider { encoder.provider }

    /// - Parameters:
    ///   - precision: `fp32`, `fp16` или `int8`; если варианта нет, берётся первый доступный.
    ///   - provider: CoreML EP или CPU для энкодера (головы и фронтенд всегда на CPU).
    public init(directory: URL, precision: String? = nil, provider: ExecutionProvider = .cpu, threads: Int = 0) throws {
        self.directory = directory
        let manifest = try ModelManifest.load(from: directory)
        self.manifest = manifest
        let chosen = precision.flatMap { manifest.encoder.variants[$0] != nil ? $0 : nil } ?? manifest.precisionVariants.first!
        self.precision = chosen
        let started = Date()
        frontend = try OnnxSession(path: directory.appendingPathComponent(manifest.frontend.file), provider: .cpu, threads: 2)
        encoder = try OnnxSession(path: directory.appendingPathComponent(manifest.encoder.variants[chosen]!.file),
                                  provider: provider, threads: threads)
        var heads: [String: RNNTHeadDecoder] = [:]
        for (name, head) in manifest.heads {
            heads[name] = try RNNTHeadDecoder(name: name, head: head, directory: directory)
        }
        self.heads = heads
        headNames = ["e2e", "raw"].filter { heads[$0] != nil } + heads.keys.filter { $0 != "e2e" && $0 != "raw" }.sorted()
        mel = MelFeatureExtractor(params: manifest.features)
        languageVector = manifest.languageVector
        Self.log.info("Модель загружена: \(chosen, privacy: .public), энкодер \(self.encoder.provider.rawValue, privacy: .public), \(Date().timeIntervalSince(started), format: .fixed(precision: 1)) с")
    }

    public func vad() throws -> VoiceActivityDetector {
        if let vadModel { return vadModel }
        let v = try VoiceActivityDetector(config: manifest.vad.config, directory: directory)
        vadModel = v
        return v
    }

    public var frameShiftSec: Double { manifest.encoder.frameShiftMs / 1000 }

    public func context(ms: Int) -> ModelManifest.StreamingContext? {
        manifest.streaming.contexts.first { $0.futureContextMs == ms }
    }

    // MARK: - Энкодер

    /// Состояние потокового энкодера (порт `_State` из onnx_utils).
    struct EncoderState {
        var pending: [[Float]] = []      // mel-кадры, ожидающие обработки: [frame][mel]
        var frontendCaches: [[Float]]
        var caches: [[Float]]
        var position: Int64 = 0
        var valid: Int64 = 0
    }

    func makeEncoderState() -> EncoderState {
        EncoderState(
            frontendCaches: manifest.frontend.states.map { [Float](repeating: 0, count: $0.count) },
            caches: manifest.encoder.states.map { [Float](repeating: 0, count: $0.count) })
    }

    /// Прогоняет готовые mel-кадры через фронтенд и шаг энкодера.
    /// - Parameters:
    ///   - chunk: размер чанка в кадрах энкодера, `nil` для полного контекста.
    /// - Returns: выход энкодера `[dim][frames]` и число кадров.
    func encode(state: inout EncoderState, final: Bool, chunk: Int?, language: [Float]) throws -> (encoded: [Float], frames: Int) {
        let factor = manifest.encoder.subsamplingFactor
        let size = chunk.map { $0 * factor }
        let total = state.pending.count
        let count = final ? total : (size.map { total / $0 * $0 } ?? 0)
        guard count > 0 else { return ([], 0) }
        let multiple = size ?? factor
        let physical = (count + multiple - 1) / multiple * multiple
        let nMels = manifest.features.nMels
        var melInput = [Float](repeating: 0, count: nMels * physical)
        for t in 0..<count {
            let frame = state.pending[t]
            for m in 0..<nMels { melInput[m * physical + t] = frame[m] }
        }
        state.pending.removeFirst(count)

        var feeds: [String: Tensor] = [
            "features": Tensor(float: melInput, shape: [1, nMels, physical]),
            "feature_lengths": Tensor(int64: [Int64(count)], shape: [1]),
        ]
        for (i, spec) in manifest.frontend.states.enumerated() {
            feeds["front_\(i)"] = Tensor(float: state.frontendCaches[i], shape: spec.shape)
        }
        let front = try frontend.run(feeds)
        let pre = front["pre_encoded"]!
        let valid = front["encoded_lengths"]!.int64s[0]
        for i in manifest.frontend.states.indices {
            state.frontendCaches[i] = front["next_front_\(i)"]!.floats
        }

        feeds = [
            "features": pre,
            "feature_lengths": Tensor(int64: [valid], shape: [1]),
            "context_frames": Tensor(int64: [Int64(chunk ?? -1)], shape: [1]),
            "position": Tensor(int64: [state.position], shape: [1]),
            "cache_valid": Tensor(int64: [state.valid], shape: [1]),
            "language_vector": Tensor(float: language, shape: [1, language.count]),
        ]
        for (i, spec) in manifest.encoder.states.enumerated() {
            feeds["cache_\(i)"] = Tensor(float: state.caches[i], shape: spec.shape)
        }
        let out = try encoder.run(feeds)
        let encoded = out["encoded"]!
        let length = Int(out["encoded_lengths"]!.int64s[0])
        state.position = out["next_position"]!.int64s[0]
        state.valid = out["next_cache_valid"]!.int64s[0]
        for i in manifest.encoder.states.indices {
            state.caches[i] = out["next_cache_\(i)"]!.floats
        }
        // encoded: [1, dim, F] -> обрезаем до length кадров.
        let dim = encoded.shape[1], frames = encoded.shape[2]
        let used = min(length, frames)
        if used == frames { return (encoded.floats, used) }
        let all = encoded.floats
        var sliced = [Float](repeating: 0, count: dim * used)
        for d in 0..<dim {
            sliced.replaceSubrange(d * used..<(d + 1) * used, with: all[(d * frames)..<(d * frames + used)])
        }
        return (sliced, used)
    }

    /// Добавляет mel-признаки `[mel][frames]` в очередь энкодера.
    func appendFeatures(_ features: [Float], frames: Int, to state: inout EncoderState) {
        let nMels = manifest.features.nMels
        for t in 0..<frames {
            var frame = [Float](repeating: 0, count: nMels)
            for m in 0..<nMels { frame[m] = features[m * frames + t] }
            state.pending.append(frame)
        }
    }
}
