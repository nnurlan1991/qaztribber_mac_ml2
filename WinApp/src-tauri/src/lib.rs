//! QaztribberLight: облегчённый транскрибер для Windows (порт Mac-версии Qaztribber Native).
//! Экраны: вход → ожидание одобрения → скачивание модели → список файлов с плеером и очередью.

mod auth;
mod download;
mod engine;
mod paths;
mod recorder;
mod updater;

use tauri::Manager;

#[tauri::command]
fn app_version() -> String {
    env!("CARGO_PKG_VERSION").to_string()
}

/// Файлы, переданные при запуске («Открыть с помощью»).
#[tauri::command]
fn initial_files() -> Vec<String> {
    std::env::args().skip(1).filter(|a| !a.starts_with('-') && std::path::Path::new(a).is_file()).collect()
}

#[tauri::command]
fn is_supported(path: String) -> bool {
    giga_engine::audio::is_supported(std::path::Path::new(&path))
}

#[tauri::command]
fn supported_extensions() -> Vec<String> {
    giga_engine::audio::SUPPORTED_EXTENSIONS.iter().map(|s| s.to_string()).collect()
}

/// Запись текста (TXT/SRT) в выбранный пользователем файл, UTF-8 с BOM для Блокнота.
#[tauri::command]
fn save_text(path: String, content: String) -> Result<(), String> {
    let mut data = vec![0xEF, 0xBB, 0xBF];
    data.extend_from_slice(content.as_bytes());
    std::fs::write(&path, data).map_err(|e| e.to_string())
}

/// Журнал запуска и сбоев: %LOCALAPPDATA%\kz.aidilab.qaztribberlight\qaztribberlight.log.
/// Окно без консоли закрывается молча, поэтому всё важное пишется сюда.
pub fn log_line(msg: &str) {
    use std::io::Write;
    let dir = paths::base();
    let _ = std::fs::create_dir_all(&dir);
    if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(dir.join("qaztribberlight.log")) {
        let _ = writeln!(f, "{} {msg}", chrono::Local::now().format("%Y-%m-%d %H:%M:%S"));
    }
}

/// Ошибка, после которой работать нельзя: в журнал и в окно сообщения.
fn fatal(msg: &str) {
    log_line(msg);
    #[cfg(windows)]
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{MessageBoxW, MB_ICONERROR, MB_OK};
        let wide = |s: &str| s.encode_utf16().chain(std::iter::once(0)).collect::<Vec<u16>>();
        let text = wide(&format!("{msg}\n\nЖурнал: {}", paths::base().join("qaztribberlight.log").display()));
        let title = wide("QaztribberLight");
        unsafe { MessageBoxW(std::ptr::null_mut(), text.as_ptr(), title.as_ptr(), MB_OK | MB_ICONERROR) };
    }
    #[cfg(not(windows))]
    eprintln!("{msg}");
}

/// Журнал: список файлов с результатами между запусками (journal.json в папке данных).
/// Записи приходят из интерфейса как есть, Rust их только хранит.
#[tauri::command]
fn journal_load() -> serde_json::Value {
    std::fs::read(paths::base().join("journal.json"))
        .ok()
        .and_then(|d| serde_json::from_slice(&d).ok())
        .unwrap_or(serde_json::Value::Array(vec![]))
}

#[tauri::command]
fn journal_save(entries: serde_json::Value) -> Result<(), String> {
    let dir = paths::base();
    std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let tmp = dir.join("journal.json.tmp");
    std::fs::write(&tmp, serde_json::to_vec(&entries).map_err(|e| e.to_string())?).map_err(|e| e.to_string())?;
    std::fs::rename(&tmp, dir.join("journal.json")).map_err(|e| e.to_string())
}

#[tauri::command]
fn recordings_dir() -> String {
    paths::recordings_dir().to_string_lossy().into_owned()
}

/// Удаляет запись приложения с диска (в Корзину). Файлы вне папки записей не трогает.
#[tauri::command]
fn delete_recording(path: String) -> Result<(), String> {
    let p = std::path::Path::new(&path);
    let dir = paths::recordings_dir().canonicalize().map_err(|e| e.to_string())?;
    let Ok(file) = p.canonicalize() else { return Ok(()) }; // файла уже нет
    if file.parent() != Some(dir.as_path()) {
        return Err("Это не запись приложения, файл не удалён.".into());
    }
    trash::delete(&file).map_err(|e| format!("Не удалось удалить файл: {e}"))
}

pub fn run() {
    std::panic::set_hook(Box::new(|info| {
        fatal(&format!("Сбой программы: {info}\n{}", std::backtrace::Backtrace::force_capture()));
    }));
    log_line(&format!("Запуск QaztribberLight {} ({})", env!("CARGO_PKG_VERSION"), std::env::consts::OS));
    let result = tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_opener::init())
        .setup(|app| {
            let handle = app.handle().clone();
            app.manage(auth::AuthState::new(&handle));
            app.manage(download::DownloadState::default());
            app.manage(engine::Engine::start(handle.clone()));
            app.manage(recorder::Recorder::default());
            app.manage(updater::UpdaterState::default());
            auth::on_start(&handle);
            updater::start_periodic_checks(handle);
            log_line("Окно создано");
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            app_version,
            initial_files,
            is_supported,
            supported_extensions,
            save_text,
            journal_load,
            journal_save,
            recordings_dir,
            delete_recording,
            auth::auth_get,
            auth::auth_sign_in,
            auth::auth_sign_up,
            auth::auth_google,
            auth::auth_delete_account_google,
            auth::auth_cancel_google,
            auth::auth_sign_out,
            auth::auth_delete_account,
            auth::auth_refresh,
            download::model_status,
            download::model_download,
            download::model_cancel_download,
            engine::model_languages,
            engine::transcribe,
            engine::cancel_transcription,
            recorder::record_start,
            recorder::record_status,
            recorder::record_stop,
            updater::update_get,
            updater::update_check,
            updater::update_install,
        ])
        .run(tauri::generate_context!());
    if let Err(e) = result {
        fatal(&format!("Не удалось запустить QaztribberLight: {e}"));
    }
}
