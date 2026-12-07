import AppKit
import SwiftUI

/// Порядок экранов: вход → ожидание одобрения → скачивание модели → приложение.
struct RootView: View {
    @EnvironmentObject private var auth: AuthModel
    @StateObject private var downloader = ModelDownloader()
    @State private var modelReady = ModelDownloader.isInstalled

    var body: some View {
        switch auth.state {
        case .loading:
            ProgressView("Проверка доступа…").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .signedOut:
            AuthView()
        case .pending:
            PendingView()
        case .approved:
            if modelReady {
                MainView()
            } else {
                DownloadView(downloader: downloader) {
                    LiteModel.shared.reloadManifest()
                    modelReady = true
                }
            }
        }
    }
}

/// Общая рамка экранов до входа: иконка, заголовок, карточка.
struct GateCard<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 18) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 96, height: 96)
            VStack(spacing: 6) {
                Text(title).font(.title.weight(.semibold))
                Text(subtitle).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            content.frame(width: 340)
            VStack(spacing: 2) {
                Text("Версия \(Updater.currentVersion) · Разработано \(Credits.company)")
                Link("Замечания и предложения: @nurlan_nursultan", destination: Credits.telegram)
            }
            .font(.caption).foregroundStyle(.tertiary)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct AuthView: View {
    @EnvironmentObject private var auth: AuthModel
    @State private var register = false
    @State private var email = ""
    @State private var password = ""

    var body: some View {
        GateCard(title: "Qaztribber Native",
                 subtitle: register ? "Создайте аккаунт. После регистрации доступ откроет администратор."
                                    : "Войдите тем же аккаунтом, что и в QazTriber") {
            VStack(spacing: 12) {
                TextField("Email", text: $email)
                    .textContentType(.username)
                    .textFieldStyle(.roundedBorder)
                SecureField(register ? "Пароль (от 6 символов)" : "Пароль", text: $password)
                    .textContentType(register ? .newPassword : .password)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(submit)
                if let error = auth.error {
                    Text(error).font(.callout).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading)
                }
                Button(action: submit) {
                    HStack {
                        if auth.busy { ProgressView().controlSize(.small) }
                        Text(register ? "Зарегистрироваться" : "Войти")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(auth.busy || email.isEmpty || password.isEmpty)

                HStack { VStack { Divider() }; Text("или").foregroundStyle(.secondary).font(.caption); VStack { Divider() } }

                if auth.waitingForBrowser {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Завершите вход в браузере…").foregroundStyle(.secondary)
                        Spacer()
                        Button("Отмена") { auth.cancelGoogle() }
                    }
                } else {
                    Button { auth.signInWithGoogle() } label: {
                        Label("Войти через Google", systemImage: "globe").frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                    .disabled(auth.busy)
                }

                Button(register ? "Уже есть аккаунт? Войти" : "Нет аккаунта? Зарегистрироваться") {
                    register.toggle()
                    auth.error = nil
                }
                .buttonStyle(.link)
                .padding(.top, 4)
            }
        }
    }

    private func submit() {
        guard !email.isEmpty, !password.isEmpty else { return }
        register ? auth.signUp(email: email, password: password) : auth.signIn(email: email, password: password)
    }
}

struct PendingView: View {
    @EnvironmentObject private var auth: AuthModel

    var body: some View {
        GateCard(title: "Ожидает одобрения",
                 subtitle: "Заявка отправлена администратору. Приложение откроется само, как только доступ одобрят.") {
            VStack(spacing: 14) {
                ProgressView().controlSize(.small)
                if let email = auth.session?.email, !email.isEmpty {
                    Text(email).font(.callout).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Проверить сейчас") { Task { await auth.refreshStatus() } }
                    Button("Выйти") { auth.signOut() }
                }
            }
        }
    }
}

struct AccountView: View {
    @EnvironmentObject private var auth: AuthModel
    @EnvironmentObject private var model: LiteModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDelete = false
    @State private var passwordAlert = false
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Учётная запись").font(.title2.weight(.semibold))
                Spacer()
                Button("Готово") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            if let session = auth.session {
                HStack(spacing: 12) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 40)).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(session.email).font(.headline).lineLimit(1).truncationMode(.middle)
                        if !session.displayName.isEmpty {
                            Text(session.displayName).foregroundStyle(.secondary)
                        }
                        Text(session.provider == "google" ? "Вход через Google" : "Вход по email и паролю")
                            .font(.caption).foregroundStyle(.secondary)
                        Text(auth.state == .approved ? "Доступ одобрен" : "Ожидает одобрения")
                            .font(.caption).foregroundStyle(auth.state == .approved ? .green : .orange)
                    }
                }
            }
            if let error = auth.error {
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            if auth.waitingForBrowser {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Подтвердите вход в браузере…").foregroundStyle(.secondary)
                    Spacer()
                    Button("Отмена") { auth.cancelGoogle() }
                }
            }
            Divider()
            HStack {
                Button("Выйти из аккаунта") {
                    auth.signOut()
                    dismiss()
                }
                Spacer()
                Button("Удалить аккаунт…", role: .destructive) { confirmDelete = true }
                    .disabled(auth.busy || auth.waitingForBrowser || model.isRecording)
            }
            Text(model.isRecording
                 ? "Остановите запись перед удалением аккаунта."
                 : "Удаление необратимо: будут удалены аккаунт и доступ к приложению. Локальные записи и модель останутся на компьютере.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(width: 440)
        .confirmationDialog("Удалить аккаунт?", isPresented: $confirmDelete) {
            Button("Продолжить", role: .destructive) {
                if auth.session?.provider == "google" {
                    auth.deleteAccountWithGoogle()
                } else {
                    password = ""
                    passwordAlert = true
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Будут удалены аккаунт \(auth.session?.email ?? "") и его данные на сервере. Восстановить доступ будет нельзя.")
        }
        .alert("Подтвердите паролем", isPresented: $passwordAlert) {
            SecureField("Пароль", text: $password)
            Button("Удалить", role: .destructive) {
                Task { if await auth.deleteAccount(password: password) { dismiss() } }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Введите пароль от \(auth.session?.email ?? ""), чтобы удалить аккаунт.")
        }
    }
}

struct DownloadView: View {
    @ObservedObject var downloader: ModelDownloader
    let onDone: @MainActor () -> Void

    var body: some View {
        GateCard(title: "Загрузка модели распознавания",
                 subtitle: "Нужна один раз, около 830 МБ. Потом всё работает без интернета.") {
            VStack(spacing: 12) {
                switch downloader.state {
                case .idle, .done:
                    Button { downloader.start(onDone: onDone) } label: {
                        Label("Скачать модель", systemImage: "arrow.down.circle").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                case .downloading, .verifying:
                    ProgressView(value: downloader.fraction)
                    HStack {
                        Text(downloader.state == .verifying ? "Проверка \(downloader.currentFile)…"
                             : String(format: "%.0f из %.0f МБ", Double(downloader.downloaded) / 1e6, Double(downloader.total) / 1e6))
                            .monospacedDigit().foregroundStyle(.secondary).font(.callout)
                        Spacer()
                        Button("Отмена") { downloader.cancel() }
                    }
                case .failed(let message):
                    Text("Не удалось скачать: \(message)").foregroundStyle(.red).font(.callout)
                    Button("Повторить (докачка продолжится)") { downloader.start(onDone: onDone) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .onAppear { if downloader.state == .idle { downloader.start(onDone: onDone) } }
    }
}
