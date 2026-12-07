import AppKit
import Foundation

/// Вход как в multiQaztribber: тот же Firebase-проект `qaztribber`, документ `users/{uid}` с approved=false,
/// одобрение админом через бота @qaztriberbot. Firebase SDK не используется: REST API Auth и Firestore.
/// Ключ API публичный по замыслу Firebase, защита обеспечивается правилами Firestore.
enum Firebase {
    static let apiKey = "AIzaSyBIztJV9xay0LS6t4lfaJJ1Vo5sTRimHt0"
    static let projectId = "qaztribber"
    static let authServer = "https://qaztribber.aidi-lab.kz/admin"
}

struct AuthError: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    static func from(code: String) -> AuthError {
        let base = code.split(separator: " ").first.map(String.init) ?? code
        switch base {
        case "INVALID_LOGIN_CREDENTIALS", "INVALID_PASSWORD", "EMAIL_NOT_FOUND": return AuthError(message: "Неверный email или пароль")
        case "EMAIL_EXISTS": return AuthError(message: "Этот email уже зарегистрирован. Войдите.")
        case "INVALID_EMAIL": return AuthError(message: "Некорректный email")
        case "WEAK_PASSWORD": return AuthError(message: "Пароль должен быть не короче 6 символов")
        case "TOO_MANY_ATTEMPTS_TRY_LATER": return AuthError(message: "Слишком много попыток. Попробуйте позже.")
        case "USER_DISABLED": return AuthError(message: "Аккаунт отключён администратором")
        case "MISSING_PASSWORD": return AuthError(message: "Введите пароль")
        default: return AuthError(message: "Ошибка авторизации: \(code)")
        }
    }
}

/// Сохранённая сессия: refresh token и кэш одобрения для работы без интернета.
struct StoredSession: Codable {
    var uid: String
    var email: String
    var displayName: String
    var provider: String
    var refreshToken: String
    var approved: Bool
}

@MainActor
final class AuthModel: ObservableObject {
    enum State: Equatable { case loading, signedOut, pending, approved }

    static let shared = AuthModel()

    @Published private(set) var state: State = .loading
    @Published private(set) var session: StoredSession?
    @Published var error: String?
    @Published private(set) var busy = false
    @Published private(set) var waitingForBrowser = false

    private var idToken: String?
    private var idTokenExpiry = Date.distantPast
    private var pollTask: Task<Void, Never>?
    private var googleTask: Task<Void, Never>?

    /// Файл с правами 0600 в Application Support. Keychain не используем: у ad-hoc подписи
    /// каждая новая сборка спрашивала бы доступ к связке ключей.
    private static let sessionFile = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Qaztribber-Mac-ML2/session.json")

    init() {
        if let data = try? Data(contentsOf: Self.sessionFile),
           let stored = try? JSONDecoder().decode(StoredSession.self, from: data) {
            session = stored
            // Раньше одобренный пользователь сразу попадает в приложение, даже без сети.
            state = stored.approved ? .approved : .loading
            Task { await self.refreshStatus() }
        } else {
            state = .signedOut
        }
    }

    // MARK: Вход

    func signIn(email: String, password: String) { run { try await self.passwordAuth("signInWithPassword", email, password) } }
    func signUp(email: String, password: String) { run { try await self.passwordAuth("signUp", email, password) } }

    func signInWithGoogle() {
        googleTask?.cancel()
        error = nil
        waitingForBrowser = true
        googleTask = Task {
            defer { waitingForBrowser = false }
            do {
                let json = try await googleIdentity()
                try await completeSignIn(json, fallbackEmail: "")
                NSApp.activate(ignoringOtherApps: true)
            } catch is CancellationError {
            } catch let e as URLError {
                error = "Нет связи с сервером авторизации (\(e.code.rawValue))"
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    /// Браузерный вход Google: возвращает свежие токены Firebase, не меняя текущую сессию.
    private func googleIdentity() async throws -> [String: Any] {
        struct Start: Decodable { let sessionId: String; let authUrl: String }
        var req = URLRequest(url: URL(string: "\(Firebase.authServer)/api/auth/google/start")!)
        req.httpMethod = "POST"
        let (data, _) = try await URLSession.shared.data(for: req)
        let start = try JSONDecoder().decode(Start.self, from: data)
        NSWorkspace.shared.open(URL(string: Firebase.authServer + start.authUrl)!)
        struct Poll: Decodable { let status: String; let customToken: String?; let error: String? }
        for _ in 0..<300 {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let url = URL(string: "\(Firebase.authServer)/api/auth/google/poll?session=\(start.sessionId)")!
            guard let (pd, _) = try? await URLSession.shared.data(from: url),
                  let poll = try? JSONDecoder().decode(Poll.self, from: pd) else { continue }
            if poll.status == "done", let token = poll.customToken {
                return try await identity("signInWithCustomToken", ["token": token, "returnSecureToken": true])
            }
            if poll.status == "error" { throw AuthError(message: poll.error ?? "Ошибка входа через Google") }
        }
        throw AuthError(message: "Время ожидания истекло: вход в браузере не завершён за 5 минут")
    }

    func cancelGoogle() { googleTask?.cancel() }

    func signOut() {
        pollTask?.cancel()
        googleTask?.cancel()
        session = nil
        idToken = nil
        try? FileManager.default.removeItem(at: Self.sessionFile)
        state = .signedOut
    }

    // MARK: Удаление аккаунта

    /// Email: повторный вход паролем, затем сервер удаляет Auth и users/{uid}.
    func deleteAccount(password: String) async -> Bool {
        guard let current = session else { return false }
        error = nil
        busy = true
        defer { busy = false }
        do {
            let json = try await identity("signInWithPassword", [
                "email": current.email, "password": password, "returnSecureToken": true,
            ])
            guard let token = json["idToken"] as? String else {
                throw AuthError(message: "Пустой ответ сервера авторизации")
            }
            let claims = Self.claims(of: token)
            let uid = (json["localId"] as? String) ?? (claims["user_id"] as? String) ?? ""
            guard uid == current.uid else { throw AuthError(message: "Пароль относится к другому аккаунту") }
            try await deleteAccountOnServer(idToken: token)
            signOut()
            return true
        } catch let e as URLError {
            error = "Нет связи с сервером (\(e.code.rawValue)). Аккаунт не удалён."
        } catch {
            self.error = error.localizedDescription
        }
        return false
    }

    /// Google: повторный вход в браузере; аккаунт должен совпасть с текущим.
    func deleteAccountWithGoogle() {
        guard let current = session else { return }
        googleTask?.cancel()
        error = nil
        waitingForBrowser = true
        googleTask = Task {
            defer { waitingForBrowser = false; busy = false }
            do {
                let json = try await googleIdentity()
                guard let token = json["idToken"] as? String else {
                    throw AuthError(message: "Пустой ответ сервера авторизации")
                }
                let claims = Self.claims(of: token)
                let uid = (json["localId"] as? String) ?? (claims["user_id"] as? String) ?? ""
                guard uid == current.uid else {
                    throw AuthError(message: "Выбран другой аккаунт. Для удаления войдите как \(current.email).")
                }
                busy = true
                try await deleteAccountOnServer(idToken: token)
                signOut()
                NSApp.activate(ignoringOtherApps: true)
            } catch is CancellationError {
            } catch let e as URLError {
                error = "Нет связи с сервером (\(e.code.rawValue)). Аккаунт не удалён."
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func deleteAccountOnServer(idToken: String) async throws {
        var req = URLRequest(url: URL(string: "\(Firebase.authServer)/api/account")!)
        req.httpMethod = "DELETE"
        req.setValue("Bearer \(idToken)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let message = (json?["message"] as? String) ?? (json?["error"] as? String)
                ?? "Не удалось удалить аккаунт"
            throw AuthError(message: message)
        }
    }

    private func run(_ body: @escaping () async throws -> Void) {
        error = nil
        busy = true
        Task {
            defer { busy = false }
            do { try await body() } catch let e as URLError {
                error = "Нет связи с сервером (\(e.code.rawValue)). Проверьте интернет."
            } catch { self.error = error.localizedDescription }
        }
    }

    private func passwordAuth(_ method: String, _ email: String, _ password: String) async throws {
        let json = try await identity(method, ["email": email.trimmingCharacters(in: .whitespaces), "password": password,
                                               "returnSecureToken": true])
        try await completeSignIn(json, fallbackEmail: email)
    }

    private func completeSignIn(_ json: [String: Any], fallbackEmail: String) async throws {
        guard let token = json["idToken"] as? String, let refresh = json["refreshToken"] as? String else {
            throw AuthError(message: "Пустой ответ сервера авторизации")
        }
        let claims = Self.claims(of: token)
        let uid = (json["localId"] as? String) ?? (claims["user_id"] as? String) ?? ""
        let email = (json["email"] as? String) ?? (claims["email"] as? String) ?? fallbackEmail
        let name = (json["displayName"] as? String) ?? (claims["name"] as? String) ?? ""
        let provider = (claims["provider"] as? String) == "google" ? "google" : "email"
        idToken = token
        idTokenExpiry = Date().addingTimeInterval(Double(json["expiresIn"] as? String ?? "3600").map { $0 - 120 } ?? 3000)
        session = StoredSession(uid: uid, email: email, displayName: name, provider: provider, refreshToken: refresh, approved: false)
        save()
        try await ensureUserDocument()
        await refreshStatus()
    }

    // MARK: Статус одобрения

    /// Проверяет users/{uid}.approved. Сетевые ошибки не выкидывают одобренного пользователя.
    func refreshStatus() async {
        guard var s = session else { state = .signedOut; return }
        do {
            let token = try await validIdToken()
            let approved = try await fetchApproved(uid: s.uid, token: token)
            if approved == nil { try await ensureUserDocument() }
            s.approved = approved == true
            session = s
            save()
            state = s.approved ? .approved : .pending
        } catch let e as AuthError {
            // Токен отозван, пользователь удалён или отключён: выходим.
            error = e.message
            signOut()
            return
        } catch {
            if state == .loading { state = s.approved ? .approved : .pending }
        }
        if state == .pending { startPolling() } else { pollTask?.cancel() }
    }

    private func startPolling() {
        guard pollTask == nil || pollTask!.isCancelled else { return }
        pollTask = Task {
            while !Task.isCancelled, state == .pending {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled { break }
                await refreshStatus()
            }
            pollTask = nil
        }
    }

    private func validIdToken() async throws -> String {
        if let idToken, Date() < idTokenExpiry { return idToken }
        guard let s = session else { throw AuthError(message: "Нет сессии") }
        var req = URLRequest(url: URL(string: "https://securetoken.googleapis.com/v1/token?key=\(Firebase.apiKey)")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = "grant_type=refresh_token&refresh_token=\(s.refreshToken)".data(using: .utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if (resp as? HTTPURLResponse)?.statusCode != 200 {
            let msg = ((json["error"] as? [String: Any])?["message"] as? String) ?? "TOKEN_ERROR"
            throw AuthError(message: msg.hasPrefix("USER_DISABLED") ? "Аккаунт отключён администратором"
                                                                   : "Сессия истекла, войдите снова")
        }
        guard let token = json["id_token"] as? String else { throw AuthError(message: "Сессия истекла, войдите снова") }
        idToken = token
        idTokenExpiry = Date().addingTimeInterval(Double(json["expires_in"] as? String ?? "3600").map { $0 - 120 } ?? 3000)
        if let r = json["refresh_token"] as? String, var s2 = session { s2.refreshToken = r; session = s2; save() }
        return token
    }

    private var docsBase: String {
        "https://firestore.googleapis.com/v1/projects/\(Firebase.projectId)/databases/(default)/documents"
    }

    /// nil, если документа нет.
    private func fetchApproved(uid: String, token: String) async throws -> Bool? {
        var req = URLRequest(url: URL(string: "\(docsBase)/users/\(uid)")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 404 { return nil }
        guard code == 200 else { throw URLError(.badServerResponse) }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let fields = json?["fields"] as? [String: Any]
        return ((fields?["approved"] as? [String: Any])?["booleanValue"] as? Bool) ?? false
    }

    /// Создаёт users/{uid} с approved=false, как multiQaztribber. Если документ уже есть, правила отказывают: это норма.
    private func ensureUserDocument() async throws {
        guard let s = session else { return }
        let token = try await validIdToken()
        let ts = ISO8601DateFormatter().string(from: Date())
        let body: [String: Any] = ["fields": [
            "uid": ["stringValue": s.uid],
            "email": ["stringValue": s.email],
            "displayName": ["stringValue": s.displayName],
            "provider": ["stringValue": s.provider],
            "approved": ["booleanValue": false],
            "createdAt": ["timestampValue": ts],
        ]]
        var req = URLRequest(url: URL(string: "\(docsBase)/users?documentId=\(s.uid)")!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        _ = try? await URLSession.shared.data(for: req)
    }

    // MARK: Помощники

    private func identity(_ method: String, _ body: [String: Any]) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "https://identitytoolkit.googleapis.com/v1/accounts:\(method)?key=\(Firebase.apiKey)")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if (resp as? HTTPURLResponse)?.statusCode != 200 {
            throw AuthError.from(code: ((json["error"] as? [String: Any])?["message"] as? String) ?? "UNKNOWN")
        }
        return json
    }

    private func save() {
        guard let session, let data = try? JSONEncoder().encode(session) else { return }
        let dir = Self.sessionFile.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: Self.sessionFile, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.sessionFile.path)
    }

    static func claims(of jwt: String) -> [String: Any] {
        let parts = jwt.split(separator: ".")
        guard parts.count > 1 else { return [:] }
        var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
}
