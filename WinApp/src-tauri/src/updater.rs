//! Обновление из GitHub Releases того же репозитория, что и Mac-версия (порт `Updater.swift`).
//! Релизы vX.Y.Z общие: в релизе лежат и DMG, и установщик Windows. Релизы без установщика
//! Windows и релизы модели (model-vN) пропускаются. Проверка при запуске и раз в 6 часов,
//! установка по кнопке: скачать установщик, запустить его в пассивном режиме и выйти.

use std::sync::Mutex;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use tauri::{AppHandle, Emitter, Manager};

const RELEASES_API: &str = "https://api.github.com/repos/nnurlan1991/qaztribber_mac_ml2/releases?per_page=20";
pub const SETUP_NAME: &str = "QaztribberLight_Windows_x64_setup.exe";

#[derive(Clone, Serialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct UpdateSnapshot {
    /// idle | checking | downloading | installing | failed
    state: String,
    available: Option<Release>,
    error: Option<String>,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Release {
    version: String,
    notes: String,
    url: String,
    size: u64,
}

#[derive(Default)]
pub struct UpdaterState {
    snap: Mutex<UpdateSnapshot>,
}

fn update(app: &AppHandle, f: impl FnOnce(&mut UpdateSnapshot)) -> UpdateSnapshot {
    let st = app.state::<UpdaterState>();
    let snap = {
        let mut s = st.snap.lock().unwrap();
        f(&mut s);
        s.clone()
    };
    let _ = app.emit("update", snap.clone());
    snap
}

pub fn current_version() -> &'static str {
    env!("CARGO_PKG_VERSION")
}

pub fn is_newer(a: &str, b: &str) -> bool {
    let p = |s: &str| s.split('.').map(|x| x.parse::<u64>().unwrap_or(0)).collect::<Vec<_>>();
    let (x, y) = (p(a), p(b));
    for i in 0..x.len().max(y.len()) {
        let (l, r) = (x.get(i).copied().unwrap_or(0), y.get(i).copied().unwrap_or(0));
        if l != r {
            return l > r;
        }
    }
    false
}

#[derive(Deserialize)]
struct Asset {
    name: String,
    browser_download_url: String,
    size: u64,
}

#[derive(Deserialize)]
struct Item {
    tag_name: String,
    body: Option<String>,
    draft: bool,
    prerelease: bool,
    assets: Vec<Asset>,
}

fn newest(items: Vec<Item>) -> Option<Release> {
    items
        .into_iter()
        .filter(|i| !i.draft && !i.prerelease && i.tag_name.starts_with('v'))
        .filter_map(|i| {
            let a = i.assets.into_iter().find(|a| a.name == SETUP_NAME)?;
            Some(Release {
                version: i.tag_name[1..].to_string(),
                notes: i.body.unwrap_or_default(),
                url: a.browser_download_url,
                size: a.size,
            })
        })
        .fold(None, |best: Option<Release>, r| match best {
            Some(b) if !is_newer(&r.version, &b.version) => Some(b),
            _ => Some(r),
        })
        .filter(|r| is_newer(&r.version, current_version()))
}

fn client() -> reqwest::Client {
    reqwest::Client::builder()
        .user_agent(format!("QaztribberLight/{}", current_version()))
        .connect_timeout(Duration::from_secs(20))
        .build()
        .expect("http")
}

async fn check(app: &AppHandle) -> Result<Option<Release>, String> {
    let resp = client()
        .get(RELEASES_API)
        .header("Accept", "application/vnd.github+json")
        .timeout(Duration::from_secs(20))
        .send()
        .await
        .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        return Err(format!("GitHub ответил {}", resp.status()));
    }
    let items: Vec<Item> = resp.json().await.map_err(|e| e.to_string())?;
    let found = newest(items);
    update(app, |s| s.available = found.clone());
    Ok(found)
}

pub fn start_periodic_checks(app: AppHandle) {
    tauri::async_runtime::spawn(async move {
        loop {
            let busy = matches!(app.state::<UpdaterState>().snap.lock().unwrap().state.as_str(), "downloading" | "installing");
            if !busy {
                if let Err(e) = check(&app).await {
                    eprintln!("QaztribberLight: проверка обновлений: {e}");
                }
            }
            tokio::time::sleep(Duration::from_secs(6 * 3600)).await;
        }
    });
}

#[tauri::command]
pub fn update_get(app: AppHandle) -> UpdateSnapshot {
    app.state::<UpdaterState>().snap.lock().unwrap().clone()
}

/// Ручная проверка: возвращает текст для окна сообщения.
#[tauri::command]
pub async fn update_check(app: AppHandle) -> Result<String, String> {
    match check(&app).await {
        Ok(Some(r)) => Ok(format!("Доступна версия {}.", r.version)),
        Ok(None) => Ok(format!("У вас последняя версия ({}).", current_version())),
        Err(e) => Err(format!("Не удалось проверить обновления: {e}")),
    }
}

#[tauri::command]
pub async fn update_install(app: AppHandle) -> Result<(), String> {
    let release = {
        let s = app.state::<UpdaterState>().snap.lock().unwrap().clone();
        if matches!(s.state.as_str(), "downloading" | "installing") {
            return Ok(());
        }
        s.available.ok_or("Обновление не найдено")?
    };
    update(&app, |s| {
        s.state = "downloading".into();
        s.error = None;
    });
    let result = install(&app, &release).await;
    if let Err(e) = &result {
        update(&app, |s| {
            s.state = "failed".into();
            s.error = Some(e.clone());
        });
    }
    result
}

async fn install(app: &AppHandle, release: &Release) -> Result<(), String> {
    let resp = client().get(&release.url).send().await.map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        return Err(format!("HTTP {}", resp.status()));
    }
    let data = resp.bytes().await.map_err(|e| e.to_string())?;
    // Подписи Microsoft нет, поэтому проверяем хотя бы размер и сигнатуру exe.
    if (release.size > 0 && data.len() as u64 != release.size) || !data.starts_with(b"MZ") {
        return Err("Скачанный установщик повреждён, попробуйте ещё раз".into());
    }
    update(app, |s| s.state = "installing".into());
    let path = std::env::temp_dir().join(format!("QaztribberLight_{}_setup.exe", release.version));
    std::fs::write(&path, &data).map_err(|e| e.to_string())?;
    if cfg!(windows) {
        // NSIS-установщик Tauri: /P пассивный режим с полосой прогресса, /R запустить приложение после
        // установки, /UPDATE режим обновления (без повторного создания ярлыков).
        std::process::Command::new(&path)
            .args(["/P", "/R", "/UPDATE"])
            .spawn()
            .map_err(|e| format!("Не удалось запустить установщик: {e}"))?;
        app.exit(0);
        Ok(())
    } else {
        Err(format!("Автоустановка только на Windows. Установщик сохранён: {}", path.display()))
    }
}
