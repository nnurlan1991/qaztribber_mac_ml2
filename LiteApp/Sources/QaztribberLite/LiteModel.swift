import AppKit
import AVFoundation
import Foundation
import GigaKit
import UniformTypeIdentifiers

/// Отмена и прогресс для LongformTranscriber.
final class LiteControl: TaskControl, @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let onProgress: @Sendable (Double) -> Void

    init(onProgress: @escaping @Sendable (Double) -> Void) { self.onProgress = onProgress }

    func cancel() { lock.withLock { cancelled = true } }

    func checkpoint() async throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
    }

    func progress(processedSec: Double, totalSec: Double) async {
        if totalSec > 0 { onProgress(min(1, processedSec / totalSec)) }
    }
}

/// Файл в списке. Добавление файла ничего не запускает: распознавание идёт только по кнопке.
struct FileItem: Identifiable, Equatable {
    enum Status: Equatable {
        case added, queued, processing, done, failed, cancelled
    }

    let id = UUID()
    let url: URL
    var name: String { url.lastPathComponent }
    var duration: Double?
    var status: Status = .added
    var progress: Double = 0
    var language = "auto"
    var transcript: Transcript?
    var error: String?

    var canEnqueue: Bool { [.added, .failed, .cancelled, .done].contains(status) }
}

/// Состояние приложения: список файлов, очередь (строго по одному), запись с микрофона.
@MainActor
final class LiteModel: ObservableObject {
    static let shared = LiteModel()

    /// Папка с ONNX-моделью (manifest.json). Кладётся tools/install_model.sh.
    static let modelDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Qaztribber-Mac-ML2/models/multilingual_v2_rnnt", isDirectory: true)
    static let recordingsDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Qaztribber-Mac-ML2/recordings", isDirectory: true)

    @Published var items: [FileItem] = []
    @Published var selection: FileItem.ID?
    @Published var language = "auto"
    @Published var showRaw = false
    @Published var error: String?
    @Published private(set) var loadingModel = false
    @Published private(set) var isRecording = false
    @Published var recordLevel: Float = -80
    @Published var recordSeconds: Double = 0
    @Published private(set) var languages: [(code: String, name: String)] = []

    private var model: GigaModel?
    private var unloadTask: Task<Void, Never>?
    /// Через сколько секунд простоя модель выгружается из памяти. Повторная загрузка занимает несколько секунд,
    /// поэтому файлы из очереди распознаются без перезагрузки.
    static let idleUnloadSeconds: UInt64 = 120
    private var queue: [FileItem.ID] = []
    private var worker: Task<Void, Never>?
    private var control: LiteControl?
    private var mic: MicrophoneStream?
    private var micTask: Task<Void, Never>?

    init() { reloadManifest() }

    /// Список языков из manifest.json. Вызывается и после скачивания модели.
    func reloadManifest() {
        guard let manifest = try? ModelManifest.load(from: Self.modelDirectory) else { return }
        languages = manifest.languages.map { ($0, manifest.languageNamesRu[$0] ?? $0) }
            .sorted { Self.rank($0.code) < Self.rank($1.code) || (Self.rank($0.code) == Self.rank($1.code) && $0.name < $1.name) }
    }

    private static func rank(_ code: String) -> Int { ["kk": 0, "ru": 1, "en": 2][code] ?? 3 }

    var selected: FileItem? { items.first { $0.id == selection } }
    var isWorking: Bool { worker != nil }
    var pendingCount: Int { items.filter { $0.status == .added || $0.status == .failed || $0.status == .cancelled }.count }

    func text(of item: FileItem) -> String { item.transcript?.text(showRaw ? "raw" : "e2e") ?? "" }

    private func index(_ id: FileItem.ID) -> Int? { items.firstIndex { $0.id == id } }

    // MARK: Модель

    private func loadedModel() async throws -> GigaModel {
        unloadTask?.cancel()
        unloadTask = nil
        if let model { return model }
        loadingModel = true
        defer { loadingModel = false }
        let dir = Self.modelDirectory
        let m = try await Task.detached(priority: .userInitiated) { try GigaModel(directory: dir) }.value
        model = m
        return m
    }

    /// Выгрузка после простоя: ссылок на сессии ONNX не остаётся, память возвращается системе.
    private func scheduleUnload() {
        unloadTask?.cancel()
        unloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.idleUnloadSeconds * 1_000_000_000)
            guard !Task.isCancelled, let self, self.worker == nil else { return }
            self.model = nil
            NSLog("Qaztribber: модель выгружена после простоя")
        }
    }

    // MARK: Добавление файлов

    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = AudioDecoder.supportedExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { add(urls: panel.urls) }
    }

    /// Только добавляет в список. Распознавание запускается кнопкой «Транскрибировать».
    func add(urls: [URL]) {
        var last: FileItem.ID?
        for url in urls {
            guard AudioDecoder.supportedExtensions.contains(url.pathExtension.lowercased()) else {
                error = "Формат не поддерживается: \(url.lastPathComponent)"
                continue
            }
            if let existing = items.first(where: { $0.url == url }) { last = existing.id; continue }
            var item = FileItem(url: url)
            item.duration = AudioDecoder.duration(url: url)
            items.append(item)
            last = item.id
            if item.duration == nil {
                // Видео и форматы, которые AVAudioFile не читает: длительность через AVAsset.
                let id = item.id
                Task {
                    let seconds = try? await AVURLAsset(url: url).load(.duration).seconds
                    if let i = self.index(id), let seconds, seconds.isFinite { self.items[i].duration = seconds }
                }
            }
        }
        if let last { selection = last }
    }

    func remove(_ id: FileItem.ID) {
        cancel(id)
        items.removeAll { $0.id == id }
        if selection == id { selection = items.first?.id }
    }

    // MARK: Очередь

    func enqueue(_ id: FileItem.ID) {
        guard let i = index(id), items[i].canEnqueue else { return }
        items[i].status = .queued
        items[i].progress = 0
        items[i].error = nil
        items[i].language = language
        queue.append(id)
        startWorker()
    }

    func enqueueAll() {
        for item in items where item.status == .added || item.status == .failed || item.status == .cancelled {
            enqueue(item.id)
        }
    }

    func cancel(_ id: FileItem.ID) {
        guard let i = index(id) else { return }
        switch items[i].status {
        case .queued:
            queue.removeAll { $0 == id }
            items[i].status = .cancelled
        case .processing:
            control?.cancel()
        default:
            break
        }
    }

    private func startWorker() {
        guard worker == nil else { return }
        worker = Task { [weak self] in
            while let self, !self.queue.isEmpty {
                let id = self.queue.removeFirst()
                await self.run(id)
            }
            self?.worker = nil
            self?.scheduleUnload()
        }
    }

    private func run(_ id: FileItem.ID) async {
        guard let i = index(id) else { return }
        let url = items[i].url
        let lang = items[i].language
        items[i].status = .processing
        items[i].progress = 0
        let control = LiteControl { p in
            Task { @MainActor [weak self] in
                if let self, let j = self.index(id) { self.items[j].progress = p }
            }
        }
        self.control = control
        do {
            let samples = try await Task.detached(priority: .userInitiated) { try AudioDecoder.decode(url: url) }.value
            try await control.checkpoint()
            let model = try await loadedModel()
            let result = try await Task.detached(priority: .userInitiated) {
                try await LongformTranscriber.transcribe(model: model, samples: samples, language: lang,
                                                         wordTimestamps: false, control: control)
            }.value
            if let j = index(id) {
                items[j].transcript = result
                items[j].status = .done
                items[j].progress = 1
            }
            NSLog("Qaztribber: готово %@, %.1f с аудио", url.lastPathComponent, result.duration)
        } catch is CancellationError {
            if let j = index(id) { items[j].status = .cancelled }
        } catch {
            if let j = index(id) {
                items[j].status = .failed
                items[j].error = error.localizedDescription
            }
            NSLog("Qaztribber: ошибка %@: %@", url.lastPathComponent, error.localizedDescription)
        }
        self.control = nil
    }

    // MARK: Микрофон

    func toggleRecording() {
        if isRecording { stopRecording() } else { startRecording() }
    }

    private func startRecording() {
        Task {
            guard await MicrophoneStream.requestPermission() else {
                error = "Нет доступа к микрофону. Разрешите его в Системных настройках → Конфиденциальность → Микрофон."
                return
            }
            let mic = MicrophoneStream()
            mic.keepRecording = true
            do {
                let stream = try mic.start()
                self.mic = mic
                error = nil
                recordSeconds = 0
                isRecording = true
                micTask = Task { [weak self] in
                    for await packet in stream {
                        guard let self else { return }
                        self.recordLevel = packet.levelDB
                        self.recordSeconds += Double(packet.samples.count) / 16_000
                    }
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    /// Запись сохраняется в m4a и попадает в список, как обычный файл.
    private func stopRecording() {
        guard let mic else { return }
        mic.stop()
        self.mic = nil
        micTask?.cancel()
        isRecording = false
        let samples = mic.recorded
        guard !samples.isEmpty else { return }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let url = Self.recordingsDirectory.appendingPathComponent("Запись \(formatter.string(from: Date())).m4a")
        do {
            try FileManager.default.createDirectory(at: Self.recordingsDirectory, withIntermediateDirectories: true)
            try AudioWriter.writeM4A(samples, to: url)
            add(urls: [url])
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: Результат

    func copy(_ item: FileItem) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text(of: item), forType: .string)
    }

    func save(_ item: FileItem) {
        let content = text(of: item)
        let sourceName = item.name
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        let base = (sourceName as NSString).deletingPathExtension
        panel.nameFieldStringValue = (base.isEmpty ? "транскрипт" : base) + ".txt"
        if panel.runModal() == .OK, let url = panel.url {
            do { try content.write(to: url, atomically: true, encoding: .utf8) } catch { self.error = error.localizedDescription }
        }
    }

    func saveSRT(_ item: FileItem) {
        guard let segments = item.transcript?.heads[showRaw ? "raw" : "e2e"]?.segments else { return }
        let sourceName = item.name
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "srt") ?? .plainText]
        let base = (sourceName as NSString).deletingPathExtension
        panel.nameFieldStringValue = (base.isEmpty ? "транскрипт" : base) + ".srt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        func ts(_ t: Double) -> String {
            let ms = Int((t * 1000).rounded())
            return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
        }
        let body = segments.filter { !$0.text.isEmpty }.enumerated()
            .map { "\($0.offset + 1)\n\(ts($0.element.start)) --> \(ts($0.element.end))\n\($0.element.text)\n" }
            .joined(separator: "\n")
        do { try body.write(to: url, atomically: true, encoding: .utf8) } catch { self.error = error.localizedDescription }
    }
}
