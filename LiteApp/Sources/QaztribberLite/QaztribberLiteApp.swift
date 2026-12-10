import AppKit
import AVKit
import GigaKit
import SwiftUI
import UniformTypeIdentifiers

final class LiteAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Запуск без .app (swift run) тоже показывает окно и иконку в Dock.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        let refresh = [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                       NSApplication.didChangeOcclusionStateNotification]
        for name in refresh {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { LiteModel.shared.refreshRecordingClock() }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// «Открыть с помощью» в Finder и `open -a Qaztribber файл`: файлы только добавляются в список.
    func application(_ application: NSApplication, open urls: [URL]) {
        NSLog("Qaztribber: open %@", urls.map(\.path).joined(separator: ", "))
        MainActor.assumeIsolated { LiteModel.shared.add(urls: urls) }
    }
}

@main
struct QaztribberLiteApp: App {
    @NSApplicationDelegateAdaptor(LiteAppDelegate.self) private var delegate
    @StateObject private var model = LiteModel.shared
    @StateObject private var auth = AuthModel.shared
    @StateObject private var updater = Updater.shared

    var body: some Scene {
        Window("Qaztribber Native", id: "main") {
            RootView()
                .environmentObject(model)
                .environmentObject(auth)
                .environmentObject(updater)
                .frame(minWidth: 860, minHeight: 540)
                .onAppear { updater.startPeriodicChecks() }
                .alert(updater.checkMessage ?? "", isPresented: Binding(
                    get: { updater.checkMessage != nil }, set: { if !$0 { updater.checkMessage = nil } })) {
                    if updater.available != nil, auth.state == .approved, updater.state.failedMessage == nil {
                        Button("Обновить") { updater.install() }
                        Button("Позже", role: .cancel) {}
                    } else {
                        Button("OK", role: .cancel) {}
                    }
                }
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appInfo) {
                Button("О программе Qaztribber Native") { Credits.showAboutPanel() }
            }
            CommandGroup(after: .appInfo) {
                Button("Проверить обновления…") { Task { await updater.check(manual: true) } }
                if let email = auth.session?.email, auth.state != .signedOut {
                    Button("Выйти из аккаунта (\(email))") { auth.signOut() }
                }
            }
        }
    }
}

// MARK: - Главное окно

struct MainView: View {
    @EnvironmentObject private var model: LiteModel
    @EnvironmentObject private var updater: Updater
    @State private var confirmUpdate = false
    @State private var dropTargeted = false
    @State private var windowWidth: CGFloat = 1200

    private var compactToolbar: Bool { windowWidth < 1400 }
    private var narrowToolbar: Bool { windowWidth < 1000 }

    var body: some View {
        GeometryReader { geo in
            NavigationSplitView {
                FileListView()
                    .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 400)
            } detail: {
                VStack(spacing: 0) {
                    if let error = model.error {
                        HStack(alignment: .top) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            Text(error).textSelection(.enabled)
                            Spacer()
                            Button { model.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
                        }
                        .padding(10)
                        .background(.orange.opacity(0.12))
                    }
                    if let item = model.selected {
                        FileDetailView(item: item).id(item.id)
                    } else {
                        EmptyStateView()
                    }
                }
            }
            .toolbar { toolbar }
            .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
                for provider in providers {
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in
                        if let url { Task { @MainActor in model.add(urls: [url]) } }
                    }
                }
                return !providers.isEmpty
            }
            .overlay {
                if dropTargeted {
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                        .background(Color.accentColor.opacity(0.06))
                        .padding(6)
                        .allowsHitTesting(false)
                }
            }
            .onAppear { updateWindowWidth(geo.size.width) }
            .onChange(of: geo.size.width) { _, width in updateWindowWidth(width) }
        }
    }

    private func updateWindowWidth(_ width: CGFloat) {
        guard abs(windowWidth - width) > 1 else { return }
        windowWidth = width
    }

    @ViewBuilder private func adaptiveLabel(_ title: String, systemImage: String, showTitle: Bool) -> some View {
        if showTitle {
            Label(title, systemImage: systemImage)
        } else {
            Label(title, systemImage: systemImage).labelStyle(.iconOnly)
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { model.chooseFiles() } label: {
                adaptiveLabel("Добавить файлы", systemImage: "plus", showTitle: !compactToolbar)
            }
            .keyboardShortcut("o")
            .help("Добавить аудио или видео (⌘O)")
            if model.isRecording {
                recordingStatus
                Button { model.toggleRecording() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "stop.fill")
                        Text("Остановить")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .keyboardShortcut("r")
                .help("Остановить запись (⌘R)")
            } else {
                Button { model.toggleRecording() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "record.circle").foregroundStyle(.red)
                        Text("Записать")
                    }
                }
                .keyboardShortcut("r")
                .help("Записать: \(model.recordSource.title.lowercased()) (⌘R)")
                recordSourcePicker
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            updateButton(compact: compactToolbar)
            Picker("Язык", selection: $model.language) {
                Text("Язык: авто").tag("auto")
                ForEach(model.languages, id: \.code) { Text($0.name).tag($0.code) }
            }
            .frame(width: narrowToolbar ? 105 : (compactToolbar ? 130 : 170))
            .help("Язык для следующих распознаваний")
            Button { model.enqueueAll() } label: {
                adaptiveLabel("Транскрибировать все", systemImage: "text.badge.plus", showTitle: !compactToolbar)
            }
            .disabled(model.pendingCount == 0)
            .help("Поставить в очередь все нераспознанные файлы")
        }
    }

    private var recordingStatus: some View {
        HStack(spacing: 6) {
            Image(systemName: "record.circle.fill").foregroundStyle(.red)
            Text("Идёт запись").font(.callout.weight(.medium))
            if !narrowToolbar {
                Text(model.currentRecordSource.title)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Text(formatTimer(model.recordSeconds))
                .monospacedDigit()
                .frame(minWidth: 42, alignment: .trailing)
            if !narrowToolbar {
                ProgressView(value: Double(model.recordLevel + 80), total: 80)
                    .frame(width: compactToolbar ? 50 : 70)
                    .tint(model.recordLevel > -6 ? .red : .green)
            }
            if model.systemSilent {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    .help("Системный звук не поступает: проверьте, что звук совещания играет через устройство вывода по умолчанию")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.red.opacity(0.12), in: Capsule())
        .fixedSize()
        .help("Идёт запись: \(model.currentRecordSource.title)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Идёт запись: \(formatTimer(model.recordSeconds)), источник: \(model.currentRecordSource.title)")
    }

    @ViewBuilder private var recordSourcePicker: some View {
        if RecordSource.systemAvailable {
            Menu {
                ForEach(RecordSource.allCases) { source in
                    Button {
                        model.recordSource = source
                    } label: {
                        Label(source.title, systemImage: model.recordSource == source ? "checkmark" : source.icon)
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: model.currentRecordSource.icon)
                    Text(model.currentRecordSource.title).lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
                .frame(width: narrowToolbar ? 158 : (compactToolbar ? 176 : 190))
            }
            .help("Режим записи: \(model.currentRecordSource.title)")
        } else {
            Label("Микрофон", systemImage: "mic")
                .font(.caption).foregroundStyle(.secondary)
                .help("Режим записи: Микрофон")
        }
    }
}

extension MainView {
    /// Кнопка появляется, только когда на GitHub есть версия новее.
    @ViewBuilder func updateButton(compact: Bool) -> some View {
        switch updater.state {
        case .downloading, .installing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                if !compact {
                    Text(updater.state == .downloading ? "Скачивание обновления…" : "Установка…").foregroundStyle(.secondary)
                }
            }
        default:
            if let release = updater.available {
                Button { confirmUpdate = true } label: {
                    if compact {
                        Image(systemName: "arrow.down.circle.fill")
                    } else {
                        Label("Обновить до \(release.version)", systemImage: "arrow.down.circle.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .help(updater.state.failedMessage ?? "Скачать и установить версию \(release.version)")
                .confirmationDialog("Обновить до версии \(release.version)?", isPresented: $confirmUpdate) {
                    Button("Обновить и перезапустить") { updater.install() }
                    Button("Позже", role: .cancel) {}
                } message: {
                    Text(updateMessage(release))
                }
            }
        }
    }

    private func updateMessage(_ release: Updater.Release) -> String {
        var text = release.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if let err = updater.state.failedMessage { text = "Прошлая попытка: \(err)\n\n" + text }
        if model.isBusy { text += "\n\nИдёт распознавание: оно будет прервано, результат незаконченных файлов не сохранится." }
        return text + "\n\nПриложение закроется и откроется уже новой версией. Модель скачивать заново не нужно."
    }
}

extension Updater.State {
    var failedMessage: String? { if case .failed(let m) = self { m } else { nil } }
}

/// Разработчик и контакт для обратной связи.
enum Credits {
    static let company = "ТОО Aidi-Lab"
    static let telegram = URL(string: "https://t.me/nurlan_nursultan")!

    @MainActor static func showAboutPanel() {
        let credits = NSMutableAttributedString(
            string: "Разработано \(company)\nЗамечания и предложения: ",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        credits.append(NSAttributedString(string: "t.me/nurlan_nursultan",
                                          attributes: [.font: NSFont.systemFont(ofSize: 11), .link: telegram]))
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        credits.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: credits.length))
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
        NSApp.activate(ignoringOtherApps: true)
    }
}

// MARK: - Список файлов

struct FileListView: View {
    @EnvironmentObject private var model: LiteModel
    @EnvironmentObject private var auth: AuthModel
    @State private var showAccount = false

    var body: some View {
        List(selection: $model.selection) {
            ForEach(model.items) { item in
                FileRow(item: item)
                    .tag(item.id)
                    .contextMenu {
                        if item.canEnqueue { Button("Транскрибировать") { model.enqueue(item.id) } }
                        if item.status == .queued || item.status == .processing { Button("Отменить") { model.cancel(item.id) } }
                        Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                        Divider()
                        Button(model.isRecording(item) ? "Удалить запись…" : "Убрать из списка", role: .destructive) {
                            model.remove(item.id)
                        }
                    }
            }
        }
        .overlay {
            if model.items.isEmpty {
                Text("Список пуст").foregroundStyle(.secondary)
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                if model.loadingModel || model.isWorking {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(model.loadingModel ? "Загрузка модели…" : "Идёт распознавание").font(.caption)
                        Spacer()
                    }
                    .padding(8)
                }
                Divider()
                if auth.state != .signedOut, let session = auth.session {
                    Button { showAccount = true } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "person.crop.circle")
                                .font(.system(size: 20)).foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(session.email).lineLimit(1).truncationMode(.middle)
                                Text(session.provider == "google" ? "Google" : "Email")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .help("Учётная запись: \(session.email)")
                    Divider()
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Qaztribber Native \(Updater.currentVersion)")
                        .help("Версия приложения. Обновления: меню Qaztribber Native → «Проверить обновления…»")
                    Text("Разработано ТОО Aidi-Lab")
                    Link("Замечания и предложения: @nurlan_nursultan", destination: Credits.telegram)
                        .help(Credits.telegram.absoluteString)
                }
                .font(.caption2).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10).padding(.vertical, 6)
            }
            .background(.bar)
        }
        .sheet(isPresented: $showAccount) { AccountView() }
    }
}

struct FileRow: View {
    let item: FileItem

    var body: some View {
        HStack(spacing: 10) {
            StatusIcon(status: item.status)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 6) {
                    if let d = item.duration { Text(formatDuration(d)).monospacedDigit() }
                    Text(statusText)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if item.status == .processing {
                    ProgressView(value: item.progress).controlSize(.small)
                    Text(item.stage).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
        }
        .padding(.vertical, 3)
    }

    private var statusText: String {
        switch item.status {
        case .added: return "Не распознан"
        case .queued: return "В очереди"
        case .processing: return "Распознаётся \(Int(item.progress * 100))%"
        case .done: return "Готово"
        case .failed: return "Ошибка"
        case .cancelled: return "Отменён"
        }
    }
}

struct StatusIcon: View {
    let status: FileItem.Status

    var body: some View {
        Group {
            switch status {
            case .added: Image(systemName: "waveform").foregroundStyle(.secondary)
            case .queued: Image(systemName: "clock").foregroundStyle(.orange)
            case .processing: Image(systemName: "waveform.badge.magnifyingglass").foregroundStyle(Color.accentColor)
            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
            case .cancelled: Image(systemName: "xmark.circle").foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 18))
        .frame(width: 24)
    }
}

// MARK: - Карточка файла: плеер, кнопка, текст

struct FileDetailView: View {
    @EnvironmentObject private var model: LiteModel
    let item: FileItem

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name).font(.title2.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Text(item.url.deletingLastPathComponent().path).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.head)
            }

            PlayerView(url: item.url)
                .frame(height: isVideo ? 260 : 64)
                .clipShape(RoundedRectangle(cornerRadius: 10))

            actionBar

            if !item.log.isEmpty || item.status == .queued {
                StatusPanel(item: item)
            }

            if let error = item.error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
            }

            if item.transcript != nil {
                transcriptView
            } else {
                Spacer()
            }
        }
        .padding(20)
    }

    private var isVideo: Bool {
        UTType(filenameExtension: item.url.pathExtension)?.conforms(to: .movie) ?? false
    }

    @ViewBuilder private var actionBar: some View {
        HStack(spacing: 12) {
            switch item.status {
            case .queued, .processing:
                if item.status == .processing {
                    ProgressView(value: item.progress).frame(maxWidth: 260)
                    Text("\(Int(item.progress * 100))%").monospacedDigit().foregroundStyle(.secondary)
                } else {
                    Label("В очереди", systemImage: "clock").foregroundStyle(.orange)
                }
                Button { model.cancel(item.id) } label: { Label("Отменить", systemImage: "xmark") }
            default:
                Button { model.enqueue(item.id) } label: {
                    Label(item.status == .done ? "Распознать заново" : "Транскрибировать",
                          systemImage: item.status == .done ? "arrow.clockwise" : "waveform.and.mic")
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.return, modifiers: .command)
            }
            Spacer()
        }
    }

    private var transcriptView: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Текст").font(.headline)
                Spacer()
                Toggle("Без пунктуации", isOn: $model.showRaw).toggleStyle(.checkbox)
                Button { model.copy(item) } label: { Label("Копировать", systemImage: "doc.on.doc") }
                Menu {
                    Button("Текст (.txt)") { model.save(item) }
                    Button("Субтитры (.srt)") { model.saveSRT(item) }
                } label: { Label("Сохранить", systemImage: "square.and.arrow.down") }
                    .fixedSize()
            }
            ScrollView {
                Text(model.text(of: item).isEmpty ? "Речь не распознана" : model.text(of: item))
                    .font(.system(size: 15))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}

/// Системный плеер AVKit: воспроизведение, перемотка, громкость. Для аудио показывается только панель.
struct PlayerView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.player = AVPlayer(url: url)
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {}

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}

struct EmptyStateView: View {
    @EnvironmentObject private var model: LiteModel

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "square.and.arrow.down.on.square").font(.system(size: 52)).foregroundStyle(.secondary)
            Text("Перетащите сюда аудио- или видеофайлы").font(.title3)
            Text("Файлы появятся в списке слева: их можно прослушать и поставить в очередь на распознавание.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 380)
            HStack {
                Button { model.chooseFiles() } label: { Label("Выбрать файлы…", systemImage: "plus") }
                Button { model.toggleRecording() } label: { Label("Записать: \(model.recordSource.title.lowercased())", systemImage: model.recordSource.icon) }
            }
            .controlSize(.large)
            Text("Казахский, русский и другие языки. Всё работает локально, без интернета.")
                .font(.caption).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Строка состояния: текущий этап, прошедшее время, журнал этапов.
struct StatusPanel: View {
    let item: FileItem
    @State private var expanded = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if item.status == .processing || item.status == .queued {
                    ProgressView().controlSize(.small)
                } else {
                    StatusIcon(status: item.status).font(.system(size: 14))
                }
                Text(item.stage).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Spacer()
                if let started = item.startedAt {
                    if item.status == .processing {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Text(formatDuration(Date().timeIntervalSince(started))).monospacedDigit().foregroundStyle(.secondary)
                        }
                    } else if let finished = item.finishedAt {
                        Text(formatDuration(finished.timeIntervalSince(started))).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                if !item.log.isEmpty {
                    Button { expanded.toggle() } label: {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    }
                    .buttonStyle(.borderless)
                    .help(expanded ? "Скрыть журнал" : "Показать журнал этапов")
                }
            }
            if expanded && !item.log.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(item.log.enumerated()), id: \.offset) { i, line in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(String(format: "%6.1f с", line.t)).foregroundStyle(.tertiary)
                                    Text(line.text).foregroundStyle(i == item.log.count - 1 ? .primary : .secondary)
                                }
                                .id(i)
                            }
                        }
                        .font(.system(size: 11, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                    }
                    .frame(maxHeight: 110)
                    .onChange(of: item.log.count) { _, n in proxy.scrollTo(n - 1, anchor: .bottom) }
                }
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.15)))
    }
}

func formatDuration(_ seconds: Double) -> String {
    let s = Int(seconds.rounded())
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
}

/// Часы записи: секунды только увеличиваются, без округления вверх и скачков.
func formatTimer(_ seconds: Double) -> String {
    let s = max(0, Int(seconds))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
}
