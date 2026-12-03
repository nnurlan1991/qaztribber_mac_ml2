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

pub fn run() {
    tauri::Builder::default()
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
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            app_version,
            initial_files,
            is_supported,
            supported_extensions,
            save_text,
            auth::auth_get,
            auth::auth_sign_in,
            auth::auth_sign_up,
            auth::auth_google,
            auth::auth_cancel_google,
            auth::auth_sign_out,
            auth::auth_refresh,
            download::model_status,
            download::model_download,
            download::model_cancel_download,
            engine::model_languages,
            engine::transcribe,
            engine::cancel_transcription,
            recorder::record_start,
            recorder::record_stop,
            updater::update_get,
            updater::update_check,
            updater::update_install,
        ])
        .run(tauri::generate_context!())
        .expect("ошибка запуска QaztribberLight");
}
