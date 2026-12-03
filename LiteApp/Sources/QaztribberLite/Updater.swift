import AppKit
import Foundation

/// Обновление из GitHub Releases этого репозитория.
/// Проверка при запуске и раз в 6 часов; установка по кнопке: скачать DMG, достать .app,
/// снять карантин, после выхода заменить приложение и запустить новую версию.
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    struct Release: Equatable {
        let version: String
        let notes: String
        let dmg: URL
    }

    enum State: Equatable { case idle, checking, downloading, installing, failed(String) }

    @Published private(set) var available: Release?
    @Published private(set) var state: State = .idle
    /// Текст для окна после ручной проверки («последняя версия», ошибка сети).
    @Published var checkMessage: String?

    nonisolated static let releasesAPI = URL(string: "https://api.github.com/repos/nnurlan1991/qaztribber_mac_ml2/releases?per_page=20")!
    nonisolated static let dmgName = "QaztribberNative_macOS_arm64.dmg"

    nonisolated static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private var timer: Task<Void, Never>?

    func startPeriodicChecks() {
        guard timer == nil else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                await self?.check(manual: false)
                try? await Task.sleep(nanoseconds: 6 * 3600 * 1_000_000_000)
            }
        }
    }

    func check(manual: Bool) async {
        guard state != .checking, state != .downloading, state != .installing else { return }
        state = .checking
        defer { if state == .checking { state = .idle } }
        do {
            var req = URLRequest(url: Self.releasesAPI, timeoutInterval: 20)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            available = try Self.newest(from: data)
            if manual {
                checkMessage = available.map { "Доступна версия \($0.version)." }
                    ?? "У вас последняя версия (\(Self.currentVersion))."
            }
        } catch {
            NSLog("Qaztribber: проверка обновлений: %@", error.localizedDescription)
            if manual { checkMessage = "Не удалось проверить обновления: \(error.localizedDescription)" }
        }
    }

    /// Самый новый релиз приложения (теги vX.Y.Z с DMG), если он новее текущей версии.
    /// Релизы модели (model-vN) пропускаются.
    nonisolated static func newest(from data: Data) throws -> Release? {
        struct Asset: Decodable { let name: String; let browser_download_url: URL }
        struct Item: Decodable { let tag_name: String; let body: String?; let draft: Bool; let prerelease: Bool; let assets: [Asset] }
        let items = try JSONDecoder().decode([Item].self, from: data)
        let candidates = items.compactMap { item -> Release? in
            guard !item.draft, !item.prerelease, item.tag_name.hasPrefix("v"),
                  let dmg = item.assets.first(where: { $0.name == dmgName }) else { return nil }
            return Release(version: String(item.tag_name.dropFirst()), notes: item.body ?? "", dmg: dmg.browser_download_url)
        }
        let best = candidates.max { isNewer($1.version, than: $0.version) }
        return best.flatMap { isNewer($0.version, than: currentVersion) ? $0 : nil }
    }

    nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    // MARK: - Установка

    func install() {
        guard let release = available, state != .downloading, state != .installing else { return }
        let appURL = Bundle.main.bundleURL
        state = .downloading
        Task {
            do {
                let (tmp, resp) = try await URLSession.shared.download(from: release.dmg)
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                state = .installing
                let staged = try await Task.detached { try Self.stage(dmg: tmp, version: release.version) }.value
                // Запуск не из .app (swift run) или папка без прав на запись: открываем DMG, ставит пользователь.
                guard appURL.pathExtension == "app",
                      FileManager.default.isWritableFile(atPath: appURL.deletingLastPathComponent().path),
                      FileManager.default.isWritableFile(atPath: appURL.path) else {
                    let dmg = staged.deletingLastPathComponent().appendingPathComponent(Self.dmgName)
                    try? FileManager.default.moveItem(at: tmp, to: dmg)
                    NSWorkspace.shared.open(dmg)
                    state = .idle
                    checkMessage = "Нет прав на замену приложения. Перетащите новую версию из открывшегося окна в «Программы»."
                    return
                }
                try Self.launchReplacer(old: appURL, new: staged)
                NSLog("Qaztribber: обновление до %@, перезапуск", release.version)
                NSApp.terminate(nil)
            } catch {
                state = .failed(error.localizedDescription)
                checkMessage = "Не удалось обновить: \(error.localizedDescription)"
            }
        }
    }

    /// Монтирует DMG, копирует из него .app во временную папку, проверяет и снимает карантин.
    nonisolated static func stage(dmg: URL, version: String) throws -> URL {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("qaztribber-update-\(UUID().uuidString)")
        let mount = work.appendingPathComponent("mnt")
        try fm.createDirectory(at: mount, withIntermediateDirectories: true)
        try run("/usr/bin/hdiutil", ["attach", dmg.path, "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path])
        defer { _ = try? run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }
        guard let name = try fm.contentsOfDirectory(atPath: mount.path).first(where: { $0.hasSuffix(".app") }) else {
            throw UpdateError("В DMG нет приложения")
        }
        let staged = work.appendingPathComponent(name)
        try run("/usr/bin/ditto", [mount.appendingPathComponent(name).path, staged.path])
        let info = NSDictionary(contentsOf: staged.appendingPathComponent("Contents/Info.plist"))
        guard info?["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
              info?["CFBundleShortVersionString"] as? String == version else {
            throw UpdateError("В DMG не та версия приложения")
        }
        try run("/usr/bin/xattr", ["-cr", staged.path])
        try run("/usr/bin/codesign", ["--verify", "--deep", staged.path])
        return staged
    }

    /// Фоновый скрипт: ждёт выхода приложения, меняет .app (со старой копией на случай сбоя) и запускает новую версию.
    nonisolated static func launchReplacer(old: URL, new: URL) throws {
        let script = """
        PID="$1"; OLD="$2"; NEW="$3"
        while kill -0 "$PID" 2>/dev/null; do sleep 0.2; done
        rm -rf "$OLD.old"
        if mv "$OLD" "$OLD.old"; then
          if mv "$NEW" "$OLD"; then rm -rf "$OLD.old"; else mv "$OLD.old" "$OLD"; fi
        fi
        xattr -cr "$OLD"
        open -n "$OLD"
        rm -rf "$(dirname "$NEW")"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "nohup /bin/sh -c \"$0\" _ \"$1\" \"$2\" \"$3\" >/dev/null 2>&1 &",
                       script, String(ProcessInfo.processInfo.processIdentifier), old.path, new.path]
        try p.run()
        p.waitUntilExit()
    }

    @discardableResult
    nonisolated static func run(_ tool: String, _ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard p.terminationStatus == 0 else {
            throw UpdateError("\((tool as NSString).lastPathComponent): \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return text
    }
}

struct UpdateError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
