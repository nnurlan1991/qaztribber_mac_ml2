import CryptoKit
import Foundation

/// Скачивание ONNX-модели при первом запуске.
/// Зеркала как в multiQaztribber: быстрое (GitHub Releases, CDN) основное, сервер qaztribber.aidi-lab.kz запасное.
/// Зеркала чередуются при повторах, до 5 попыток на файл, докачка через Range, проверка sha256.
/// manifest.json пишется последним: пока его нет, модель считается не установленной.
@MainActor
final class ModelDownloader: ObservableObject {
    enum State: Equatable { case idle, downloading, verifying, failed(String), done }

    static let modelVersion = "v1"
    static let mirrors = [
        "https://github.com/nnurlan1991/qaztribber_mac_ml2/releases/download/model-\(modelVersion)",
        "https://qaztribber.aidi-lab.kz/models/macos-native/\(modelVersion)",
    ]
    static let maxAttempts = 5

    @Published private(set) var state: State = .idle
    @Published private(set) var downloaded: Int64 = 0
    @Published private(set) var total: Int64 = 0
    @Published private(set) var currentFile = ""

    private var task: Task<Void, Never>?

    var fraction: Double { total > 0 ? Double(downloaded) / Double(total) : 0 }

    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: LiteModel.modelDirectory.appendingPathComponent("manifest.json").path)
    }

    func start(onDone: @escaping @MainActor () -> Void) {
        guard task == nil else { return }
        state = .downloading
        task = Task {
            do {
                try await download()
                state = .done
                onDone()
            } catch is CancellationError {
                state = .idle
            } catch {
                state = .failed(error.localizedDescription)
            }
            task = nil
        }
    }

    func cancel() { task?.cancel() }

    private func download() async throws {
        let dir = LiteModel.modelDirectory
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. Манифест (маленький) с любого зеркала.
        var manifestData: Data?
        var lastError: Error?
        for attempt in 0..<Self.maxAttempts where manifestData == nil {
            let base = Self.mirrors[attempt % Self.mirrors.count]
            do {
                let (data, resp) = try await URLSession.shared.data(from: URL(string: "\(base)/manifest.json")!)
                if (resp as? HTTPURLResponse)?.statusCode == 200 { manifestData = data } else { throw URLError(.badServerResponse) }
            } catch { lastError = error }
        }
        guard let manifestData else { throw lastError ?? URLError(.cannotConnectToHost) }
        struct Index: Decodable { let files: [String: String]; let sizes: [String: Int64]? }
        let index = try JSONDecoder().decode(Index.self, from: manifestData)
        total = index.sizes?.values.reduce(0, +) ?? 0
        downloaded = 0

        // 2. Файлы по одному: уже скачанные и проверенные пропускаются.
        for name in index.files.keys.sorted() {
            try Task.checkCancellation()
            currentFile = name
            let target = dir.appendingPathComponent(name)
            let expectedSize = index.sizes?[name]
            if let size = (try? fm.attributesOfItem(atPath: target.path))?[.size] as? Int64,
               expectedSize == nil || size == expectedSize, try await Self.sha256(target) == index.files[name] {
                downloaded += size
                continue
            }
            let part = dir.appendingPathComponent(name + ".part")
            let before = downloaded
            var ok = false
            for attempt in 0..<Self.maxAttempts {
                try Task.checkCancellation()
                let base = Self.mirrors[attempt % Self.mirrors.count]
                do {
                    try await RangeDownload.fetch(url: URL(string: "\(base)/\(name)")!, to: part) { [weak self] bytes in
                        Task { @MainActor in self?.downloaded = before + bytes }
                    }
                    state = .verifying
                    guard try await Self.sha256(part) == index.files[name] else {
                        try? fm.removeItem(at: part)  // испорченный файл качаем заново
                        throw URLError(.cannotDecodeContentData)
                    }
                    state = .downloading
                    try? fm.removeItem(at: target)
                    try fm.moveItem(at: part, to: target)
                    ok = true
                    break
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    state = .downloading
                    lastError = error
                    NSLog("Qaztribber: %@ с %@, попытка %d: %@", name, base, attempt + 1, error.localizedDescription)
                    try? await Task.sleep(nanoseconds: UInt64(min(8, 1 << attempt)) * 1_000_000_000)
                }
            }
            guard ok else { throw lastError ?? URLError(.cannotConnectToHost) }
            downloaded = before + (expectedSize ?? 0)
        }

        // 3. Манифест в конце: модель готова.
        try manifestData.write(to: dir.appendingPathComponent("manifest.json"), options: .atomic)
    }

    nonisolated static func sha256(_ url: URL) async throws -> String {
        try await Task.detached(priority: .utility) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hasher = SHA256()
            while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }
}

/// Докачка в файл `.part`: продолжает с текущего размера через заголовок Range.
final class RangeDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let file: FileHandle
    private var written: Int64
    private let onProgress: @Sendable (Int64) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var lastReport = Date.distantPast

    private init(file: FileHandle, offset: Int64, onProgress: @escaping @Sendable (Int64) -> Void) {
        self.file = file
        written = offset
        self.onProgress = onProgress
    }

    static func fetch(url: URL, to part: URL, onProgress: @escaping @Sendable (Int64) -> Void) async throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: part.path) { fm.createFile(atPath: part.path, contents: nil) }
        let offset = (try? fm.attributesOfItem(atPath: part.path))?[.size] as? Int64 ?? 0
        let handle = try FileHandle(forWritingTo: part)
        try handle.seekToEnd()
        let delegate = RangeDownload(file: handle, offset: offset, onProgress: onProgress)
        var req = URLRequest(url: url, timeoutInterval: 60)
        if offset > 0 { req.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate(); try? handle.close() }
        let dataTask = session.dataTask(with: req)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                delegate.continuation = c
                dataTask.resume()
            }
        } onCancel: { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 200 && written > 0 {
            // Сервер не поддержал Range: начинаем файл заново.
            try? file.truncate(atOffset: 0)
            written = 0
        }
        completionHandler(code == 200 || code == 206 ? .allow : .cancel)
        if code != 200 && code != 206 { continuation?.resume(throwing: URLError(.badServerResponse)); continuation = nil }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do { try file.write(contentsOf: data) } catch { dataTask.cancel(); return }
        written += Int64(data.count)
        if Date().timeIntervalSince(lastReport) > 0.2 { lastReport = Date(); onProgress(written) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        onProgress(written)
        if let error {
            continuation?.resume(throwing: (error as? URLError)?.code == .cancelled ? CancellationError() : error)
        } else {
            continuation?.resume()
        }
        continuation = nil
    }
}
