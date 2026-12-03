//! Папки приложения. Windows: %LOCALAPPDATA%\kz.aidilab.qaztribberlight (модель ~830 МБ не должна
//! попадать в перемещаемый профиль Roaming; сама программа ставится в %LOCALAPPDATA%\QaztribberLight,
//! а эту папку деинсталлятор удаляет по галочке «удалить данные»).
//! macOS (для проверки): ~/Library/Application Support/QaztribberLight.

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
    let name = if cfg!(windows) { "kz.aidilab.qaztribberlight" } else { "QaztribberLight" };
    root.unwrap_or_else(std::env::temp_dir).join(name)
}

/// Папка ONNX-модели (manifest.json пишется последним: есть он, значит модель установлена).
pub fn model_dir() -> PathBuf {
    base().join("models").join("multilingual_v2_rnnt_u8")
}

/// Модель v1 (энкодер с int8-весами), её ставили версии до 1.1.2.
pub fn legacy_model_dir() -> PathBuf {
    base().join("models").join("multilingual_v2_rnnt")
}

pub fn session_file() -> PathBuf {
    base().join("session.json")
}

pub fn recordings_dir() -> PathBuf {
    base().join("recordings")
}
