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
    private let onStage: @Sendable (TranscribeStage) -> Void

    init(onProgress: @escaping @Sendable (Double) -> Void, onStage: @escaping @Sendable (TranscribeStage) -> Void) {
        self.onProgress = onProgress
        self.onStage = onStage
    }

    func stage(_ stage: TranscribeStage) async { onStage(stage) }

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
    /// Текущий этап для строки состояния и журнал этапов (секунды от старта, текст).
    var stage = ""
    var log: [(t: Double, text: String)] = []
    var startedAt: Date?
    var finishedAt: Date?

    static func == (a: FileItem, b: FileItem) -> Bool {
        a.id == b.id && a.status == b.status && a.progress == b.progress && a.stage == b.stage
            && a.log.count == b.log.count && a.transcript == b.transcript && a.error == b.error && a.duration == b.duration
    }

    var canEnqueue: Bool { [.added, .failed, .cancelled, .done].contains(status) }

    /// То, что попадает в журнал: путь и наличие результата.
    var journalSignature: JournalSignature { JournalSignature(id: id, transcript: transcript, duration: duration) }
    struct JournalSignature: Equatable {
        var id: UUID
        var transcript: Transcript?
        var duration: Double?
    }
}

/// Источник записи: микрофон, системный звук (всё, что играет на Маке) или оба сразу.
enum RecordSource: String, CaseIterable, Identifiable {
    case mic, system, both
    var id: String { rawValue }
    var title: String {
        switch self {
        case .mic: return "Микрофон"
        case .system: return "Системный звук"
        case .both: return "Система + микрофон"
        }
    }
    var icon: String {
        switch self {
        case .mic: return "mic"
        case .system: return "speaker.wave.2"
        case .both: return "person.wave.2"
        }
    }
    /// Захват системного звука через Core Audio tap есть с macOS 14.2.
    static var systemAvailable: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }
}

/// Состояние приложения: список файлов, очередь (строго по одному), запись с микрофона и системного звука.
@MainActor
final class LiteModel: ObservableObject {
    static let shared = LiteModel()

    /// Папка с ONNX-моделью (manifest.json). Кладётся tools/install_model.sh.
    static let modelDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Qaztribber-Mac-ML2/models/multilingual_v2_rnnt", isDirectory: true)
    static let recordingsDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Qaztribber-Mac-ML2/recordings", isDirectory: true)

    @Published var items: [FileItem] = [] {
        didSet { scheduleJournalSave() }
    }
    @Published var selection: FileItem.ID?
    @Published var language = "auto"
    @Published var showRaw = false
    @Published var error: String?
    @Published private(set) var loadingModel = false
    @Published private(set) var isRecording = false
    @Published private(set) var recordingSource: RecordSource?
    @Published var recordLevel: Float = -80
    /// Системный звук не поступает в запись (совещание ещё не началось или играет не через
    /// устройство вывода по умолчанию) — показываем подсказку в строке записи.
    @Published private(set) var systemSilent = false
    @Published private(set) var recordSeconds: Double = 0
    @Published var recordSource: RecordSource =
        RecordSource(rawValue: UserDefaults.standard.string(forKey: "recordSource") ?? "") ?? .mic {
        didSet { UserDefaults.standard.set(recordSource.rawValue, forKey: "recordSource") }
    }
    @Published private(set) var languages: [(code: String, name: String)] = []

    /// Источник, который реально записывается сейчас. До старта показываем выбранный в переключателе.
    var currentRecordSource: RecordSource { recordingSource ?? recordSource }

    private var model: GigaModel?
    private var unloadTask: Task<Void, Never>?
    /// Через сколько секунд простоя модель выгружается из памяти. Повторная загрузка занимает несколько секунд,
    /// поэтому файлы из очереди распознаются без перезагрузки.
    static let idleUnloadSeconds: UInt64 = 120
    private var queue: [FileItem.ID] = []
    private var worker: Task<Void, Never>?
    private var control: LiteControl?
    private var mic: MicrophoneStream?
    private var system: AnyObject? // SystemAudioStream (macOS 14.2+)
    private var recordTasks: [Task<Void, Never>] = []
    private var recordLevels: [Int: Float] = [:]
    private var systemEverLoud = false
    private var recordTimer: Timer?
    private var recordStartedAt: TimeInterval?
    private var recordingActivity: NSObjectProtocol?

    init() {
        reloadManifest()
        loadJournal()
    }

    // MARK: Журнал

    /// Список файлов с результатами сохраняется между запусками (journal.json рядом с моделью).
    static let journalURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Qaztribber-Mac-ML2/journal.json")

    private struct JournalEntry: Codable {
        var path: String
        var duration: Double?
        var language: String
        var transcript: Transcript?
        var finishedAt: Date?
    }

    private var journalSaveTask: Task<Void, Never>?
    private var savedJournal: [FileItem.JournalSignature] = []

    private func loadJournal() {
        guard let data = try? Data(contentsOf: Self.journalURL),
              let entries = try? JSONDecoder().decode([JournalEntry].self, from: data) else { return }
        items = entries.map { e in
            var item = FileItem(url: URL(fileURLWithPath: e.path))
            item.duration = e.duration
            item.language = e.language
            item.transcript = e.transcript
            item.finishedAt = e.finishedAt
            item.status = e.transcript == nil ? .added : .done
            return item
        }
        savedJournal = items.map(\.journalSignature)
        selection = items.last?.id
    }

    /// Сохранение с задержкой и только при изменении состава списка или результатов
    /// (прогресс распознавания журнал не трогает).
    private func scheduleJournalSave() {
        let signature = items.map(\.journalSignature)
        guard signature != savedJournal else { return }
        savedJournal = signature
        journalSaveTask?.cancel()
        journalSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self, !Task.isCancelled else { return }
            let entries = self.items.map {
                JournalEntry(path: $0.url.path, duration: $0.duration, language: $0.language,
                             transcript: $0.transcript, finishedAt: $0.finishedAt)
            }
            do {
                let data = try JSONEncoder().encode(entries)
                try FileManager.default.createDirectory(at: Self.journalURL.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try data.write(to: Self.journalURL, options: .atomic)
            } catch {
                self.error = "Не удалось сохранить журнал: \(error.localizedDescription)"
            }
        }
    }

    /// Запись, сделанная в приложении (лежит в папке записей): при удалении из списка удаляется и файл.
    func isRecording(_ item: FileItem) -> Bool {
        item.url.deletingLastPathComponent().standardizedFileURL.path == Self.recordingsDirectory.standardizedFileURL.path
    }

    /// Список языков из manifest.json. Вызывается и после скачивания модели.
    func reloadManifest() {
        guard let manifest = try? ModelManifest.load(from: Self.modelDirectory) else { return }
        languages = manifest.languages.map { ($0, manifest.languageNamesRu[$0] ?? $0) }
            .sorted { Self.rank($0.code) < Self.rank($1.code) || (Self.rank($0.code) == Self.rank($1.code) && $0.name < $1.name) }
    }

    private static func rank(_ code: String) -> Int { ["kk": 0, "ru": 1, "en": 2][code] ?? 3 }

    var selected: FileItem? { items.first { $0.id == selection } }
    var isWorking: Bool { worker != nil }
    var isBusy: Bool { items.contains { $0.status == .queued || $0.status == .processing } }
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

    /// Убирает файл из списка. Записи приложения удаляются и с диска (в Корзину) после подтверждения;
    /// чужие файлы на диске не трогаются.
    func remove(_ id: FileItem.ID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        if isRecording(item), FileManager.default.fileExists(atPath: item.url.path) {
            let alert = NSAlert()
            alert.messageText = "Удалить запись «\(item.name)»?"
            alert.informativeText = "Запись будет удалена из списка и перемещена с компьютера в Корзину."
            alert.addButton(withTitle: "Удалить")
            alert.addButton(withTitle: "Отмена")
            alert.buttons.first?.hasDestructiveAction = true
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            do {
                try FileManager.default.trashItem(at: item.url, resultingItemURL: nil)
            } catch {
                self.error = "Не удалось удалить файл: \(error.localizedDescription)"
                return
            }
        }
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
        items[i].stage = queue.isEmpty && worker == nil ? "Запуск…" : "В очереди: перед ним \(queue.count + (worker == nil ? 0 : 1)) \(plural(queue.count + (worker == nil ? 0 : 1), "файл", "файла", "файлов"))"
        items[i].log = []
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

    /// Новый этап: строка состояния + запись в журнал.
    private func setStage(_ id: FileItem.ID, _ text: String) {
        guard let j = index(id) else { return }
        items[j].stage = text
        let t = items[j].startedAt.map { Date().timeIntervalSince($0) } ?? 0
        items[j].log.append((t, text))
        NSLog("Qaztribber: [%@] %.1f с %@", items[j].name, t, text)
    }

    private func run(_ id: FileItem.ID) async {
        guard let i = index(id) else { return }
        let url = items[i].url
        let lang = items[i].language
        items[i].status = .processing
        items[i].progress = 0
        items[i].log = []
        items[i].startedAt = Date()
        items[i].finishedAt = nil
        let control = LiteControl(onProgress: { p in
            Task { @MainActor [weak self] in
                if let self, let j = self.index(id) { self.items[j].progress = p }
            }
        }, onStage: { stage in
            Task { @MainActor [weak self] in self?.setStage(id, Self.describe(stage)) }
        })
        self.control = control
        do {
            setStage(id, "Чтение и декодирование аудио в 16 кГц…")
            let samples = try await Task.detached(priority: .userInitiated) { try AudioDecoder.decode(url: url) }.value
            setStage(id, "Аудио прочитано: \(formatDuration(Double(samples.count) / 16_000))")
            try await control.checkpoint()
            if model == nil {
                setStage(id, "Загрузка модели в память…")
                let started = Date()
                _ = try await loadedModel()
                setStage(id, String(format: "Модель загружена за %.1f с", Date().timeIntervalSince(started)))
            } else {
                setStage(id, "Модель уже в памяти")
            }
            let model = try await loadedModel()
            let result = try await Task.detached(priority: .userInitiated) {
                try await LongformTranscriber.transcribe(model: model, samples: samples, language: lang,
                                                         wordTimestamps: false, control: control)
            }.value
            await Task.yield()
            if let j = index(id) {
                items[j].transcript = result
                items[j].status = .done
                items[j].progress = 1
                items[j].finishedAt = Date()
                let took = Date().timeIntervalSince(items[j].startedAt ?? Date())
                if result.heads.values.allSatisfy({ $0.segments.isEmpty }) {
                    setStage(id, "Готово: речь в записи не найдена")
                } else {
                    setStage(id, String(format: "Готово за %@ (в %.0f раз быстрее записи)", formatDuration(took),
                                        result.duration / max(took, 0.1)))
                }
            }
            NSLog("Qaztribber: готово %@, %.1f с аудио", url.lastPathComponent, result.duration)
        } catch is CancellationError {
            if let j = index(id) { items[j].status = .cancelled }
            setStage(id, "Отменено")
        } catch {
            if let j = index(id) {
                items[j].status = .failed
                items[j].error = error.localizedDescription
            }
            setStage(id, "Ошибка: \(error.localizedDescription)")
            NSLog("Qaztribber: ошибка %@: %@", url.lastPathComponent, error.localizedDescription)
        }
        self.control = nil
    }

    private nonisolated static func describe(_ stage: TranscribeStage) -> String {
        switch stage {
        case .detectingSpeech(let total):
            return "Поиск речи (VAD) в записи \(formatDuration(total))…"
        case .segmented(let count, let total):
            if count == 1 { return "Короткая запись \(formatDuration(total)): распознаётся целиком" }
            return "Разбито по паузам на \(count) \(plural(count, "фрагмент", "фрагмента", "фрагментов"))"
        case .segment(let index, let count, let start, let end):
            return count == 1 ? "Распознавание…"
                : "Распознавание фрагмента \(index) из \(count) (\(formatDuration(start))–\(formatDuration(end)))"
        }
    }

    // MARK: Микрофон

    func toggleRecording() {
        if isRecording { stopRecording() } else { startRecording() }
    }

    private func startRecording() {
        let source = RecordSource.systemAvailable ? recordSource : .mic
        Task {
            if source != .system {
                guard await MicrophoneStream.requestPermission() else {
                    error = "Нет доступа к микрофону. Разрешите его в Системных настройках → Конфиденциальность → Микрофон."
                    return
                }
            }
            var streams: [AsyncStream<MicrophoneStream.Packet>] = []
            do {
                if source != .mic, #available(macOS 14.2, *) {
                    let sys = SystemAudioStream()
                    sys.keepRecording = true
                    streams.append(try sys.start())
                    system = sys
                }
                if source != .system {
                    let mic = MicrophoneStream()
                    mic.keepRecording = true
                    streams.append(try mic.start())
                    self.mic = mic
                }
            } catch {
                stopStreams()
                recordingSource = nil
                self.error = error.localizedDescription
                return
            }
            error = nil
            recordLevels = [:]
            recordSeconds = 0
            recordLevel = -80
            systemSilent = false
            systemEverLoud = false
            recordingSource = source
            recordStartedAt = ProcessInfo.processInfo.systemUptime
            isRecording = true
            startRecordTimer()
            recordingActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled],
                reason: "Непрерывная запись звука")
            for (index, stream) in streams.enumerated() {
                recordTasks.append(Task { [weak self] in
                    for await packet in stream {
                        guard let self else { return }
                        self.recordLevels[index] = packet.levelDB
                        if index == 0, self.recordingSource != .mic, packet.levelDB > -79 {
                            self.systemEverLoud = true
                        }
                        self.recordLevel = self.recordLevels.values.max() ?? -80
                    }
                })
            }
        }
    }

    /// Часы записи не зависят от аудиопакетов и частоты обновления SwiftUI: после возвращения
    /// из фона показывается фактическое время, без накопленных скачков.
    private func startRecordTimer() {
        recordTimer?.invalidate()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshRecordingClock() }
        }
        RunLoop.main.add(timer, forMode: .common)
        recordTimer = timer
        refreshRecordingClock()
    }

    func refreshRecordingClock() {
        guard isRecording, let started = recordStartedAt else { return }
        recordSeconds = max(0, ProcessInfo.processInfo.systemUptime - started)
        // Индекс 0 — системная дорожка (см. stopStreams): если за 15 с ни одного звука,
        // скорее всего совещание ещё не идёт или играет не через устройство по умолчанию.
        systemSilent = currentRecordSource != .mic && !systemEverLoud && recordSeconds > 15
    }

    private func endRecordingSession() {
        recordTimer?.invalidate()
        recordTimer = nil
        recordStartedAt = nil
        systemSilent = false
        if let recordingActivity {
            ProcessInfo.processInfo.endActivity(recordingActivity)
            self.recordingActivity = nil
        }
        recordLevels = [:]
    }

    /// Останавливает захват и возвращает записанное (при двух источниках — сведённое в одну дорожку).
    @discardableResult
    private func stopStreams() -> [Float] {
        var parts: [[Float]] = []
        if #available(macOS 14.2, *), let sys = system as? SystemAudioStream {
            sys.stop()
            parts.append(sys.recorded)
        }
        if let mic {
            mic.stop()
            parts.append(mic.recorded)
        }
        system = nil
        mic = nil
        recordTasks.forEach { $0.cancel() }
        recordTasks.removeAll()
        endRecordingSession()
        return parts.count == 2 ? AudioMixer.mix(parts[0], parts[1]) : (parts.first ?? [])
    }

    /// Запись сохраняется в m4a и попадает в список, как обычный файл.
    private func stopRecording() {
        guard isRecording else { return }
        refreshRecordingClock()
        let samples = stopStreams()
        isRecording = false
        recordingSource = nil
        guard !samples.isEmpty else { return }
        if samples.allSatisfy({ $0 == 0 }) {
            error = "Запись пустая. Если записывали системный звук, разрешите его в Системных настройках → Конфиденциальность и безопасность → Запись экрана и системного аудио."
            return
        }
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

/// Склонение: 1 фрагмент, 2 фрагмента, 5 фрагментов.
func plural(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
    let n10 = n % 10, n100 = n % 100
    if n10 == 1 && n100 != 11 { return one }
    if (2...4).contains(n10) && !(12...14).contains(n100) { return few }
    return many
}
