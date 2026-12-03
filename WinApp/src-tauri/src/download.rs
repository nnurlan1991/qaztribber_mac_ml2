//! Скачивание ONNX-модели при первом запуске (порт `ModelDownloader.swift`).
//! Модель v2 для Windows: те же файлы, что у Mac-версии, но веса энкодера int8 в uint8
//! (на x86 без VNNI ядро U8S8 считает с насыщением и теряет пунктуацию, U8U8 — нет).
//! Зеркало 1 GitHub Release `model-v2-win` (CDN), зеркало 2 сервер qaztribber.aidi-lab.kz.
//! Зеркала чередуются, до 5 попыток на файл, докачка через Range, проверка sha256.
//! manifest.json пишется последним: пока его нет, модель не установлена.

use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use futures_util::StreamExt;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tauri::{AppHandle, Emitter, Manager};
use tokio::io::AsyncWriteExt;

use crate::paths;

const MODEL_VERSION: &str = "v2";
const MAX_ATTEMPTS: usize = 5;

fn mirrors() -> [String; 2] {
    [
        format!("https://github.com/nnurlan1991/qaztribber_mac_ml2/releases/download/model-{MODEL_VERSION}-win"),
        format!("https://qaztribber.aidi-lab.kz/models/windows/{MODEL_VERSION}"),
    ]
}

#[derive(Clone, Serialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct DownloadSnapshot {
    state: String, // idle | downloading | verifying | failed | done
    downloaded: u64,
    total: u64,
    file: String,
    error: Option<String>,
}

pub struct DownloadState {
    snap: Mutex<DownloadSnapshot>,
    running: AtomicBool,
    cancel: Mutex<Option<Arc<AtomicBool>>>,
}

impl Default for DownloadState {
    fn default() -> Self {
        DownloadState {
            snap: Mutex::new(DownloadSnapshot { state: "idle".into(), ..Default::default() }),
            running: AtomicBool::new(false),
            cancel: Mutex::new(None),
        }
    }
}

fn update(app: &AppHandle, f: impl FnOnce(&mut DownloadSnapshot)) {
    let st = app.state::<DownloadState>();
    let snap = {
        let mut s = st.snap.lock().unwrap();
        f(&mut s);
        s.clone()
    };
    let _ = app.emit("download", snap);
}

pub fn is_installed() -> bool {
    paths::model_dir().join("manifest.json").exists()
}

#[tauri::command]
pub fn model_status(app: AppHandle) -> serde_json::Value {
    let snap = app.state::<DownloadState>().snap.lock().unwrap().clone();
    serde_json::json!({ "installed": is_installed(), "download": snap })
}

#[tauri::command]
pub fn model_download(app: AppHandle) {
    let st = app.state::<DownloadState>();
    if st.running.swap(true, Ordering::SeqCst) {
        return;
    }
    let cancel = Arc::new(AtomicBool::new(false));
    *st.cancel.lock().unwrap() = Some(cancel.clone());
    update(&app, |s| {
        s.state = "downloading".into();
        s.error = None;
    });
    tauri::async_runtime::spawn(async move {
        let result = download(&app, &cancel).await;
        update(&app, |s| match result {
            Ok(()) => s.state = "done".into(),
            Err(_) if cancel.load(Ordering::SeqCst) => s.state = "idle".into(),
            Err(e) => {
                s.state = "failed".into();
                s.error = Some(e);
            }
        });
        app.state::<DownloadState>().running.store(false, Ordering::SeqCst);
    });
}

#[tauri::command]
pub fn model_cancel_download(app: AppHandle) {
    if let Some(c) = app.state::<DownloadState>().cancel.lock().unwrap().as_ref() {
        c.store(true, Ordering::SeqCst);
    }
}

#[derive(Deserialize)]
struct Index {
    files: HashMap<String, String>,
    #[serde(default)]
    sizes: HashMap<String, u64>,
}

async fn download(app: &AppHandle, cancel: &AtomicBool) -> Result<(), String> {
    let dir = paths::model_dir();
    tokio::fs::create_dir_all(&dir).await.map_err(|e| e.to_string())?;
    let client = reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(20))
        .read_timeout(Duration::from_secs(60))
        .build()
        .map_err(|e| e.to_string())?;
    let mirrors = mirrors();

    // 1. Манифест (маленький) с любого зеркала.
    let mut manifest: Option<Vec<u8>> = None;
    let mut last_error = String::from("нет связи");
    for attempt in 0..MAX_ATTEMPTS {
        let base = &mirrors[attempt % mirrors.len()];
        match client.get(format!("{base}/manifest.json")).send().await {
            Ok(r) if r.status().is_success() => match r.bytes().await {
                Ok(b) => {
                    manifest = Some(b.to_vec());
                    break;
                }
                Err(e) => last_error = e.to_string(),
            },
            Ok(r) => last_error = format!("{base}: HTTP {}", r.status()),
            Err(e) => last_error = e.to_string(),
        }
    }
    let manifest = manifest.ok_or(format!("Не удалось получить список файлов модели: {last_error}"))?;
    let index: Index = serde_json::from_slice(&manifest).map_err(|e| format!("manifest.json: {e}"))?;
    let total: u64 = index.sizes.values().sum();
    update(app, |s| {
        s.total = total;
        s.downloaded = 0;
    });

    // 2. Файлы по одному: уже скачанные и проверенные пропускаются.
    let mut names: Vec<&String> = index.files.keys().collect();
    names.sort();
    let mut done: u64 = 0;
    for name in names {
        if cancel.load(Ordering::SeqCst) {
            return Err("отменено".into());
        }
        let expected_hash = &index.files[name];
        let expected_size = index.sizes.get(name).copied();
        update(app, |s| s.file = name.clone());
        let target = dir.join(name);
        if let Ok(meta) = std::fs::metadata(&target) {
            if expected_size.map(|e| e == meta.len()).unwrap_or(true) && sha256(&target).await? == *expected_hash {
                done += meta.len();
                update(app, |s| s.downloaded = done);
                continue;
            }
        }
        let part = dir.join(format!("{name}.part"));
        let mut ok = false;
        for attempt in 0..MAX_ATTEMPTS {
            if cancel.load(Ordering::SeqCst) {
                return Err("отменено".into());
            }
            let base = &mirrors[attempt % mirrors.len()];
            let url = format!("{base}/{name}");
            match fetch_range(app, &client, &url, &part, done, cancel).await {
                Ok(()) => {
                    update(app, |s| s.state = "verifying".into());
                    let hash = sha256(&part).await?;
                    update(app, |s| s.state = "downloading".into());
                    if hash != *expected_hash {
                        let _ = tokio::fs::remove_file(&part).await; // испорченный файл качаем заново
                        last_error = format!("{name}: не совпала контрольная сумма");
                    } else {
                        let _ = tokio::fs::remove_file(&target).await;
                        tokio::fs::rename(&part, &target).await.map_err(|e| e.to_string())?;
                        ok = true;
                        break;
                    }
                }
                Err(e) => {
                    if cancel.load(Ordering::SeqCst) {
                        return Err("отменено".into());
                    }
                    last_error = e;
                    eprintln!("QaztribberLight: {name} с {base}, попытка {}: {last_error}", attempt + 1);
                }
            }
            tokio::time::sleep(Duration::from_secs((1u64 << attempt).min(8))).await;
        }
        if !ok {
            return Err(last_error);
        }
        done += expected_size.unwrap_or_else(|| std::fs::metadata(&target).map(|m| m.len()).unwrap_or(0));
        update(app, |s| s.downloaded = done);
    }

    // 3. Манифест в конце: модель готова.
    tokio::fs::write(dir.join("manifest.json"), &manifest).await.map_err(|e| e.to_string())?;
    // Прежняя модель (v1, до 1.1.2) больше не нужна: 800 МБ на диске.
    let _ = tokio::fs::remove_dir_all(paths::legacy_model_dir()).await;
    Ok(())
}

/// Докачка в файл `.part`: продолжает с текущего размера через заголовок Range.
async fn fetch_range(
    app: &AppHandle,
    client: &reqwest::Client,
    url: &str,
    part: &Path,
    before: u64,
    cancel: &AtomicBool,
) -> Result<(), String> {
    let mut offset = tokio::fs::metadata(part).await.map(|m| m.len()).unwrap_or(0);
    let mut req = client.get(url);
    if offset > 0 {
        req = req.header("Range", format!("bytes={offset}-"));
    }
    let resp = req.send().await.map_err(|e| e.to_string())?;
    let code = resp.status().as_u16();
    if code == 416 && offset > 0 {
        return Ok(()); // файл уже целиком, проверит sha256
    }
    if code != 200 && code != 206 {
        return Err(format!("HTTP {code}"));
    }
    let mut file = tokio::fs::OpenOptions::new().create(true).append(true).open(part).await.map_err(|e| e.to_string())?;
    if code == 200 && offset > 0 {
        // Сервер не поддержал Range: начинаем файл заново.
        file.set_len(0).await.map_err(|e| e.to_string())?;
        offset = 0;
    }
    let mut written = offset;
    let mut stream = resp.bytes_stream();
    let mut last = Instant::now();
    while let Some(chunk) = stream.next().await {
        if cancel.load(Ordering::SeqCst) {
            return Err("отменено".into());
        }
        let chunk = chunk.map_err(|e| e.to_string())?;
        file.write_all(&chunk).await.map_err(|e| e.to_string())?;
        written += chunk.len() as u64;
        if last.elapsed() > Duration::from_millis(200) {
            last = Instant::now();
            update(app, |s| s.downloaded = before + written);
        }
    }
    file.flush().await.map_err(|e| e.to_string())?;
    update(app, |s| s.downloaded = before + written);
    Ok(())
}

async fn sha256(path: &Path) -> Result<String, String> {
    let path = path.to_path_buf();
    tauri::async_runtime::spawn_blocking(move || -> Result<String, String> {
        use std::io::Read;
        let mut f = std::fs::File::open(&path).map_err(|e| e.to_string())?;
        let mut h = Sha256::new();
        let mut buf = vec![0u8; 4 << 20];
        loop {
            let n = f.read(&mut buf).map_err(|e| e.to_string())?;
            if n == 0 {
                break;
            }
            h.update(&buf[..n]);
        }
        Ok(h.finalize().iter().map(|b| format!("{b:02x}")).collect())
    })
    .await
    .map_err(|e| e.to_string())?
}
