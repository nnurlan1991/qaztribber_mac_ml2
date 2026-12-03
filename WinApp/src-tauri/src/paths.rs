//! Папки приложения. Windows: %LOCALAPPDATA%\QaztribberLight (модель ~830 МБ не должна попадать
//! в перемещаемый профиль Roaming). macOS (для проверки): ~/Library/Application Support/QaztribberLight.

use std::path::PathBuf;

pub fn base() -> PathBuf {
    let root = if cfg!(windows) {
        std::env::var_os("LOCALAPPDATA").map(PathBuf::from)
    } else if cfg!(target_os = "macos") {
        std::env::var_os("HOME").map(|h| PathBuf::from(h).join("Library/Application Support"))
    } else {
        std::env::var_os("XDG_DATA_HOME")
            .map(PathBuf::from)
            .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".local/share")))
    };
    root.unwrap_or_else(std::env::temp_dir).join("QaztribberLight")
}

/// Папка ONNX-модели (manifest.json пишется последним: есть он, значит модель установлена).
pub fn model_dir() -> PathBuf {
    base().join("models").join("multilingual_v2_rnnt")
}

pub fn session_file() -> PathBuf {
    base().join("session.json")
}

pub fn recordings_dir() -> PathBuf {
    base().join("recordings")
}
