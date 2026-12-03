//! Распознавание в отдельном потоке: файлы строго по одному, модель загружается при первом
//! файле и выгружается после 120 с простоя (как в Mac-версии).

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use giga_engine::{Model, Stage, Transcript};
use serde::Serialize;
use tauri::{AppHandle, Emitter, Manager};
use tokio::sync::oneshot;

use crate::paths;

const IDLE_UNLOAD: Duration = Duration::from_secs(120);

struct Job {
    id: String,
    path: PathBuf,
    language: String,
    cancel: Arc<AtomicBool>,
    reply: oneshot::Sender<Result<Transcript, String>>,
}

pub struct Engine {
    tx: Mutex<mpsc::Sender<Job>>,
    current: Mutex<Option<(String, Arc<AtomicBool>)>>,
}

#[derive(Clone, Serialize)]
struct StageEvent {
    id: String,
    text: String,
}

#[derive(Clone, Serialize)]
struct ProgressEvent {
    id: String,
    value: f64,
}

pub fn format_duration(seconds: f64) -> String {
    let s = seconds.round().max(0.0) as u64;
    if s >= 3600 {
        format!("{}:{:02}:{:02}", s / 3600, s / 60 % 60, s % 60)
    } else {
        format!("{}:{:02}", s / 60, s % 60)
    }
}

/// Склонение: 1 фрагмент, 2 фрагмента, 5 фрагментов.
fn plural<'a>(n: usize, one: &'a str, few: &'a str, many: &'a str) -> &'a str {
    let (n10, n100) = (n % 10, n % 100);
    if n10 == 1 && n100 != 11 {
        one
    } else if (2..=4).contains(&n10) && !(12..=14).contains(&n100) {
        few
    } else {
        many
    }
}

fn describe(stage: &Stage) -> String {
    match *stage {
        Stage::DetectingSpeech { total_sec } => format!("Поиск речи (VAD) в записи {}…", format_duration(total_sec)),
        Stage::Segmented { count, total_sec } => {
            if count == 1 {
                format!("Короткая запись {}: распознаётся целиком", format_duration(total_sec))
            } else {
                format!("Разбито по паузам на {count} {}", plural(count, "фрагмент", "фрагмента", "фрагментов"))
            }
        }
        Stage::Segment { index, count, start, end } => {
            if count == 1 {
                "Распознавание…".into()
            } else {
                format!(
                    "Распознавание фрагмента {index} из {count} ({}–{})",
                    format_duration(start),
                    format_duration(end)
                )
            }
        }
    }
}

impl Engine {
    pub fn start(app: AppHandle) -> Engine {
        let (tx, rx) = mpsc::channel::<Job>();
        std::thread::Builder::new()
            .name("engine".into())
            .spawn(move || worker(app, rx))
            .expect("поток распознавания");
        Engine { tx: Mutex::new(tx), current: Mutex::new(None) }
    }
}

fn worker(app: AppHandle, rx: mpsc::Receiver<Job>) {
    let mut model: Option<Model> = None;
    loop {
        let job = match rx.recv_timeout(IDLE_UNLOAD) {
            Ok(job) => job,
            Err(RecvTimeoutError::Timeout) => {
                if model.take().is_some() {
                    eprintln!("QaztribberLight: модель выгружена после простоя");
                }
                continue;
            }
            Err(RecvTimeoutError::Disconnected) => return,
        };
        let id = job.id.clone();
        let stage = |text: String| {
            let _ = app.emit("stage", StageEvent { id: id.clone(), text });
        };
        let cancel = job.cancel.clone();
        let cancelled = move || cancel.load(Ordering::SeqCst);
        let result = (|| -> Result<Transcript, giga_engine::Error> {
            stage("Чтение и декодирование аудио в 16 кГц…".into());
            let samples = giga_engine::audio::decode_file(&job.path, &cancelled)?;
            stage(format!("Аудио прочитано: {}", format_duration(samples.len() as f64 / 16_000.0)));
            if cancelled() {
                return Err(giga_engine::Error::Cancelled);
            }
            if model.is_none() {
                stage("Загрузка модели в память…".into());
                let t = Instant::now();
                model = Some(Model::load(&paths::model_dir())?);
                stage(format!("Модель загружена за {:.1} с", t.elapsed().as_secs_f64()));
            } else {
                stage("Модель уже в памяти".into());
            }
            let m = model.as_mut().unwrap();
            giga_engine::transcribe(
                m,
                &samples,
                &job.language,
                &cancelled,
                &mut |s| stage(describe(&s)),
                &mut |p| {
                    let _ = app.emit("progress", ProgressEvent { id: id.clone(), value: p });
                },
            )
        })();
        let _ = job.reply.send(result.map_err(|e| e.to_string()));
    }
}

#[derive(Serialize)]
pub struct Language {
    code: String,
    name: String,
}

/// Языки из manifest.json: казахский, русский, английский первыми, остальные по алфавиту.
#[tauri::command]
pub fn model_languages() -> Vec<Language> {
    let Ok(m) = giga_engine::manifest::Manifest::load(&paths::model_dir()) else { return vec![] };
    let rank = |c: &str| match c {
        "kk" => 0,
        "ru" => 1,
        "en" => 2,
        _ => 3,
    };
    let mut langs: Vec<Language> = m
        .languages
        .iter()
        .map(|c| Language { code: c.clone(), name: m.language_names_ru.get(c).cloned().unwrap_or(c.clone()) })
        .collect();
    langs.sort_by(|a, b| rank(&a.code).cmp(&rank(&b.code)).then(a.name.cmp(&b.name)));
    langs
}

/// Распознаёт файл. Возвращает результат, когда поток распознавания дойдёт до него и закончит.
#[tauri::command]
pub async fn transcribe(app: AppHandle, id: String, path: String, language: String) -> Result<Transcript, String> {
    let engine = app.state::<Engine>();
    let cancel = Arc::new(AtomicBool::new(false));
    let (reply, rx) = oneshot::channel();
    *engine.current.lock().unwrap() = Some((id.clone(), cancel.clone()));
    engine
        .tx
        .lock()
        .unwrap()
        .send(Job { id, path: PathBuf::from(path), language, cancel, reply })
        .map_err(|_| "Поток распознавания остановлен".to_string())?;
    rx.await.map_err(|_| "Поток распознавания остановлен".to_string())?
}

#[tauri::command]
pub fn cancel_transcription(app: AppHandle, id: String) {
    if let Some((cur, flag)) = app.state::<Engine>().current.lock().unwrap().as_ref() {
        if *cur == id {
            flag.store(true, Ordering::SeqCst);
        }
    }
}
