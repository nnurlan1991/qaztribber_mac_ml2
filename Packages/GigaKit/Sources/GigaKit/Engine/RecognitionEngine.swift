import Foundation
import os

/// Настройки загрузки модели.
public struct EngineConfiguration: Sendable, Equatable {
    public var modelDirectory: URL
    public var precision: String?
    public var provider: ExecutionProvider
    /// Через сколько секунд простоя выгружать модель (если не удерживается диктовкой).
    public var idleUnloadSeconds: TimeInterval

    public init(modelDirectory: URL, precision: String? = nil, provider: ExecutionProvider = .cpu, idleUnloadSeconds: TimeInterval = 600) {
        self.modelDirectory = modelDirectory
        self.precision = precision
        self.provider = provider
        self.idleUnloadSeconds = idleUnloadSeconds
    }
}

/// Движок распознавания. Один экземпляр на приложение.
///
/// - Модель загружается лениво при первом запросе и выгружается после простоя.
/// - Пока `holdModel` включён (диктовка), модель не выгружается.
/// - Файловые задачи идут по одной; диктовка и живая запись имеют приоритет:
///   файловая задача приостанавливается между сегментами, пока активен приоритетный сеанс.
public actor RecognitionEngine {
    public private(set) var configuration: EngineConfiguration
    private var model: GigaModel?
    private var loading: Task<GigaModel, Error>?
    private var lastUse = Date()
    private var unloadTask: Task<Void, Never>?
    private var holdCount = 0
    private var priorityCount = 0
    private var priorityWaiters: [CheckedContinuation<Void, Never>] = []
    private var fileQueueTail: Task<Void, Never>?
    private let log = Logger(subsystem: "kz.aidilab.gigakit", category: "engine")

    public init(configuration: EngineConfiguration) {
        self.configuration = configuration
    }

    public var isLoaded: Bool { model != nil }
    public var loadedPrecision: String? { model?.precision }
    public var loadedProvider: ExecutionProvider? { model?.encoderProvider }

    public func reconfigure(_ configuration: EngineConfiguration) {
        let reload = configuration.modelDirectory != self.configuration.modelDirectory
            || configuration.precision != self.configuration.precision
            || configuration.provider != self.configuration.provider
        self.configuration = configuration
        if reload { unloadNow() }
        scheduleUnload()
    }

    /// Возвращает загруженную модель, загружая её при необходимости.
    public func loadedModel() async throws -> GigaModel {
        lastUse = Date()
        if let model { return model }
        if let loading { return try await loading.value }
        let config = configuration
        let task = Task.detached(priority: .userInitiated) {
            try GigaModel(directory: config.modelDirectory, precision: config.precision, provider: config.provider)
        }
        loading = task
        do {
            let m = try await task.value
            model = m
            loading = nil
            scheduleUnload()
            return m
        } catch {
            loading = nil
            throw error
        }
    }

    public func unloadNow() {
        guard model != nil else { return }
        model = nil
        log.info("Модель выгружена")
    }

    /// Удержание модели в памяти (диктовка включена).
    public func setHold(_ hold: Bool) {
        holdCount = max(0, holdCount + (hold ? 1 : -1))
        scheduleUnload()
    }

    private func scheduleUnload() {
        unloadTask?.cancel()
        guard model != nil, holdCount == 0 else { return }
        let delay = configuration.idleUnloadSeconds
        unloadTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.unloadIfIdle()
        }
    }

    private func unloadIfIdle() {
        guard holdCount == 0, priorityCount == 0, Date().timeIntervalSince(lastUse) >= configuration.idleUnloadSeconds - 1 else {
            scheduleUnload()
            return
        }
        unloadNow()
    }

    func touch() {
        lastUse = Date()
        scheduleUnload()
    }

    // MARK: - Приоритет диктовки

    public func beginPriority() {
        priorityCount += 1
    }

    public func endPriority() {
        priorityCount = max(0, priorityCount - 1)
        if priorityCount == 0 {
            let waiters = priorityWaiters
            priorityWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
        touch()
    }

    /// Ждёт, пока нет приоритетных сеансов (вызывается файловой задачей между сегментами).
    public func waitForPriorityToClear() async {
        if priorityCount == 0 { return }
        await withCheckedContinuation { priorityWaiters.append($0) }
    }

    // MARK: - Потоковые сеансы

    /// Создаёт потоковый распознаватель (живая запись, диктовка).
    public func makeStreamingRecognizer(language: String, futureContextMs: Int, wordTimestamps: Bool = false) async throws -> StreamingRecognizer {
        let m = try await loadedModel()
        return try StreamingRecognizer(model: m, language: language, futureContextMs: futureContextMs, wordTimestamps: wordTimestamps)
    }

    /// Выполняет шаг потокового распознавания внутри actor (сессии ORT не используются параллельно).
    public func feed(_ recognizer: StreamingRecognizer, samples: [Float]) throws -> [String: PartialResult] {
        lastUse = Date()
        return try recognizer.transcribePartial(samples)
    }

    public func flush(_ recognizer: StreamingRecognizer) throws -> [String: PartialResult] {
        lastUse = Date()
        defer { touch() }
        return try recognizer.flush()
    }

    // MARK: - Файлы

    /// Распознаёт один сегмент полного контекста внутри actor.
    func recognizeSegment(samples: [Float], language: String, wordTimestamps: Bool, start: Double, end: Double) async throws -> [String: Segment] {
        let m = try await loadedModel()
        lastUse = Date()
        return try LongformTranscriber.recognizeSegment(model: m, samples: samples, language: language,
                                                        wordTimestamps: wordTimestamps, offset: start, start: start, end: end)
    }

    func speechProbabilities(_ samples: [Float]) async throws -> (probs: [Float], stepSec: Double) {
        let m = try await loadedModel()
        let vad = try m.vad()
        lastUse = Date()
        return (try vad.speechProbabilities(samples), vad.config.stepSec)
    }

    func headNames() async throws -> [String] { try await loadedModel().headNames }

    /// Распознаёт аудио файла. Задачи выполняются строго по одной в порядке вызова.
    /// Между сегментами вызывается `control.checkpoint()` (пауза/отмена) и ожидание приоритета диктовки.
    public func transcribeFile(samples: [Float], language: String, wordTimestamps: Bool = true,
                               options: SegmentationOptions = SegmentationOptions(),
                               control: TaskControl? = nil) async throws -> Transcript {
        // Очередь: каждая задача ждёт завершения предыдущей.
        let previous = fileQueueTail
        let done = AsyncStream<Void>.makeStream()
        fileQueueTail = Task { for await _ in done.stream {} }
        defer { done.continuation.finish() }
        await previous?.value

        let sr = 16_000.0
        let total = Double(samples.count) / sr
        let heads = try await headNames()
        var segments: [String: [Segment]] = Dictionary(uniqueKeysWithValues: heads.map { ($0, []) })
        let boundaries: [(Double, Double)]
        if total <= LongformTranscriber.longformThresholdSec {
            boundaries = samples.isEmpty ? [] : [(0, total)]
        } else {
            try await control?.checkpoint()
            await waitForPriorityToClear()
            let (probs, step) = try await speechProbabilities(samples)
            boundaries = Segmentation.boundaries(probs: probs, stepSec: step, total: total, options: options)
        }
        await control?.progress(processedSec: 0, totalSec: total)
        for (start, end) in boundaries {
            try await control?.checkpoint()
            await waitForPriorityToClear()
            try Task.checkCancellation()
            let lo = Int((start * sr).rounded(.toNearestOrEven))
            let hi = min(samples.count, Int((end * sr).rounded(.toNearestOrEven)))
            guard hi > lo else { continue }
            let result = try await recognizeSegment(samples: Array(samples[lo..<hi]), language: language,
                                                    wordTimestamps: wordTimestamps, start: start, end: end)
            for (name, s) in result { segments[name, default: []].append(s) }
            await control?.progress(processedSec: end, totalSec: total)
        }
        await control?.progress(processedSec: total, totalSec: total)
        touch()
        return Transcript(heads: segments.mapValues { HeadTranscript(segments: $0) }, language: language, duration: total)
    }
}
