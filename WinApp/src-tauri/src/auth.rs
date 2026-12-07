//! Вход как в multiQaztribber и Mac-версии: тот же Firebase-проект `qaztribber`, документ
//! `users/{uid}` с approved=false, одобрение администратором через бота @qaztriberbot или админку.
//! Firebase SDK нет: REST API Auth и Firestore. Ключ API публичный по замыслу Firebase,
//! защиту обеспечивают правила Firestore (клиент не может менять approved).

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use base64::Engine as _;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tauri::{AppHandle, Emitter, Manager};

use crate::paths;

const API_KEY: &str = "AIzaSyBIztJV9xay0LS6t4lfaJJ1Vo5sTRimHt0";
const PROJECT_ID: &str = "qaztribber";
const AUTH_SERVER: &str = "https://qaztribber.aidi-lab.kz/admin";

/// Сохранённая сессия: refresh token и кэш одобрения для работы без интернета.
#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct StoredSession {
    uid: String,
    email: String,
    display_name: String,
    provider: String,
    refresh_token: String,
    approved: bool,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AuthSnapshot {
    state: &'static str, // loading | signedOut | pending | approved
    email: String,
    display_name: String,
    provider: String,
    error: Option<String>,
    busy: bool,
    waiting_for_browser: bool,
}

struct Inner {
    state: &'static str,
    session: Option<StoredSession>,
    error: Option<String>,
    busy: bool,
    waiting: bool,
    id_token: Option<String>,
    expiry: Instant,
}

pub struct AuthState {
    inner: Mutex<Inner>,
    http: reqwest::Client,
    polling: AtomicBool,
    google_gen: AtomicU64,
}

/// Ошибка: `Fatal` (токен отозван, пользователь отключён) выкидывает из аккаунта, `Net` нет.
enum AErr {
    Fatal(String),
    Net(String),
}

impl From<reqwest::Error> for AErr {
    fn from(e: reqwest::Error) -> Self {
        AErr::Net(format!("Нет связи с сервером. Проверьте интернет. ({e})"))
    }
}

impl AErr {
    fn message(self) -> String {
        match self {
            AErr::Fatal(m) | AErr::Net(m) => m,
        }
    }
}

fn error_text(code: &str) -> String {
    let base = code.split(' ').next().unwrap_or(code);
    match base {
        "INVALID_LOGIN_CREDENTIALS" | "INVALID_PASSWORD" | "EMAIL_NOT_FOUND" => "Неверный email или пароль".into(),
        "EMAIL_EXISTS" => "Этот email уже зарегистрирован. Войдите.".into(),
        "INVALID_EMAIL" => "Некорректный email".into(),
        "WEAK_PASSWORD" => "Пароль должен быть не короче 6 символов".into(),
        "TOO_MANY_ATTEMPTS_TRY_LATER" => "Слишком много попыток. Попробуйте позже.".into(),
        "USER_DISABLED" => "Аккаунт отключён администратором".into(),
        "MISSING_PASSWORD" => "Введите пароль".into(),
        _ => format!("Ошибка авторизации: {code}"),
    }
}

fn claims(jwt: &str) -> Value {
    let part = jwt.split('.').nth(1).unwrap_or("");
    base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(part.trim_end_matches('='))
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or(Value::Null)
}

fn str_of(v: &Value, key: &str) -> Option<String> {
    v.get(key).and_then(|x| x.as_str()).filter(|s| !s.is_empty()).map(String::from)
}

impl AuthState {
    pub fn new(_app: &AppHandle) -> AuthState {
        let stored: Option<StoredSession> =
            std::fs::read(paths::session_file()).ok().and_then(|d| serde_json::from_slice(&d).ok());
        // Ранее одобренный пользователь сразу попадает в приложение, даже без сети.
        let state = match &stored {
            Some(s) if s.approved => "approved",
            Some(_) => "loading",
            None => "signedOut",
        };
        AuthState {
            inner: Mutex::new(Inner {
                state,
                session: stored,
                error: None,
                busy: false,
                waiting: false,
                id_token: None,
                expiry: Instant::now(),
            }),
            http: reqwest::Client::builder()
                .timeout(Duration::from_secs(30))
                .build()
                .expect("http"),
            polling: AtomicBool::new(false),
            google_gen: AtomicU64::new(0),
        }
    }

    fn snapshot(&self) -> AuthSnapshot {
        let i = self.inner.lock().unwrap();
        AuthSnapshot {
            state: i.state,
            email: i.session.as_ref().map(|s| s.email.clone()).unwrap_or_default(),
            display_name: i.session.as_ref().map(|s| s.display_name.clone()).unwrap_or_default(),
            provider: i.session.as_ref().map(|s| s.provider.clone()).unwrap_or_default(),
            error: i.error.clone(),
            busy: i.busy,
            waiting_for_browser: i.waiting,
        }
    }

    fn save(&self) {
        let i = self.inner.lock().unwrap();
        if let Some(s) = &i.session {
            let path = paths::session_file();
            let _ = std::fs::create_dir_all(path.parent().unwrap());
            if let Ok(data) = serde_json::to_vec(s) {
                let _ = std::fs::write(&path, data);
            }
        }
    }

    fn sign_out_inner(&self) {
        self.google_gen.fetch_add(1, Ordering::SeqCst);
        let mut i = self.inner.lock().unwrap();
        i.session = None;
        i.id_token = None;
        i.state = "signedOut";
        i.waiting = false;
        let _ = std::fs::remove_file(paths::session_file());
    }

    async fn identity(&self, method: &str, body: Value) -> Result<Value, AErr> {
        let url = format!("https://identitytoolkit.googleapis.com/v1/accounts:{method}?key={API_KEY}");
        let resp = self.http.post(url).json(&body).send().await?;
        let ok = resp.status().is_success();
        let v: Value = resp.json().await.unwrap_or(Value::Null);
        if !ok {
            let code = v.pointer("/error/message").and_then(|m| m.as_str()).unwrap_or("UNKNOWN");
            return Err(AErr::Net(error_text(code)));
        }
        Ok(v)
    }

    async fn valid_id_token(&self) -> Result<String, AErr> {
        let refresh = {
            let i = self.inner.lock().unwrap();
            if let Some(t) = &i.id_token {
                if Instant::now() < i.expiry {
                    return Ok(t.clone());
                }
            }
            i.session.as_ref().map(|s| s.refresh_token.clone()).ok_or(AErr::Fatal("Нет сессии".into()))?
        };
        let resp = self
            .http
            .post(format!("https://securetoken.googleapis.com/v1/token?key={API_KEY}"))
            .form(&[("grant_type", "refresh_token"), ("refresh_token", refresh.as_str())])
            .send()
            .await?;
        let ok = resp.status().is_success();
        let v: Value = resp.json().await.unwrap_or(Value::Null);
        if !ok {
            let msg = v.pointer("/error/message").and_then(|m| m.as_str()).unwrap_or("TOKEN_ERROR");
            return Err(AErr::Fatal(if msg.starts_with("USER_DISABLED") {
                "Аккаунт отключён администратором".into()
            } else {
                "Сессия истекла, войдите снова".into()
            }));
        }
        let token = str_of(&v, "id_token").ok_or(AErr::Fatal("Сессия истекла, войдите снова".into()))?;
        let secs: u64 = str_of(&v, "expires_in").and_then(|s| s.parse().ok()).unwrap_or(3600);
        let mut i = self.inner.lock().unwrap();
        i.id_token = Some(token.clone());
        i.expiry = Instant::now() + Duration::from_secs(secs.saturating_sub(120));
        if let (Some(r), Some(s)) = (str_of(&v, "refresh_token"), i.session.as_mut()) {
            s.refresh_token = r;
        }
        drop(i);
        self.save();
        Ok(token)
    }

    fn docs_base() -> String {
        format!("https://firestore.googleapis.com/v1/projects/{PROJECT_ID}/databases/(default)/documents")
    }

    /// None, если документа нет.
    async fn fetch_approved(&self, uid: &str, token: &str) -> Result<Option<bool>, AErr> {
        let resp = self.http.get(format!("{}/users/{uid}", Self::docs_base())).bearer_auth(token).send().await?;
        match resp.status().as_u16() {
            404 => Ok(None),
            200 => {
                let v: Value = resp.json().await.unwrap_or(Value::Null);
                Ok(Some(v.pointer("/fields/approved/booleanValue").and_then(|b| b.as_bool()).unwrap_or(false)))
            }
            c => Err(AErr::Net(format!("Ошибка сервера ({c})"))),
        }
    }

    /// Создаёт users/{uid} с approved=false, как multiQaztribber. Если документ уже есть, правила отказывают: это норма.
    async fn ensure_user_document(&self) -> Result<(), AErr> {
        let Some(s) = self.inner.lock().unwrap().session.clone() else { return Ok(()) };
        let token = self.valid_id_token().await?;
        let ts = chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Secs, true);
        let body = json!({"fields": {
            "uid": {"stringValue": s.uid},
            "email": {"stringValue": s.email},
            "displayName": {"stringValue": s.display_name},
            "provider": {"stringValue": s.provider},
            "approved": {"booleanValue": false},
            "createdAt": {"timestampValue": ts},
        }});
        let _ = self
            .http
            .post(format!("{}/users?documentId={}", Self::docs_base(), s.uid))
            .bearer_auth(token)
            .json(&body)
            .send()
            .await;
        Ok(())
    }

    async fn complete_sign_in(&self, v: Value, fallback_email: &str) -> Result<(), AErr> {
        let token = str_of(&v, "idToken").ok_or(AErr::Net("Пустой ответ сервера авторизации".into()))?;
        let refresh = str_of(&v, "refreshToken").ok_or(AErr::Net("Пустой ответ сервера авторизации".into()))?;
        let c = claims(&token);
        let uid = str_of(&v, "localId").or_else(|| str_of(&c, "user_id")).unwrap_or_default();
        let email = str_of(&v, "email").or_else(|| str_of(&c, "email")).unwrap_or_else(|| fallback_email.to_string());
        let name = str_of(&v, "displayName").or_else(|| str_of(&c, "name")).unwrap_or_default();
        let provider = if c.pointer("/firebase/sign_in_provider").and_then(|p| p.as_str()) == Some("google.com")
            || str_of(&c, "provider").as_deref() == Some("google")
        {
            "google"
        } else {
            "email"
        };
        let secs: u64 = str_of(&v, "expiresIn").and_then(|s| s.parse().ok()).unwrap_or(3600);
        {
            let mut i = self.inner.lock().unwrap();
            i.id_token = Some(token);
            i.expiry = Instant::now() + Duration::from_secs(secs.saturating_sub(120));
            i.session = Some(StoredSession {
                uid,
                email,
                display_name: name,
                provider: provider.into(),
                refresh_token: refresh,
                approved: false,
            });
        }
        self.save();
        self.ensure_user_document().await?;
        Ok(())
    }

    async fn delete_account_on_server(&self, id_token: &str) -> Result<(), AErr> {
        let resp = self
            .http
            .delete(format!("{AUTH_SERVER}/api/account"))
            .bearer_auth(id_token)
            .send()
            .await?;
        let ok = resp.status().is_success();
        let v: Value = resp.json().await.unwrap_or(Value::Null);
        if !ok {
            let msg = str_of(&v, "message")
                .or_else(|| str_of(&v, "error"))
                .unwrap_or_else(|| "Не удалось удалить аккаунт".into());
            return Err(AErr::Net(msg));
        }
        Ok(())
    }
}

fn emit(app: &AppHandle) {
    let snap = app.state::<AuthState>().snapshot();
    let _ = app.emit("auth", snap);
}

/// Проверяет users/{uid}.approved. Сетевые ошибки не выкидывают одобренного пользователя.
async fn refresh_status(app: &AppHandle) {
    let st = app.state::<AuthState>();
    let Some(s) = st.inner.lock().unwrap().session.clone() else {
        st.inner.lock().unwrap().state = "signedOut";
        emit(app);
        return;
    };
    let result: Result<bool, AErr> = async {
        let token = st.valid_id_token().await?;
        let approved = st.fetch_approved(&s.uid, &token).await?;
        if approved.is_none() {
            st.ensure_user_document().await?;
        }
        Ok(approved == Some(true))
    }
    .await;
    match result {
        Ok(approved) => {
            {
                let mut i = st.inner.lock().unwrap();
                if let Some(sess) = i.session.as_mut() {
                    sess.approved = approved;
                }
                i.state = if approved { "approved" } else { "pending" };
            }
            st.save();
        }
        Err(AErr::Fatal(m)) => {
            st.sign_out_inner();
            st.inner.lock().unwrap().error = Some(m);
        }
        Err(AErr::Net(_)) => {
            let mut i = st.inner.lock().unwrap();
            if i.state == "loading" {
                i.state = if s.approved { "approved" } else { "pending" };
            }
        }
    }
    emit(app);
    if st.inner.lock().unwrap().state == "pending" {
        start_polling(app.clone());
    }
}

/// Пока заявка ждёт одобрения, статус проверяется каждые 5 секунд.
fn start_polling(app: AppHandle) {
    let st = app.state::<AuthState>();
    if st.polling.swap(true, Ordering::SeqCst) {
        return;
    }
    tauri::async_runtime::spawn(async move {
        loop {
            tokio::time::sleep(Duration::from_secs(5)).await;
            if app.state::<AuthState>().inner.lock().unwrap().state != "pending" {
                break;
            }
            // refresh_status не запустит второй цикл: флаг polling уже стоит.
            refresh_status(&app).await;
        }
        app.state::<AuthState>().polling.store(false, Ordering::SeqCst);
    });
}

pub fn on_start(app: &AppHandle) {
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        let has_session = app.state::<AuthState>().inner.lock().unwrap().session.is_some();
        if has_session {
            refresh_status(&app).await;
        }
    });
}

async fn run_auth<F, Fut>(app: AppHandle, body: F) -> AuthSnapshot
where
    F: FnOnce(AppHandle) -> Fut,
    Fut: std::future::Future<Output = Result<(), AErr>>,
{
    {
        let st = app.state::<AuthState>();
        let mut i = st.inner.lock().unwrap();
        i.error = None;
        i.busy = true;
    }
    emit(&app);
    let result = body(app.clone()).await;
    {
        let st = app.state::<AuthState>();
        let mut i = st.inner.lock().unwrap();
        i.busy = false;
        if let Err(e) = result {
            i.error = Some(e.message());
        }
    }
    emit(&app);
    app.state::<AuthState>().snapshot()
}

#[tauri::command]
pub fn auth_get(app: AppHandle) -> AuthSnapshot {
    app.state::<AuthState>().snapshot()
}

async fn password_auth(app: AppHandle, method: &'static str, email: String, password: String) -> AuthSnapshot {
    run_auth(app, move |app| async move {
        let st = app.state::<AuthState>();
        let email = email.trim().to_string();
        let v = st
            .identity(method, json!({"email": email, "password": password, "returnSecureToken": true}))
            .await?;
        st.complete_sign_in(v, &email).await?;
        refresh_status(&app).await;
        Ok(())
    })
    .await
}

#[tauri::command]
pub async fn auth_sign_in(app: AppHandle, email: String, password: String) -> Result<AuthSnapshot, String> {
    Ok(password_auth(app, "signInWithPassword", email, password).await)
}

#[tauri::command]
pub async fn auth_sign_up(app: AppHandle, email: String, password: String) -> Result<AuthSnapshot, String> {
    Ok(password_auth(app, "signUp", email, password).await)
}

async fn google_flow(app: AppHandle, delete_account: bool) -> Result<(), String> {
    let st = app.state::<AuthState>();
    let gen = st.google_gen.fetch_add(1, Ordering::SeqCst) + 1;
    {
        let mut i = st.inner.lock().unwrap();
        i.error = None;
        i.waiting = true;
    }
    emit(&app);
    let alive = |app: &AppHandle| app.state::<AuthState>().google_gen.load(Ordering::SeqCst) == gen;
    let result: Result<(), AErr> = async {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Start {
            session_id: String,
            auth_url: String,
        }
        let start: Start = st
            .http
            .post(format!("{AUTH_SERVER}/api/auth/google/start"))
            .send()
            .await
            .map_err(|e| AErr::Net(format!("Нет связи с сервером авторизации ({e})")))?
            .json()
            .await
            .map_err(|e| AErr::Net(format!("Сервер авторизации ответил неожиданно ({e})")))?;
        tauri_plugin_opener::open_url(format!("{AUTH_SERVER}{}", start.auth_url), None::<&str>)
            .map_err(|e| AErr::Net(format!("Не удалось открыть браузер: {e}")))?;
        for _ in 0..300 {
            tokio::time::sleep(Duration::from_secs(1)).await;
            if !alive(&app) {
                return Ok(());
            }
            let url = format!("{AUTH_SERVER}/api/auth/google/poll?session={}", start.session_id);
            let Ok(resp) = st.http.get(url).send().await else { continue };
            let Ok(poll) = resp.json::<Value>().await else { continue };
            match poll.get("status").and_then(|s| s.as_str()) {
                Some("done") => {
                    if let Some(token) = str_of(&poll, "customToken") {
                        st.inner.lock().unwrap().busy = true;
                        emit(&app);
                        let v = st.identity("signInWithCustomToken", json!({"token": token, "returnSecureToken": true})).await;
                        let r = match v {
                            Ok(v) if delete_account => {
                                let id_token = str_of(&v, "idToken").unwrap_or_default();
                                let c = claims(&id_token);
                                let uid = str_of(&v, "localId").or_else(|| str_of(&c, "user_id")).unwrap_or_default();
                                let current = st.inner.lock().unwrap().session.clone();
                                match current {
                                    Some(s) if s.uid == uid => st.delete_account_on_server(&id_token).await,
                                    Some(s) => Err(AErr::Net(format!(
                                        "Выбран другой аккаунт. Для удаления войдите как {}.",
                                        s.email
                                    ))),
                                    None => Err(AErr::Net("Нет текущей сессии".into())),
                                }
                            }
                            Ok(v) => st.complete_sign_in(v, "").await,
                            Err(e) => Err(e),
                        };
                        st.inner.lock().unwrap().busy = false;
                        r?;
                        if delete_account {
                            st.sign_out_inner();
                        } else {
                            refresh_status(&app).await;
                        }
                        if let Some(w) = app.get_webview_window("main") {
                            let _ = w.set_focus();
                        }
                        return Ok(());
                    }
                }
                Some("error") => {
                    return Err(AErr::Net(str_of(&poll, "error").unwrap_or("Ошибка входа через Google".into())))
                }
                _ => {}
            }
        }
        Err(AErr::Net("Время ожидания истекло: вход в браузере не завершён за 5 минут".into()))
    }
    .await;
    if alive(&app) {
        let mut i = st.inner.lock().unwrap();
        i.waiting = false;
        if let Err(e) = result {
            i.error = Some(e.message());
        }
    }
    emit(&app);
    Ok(())
}

/// Вход через Google как в multiQaztribber: сервер открывает страницу входа в браузере,
/// приложение опрашивает результат и получает customToken.
#[tauri::command]
pub async fn auth_google(app: AppHandle) -> Result<(), String> {
    google_flow(app, false).await
}

#[tauri::command]
pub async fn auth_delete_account_google(app: AppHandle) -> Result<(), String> {
    google_flow(app, true).await
}

#[tauri::command]
pub fn auth_cancel_google(app: AppHandle) {
    let st = app.state::<AuthState>();
    st.google_gen.fetch_add(1, Ordering::SeqCst);
    st.inner.lock().unwrap().waiting = false;
    emit(&app);
}

#[tauri::command]
pub fn auth_sign_out(app: AppHandle) {
    let st = app.state::<AuthState>();
    st.sign_out_inner();
    st.inner.lock().unwrap().error = None;
    emit(&app);
}

#[tauri::command]
pub async fn auth_delete_account(app: AppHandle, password: String) -> AuthSnapshot {
    run_auth(app, move |app| async move {
        let st = app.state::<AuthState>();
        let current = st.inner.lock().unwrap().session.clone().ok_or(AErr::Fatal("Нет сессии".into()))?;
        let v = st
            .identity(
                "signInWithPassword",
                json!({"email": current.email, "password": password, "returnSecureToken": true}),
            )
            .await?;
        let id_token = str_of(&v, "idToken").ok_or(AErr::Net("Пустой ответ сервера авторизации".into()))?;
        let c = claims(&id_token);
        let uid = str_of(&v, "localId").or_else(|| str_of(&c, "user_id")).unwrap_or_default();
        if uid != current.uid {
            return Err(AErr::Net("Пароль относится к другому аккаунту".into()));
        }
        st.delete_account_on_server(&id_token).await?;
        st.sign_out_inner();
        Ok(())
    })
    .await
}

#[tauri::command]
pub async fn auth_refresh(app: AppHandle) -> Result<AuthSnapshot, String> {
    refresh_status(&app).await;
    Ok(app.state::<AuthState>().snapshot())
}
