//! Запись с микрофона, системного звука (WASAPI loopback: всё, что играет на компьютере)
//! или обоих сразу (cpal). Запись сохраняется в WAV 16 кГц моно и попадает в список,
//! как обычный файл (в Mac-версии так же, только m4a).

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use serde::Serialize;
use tauri::{AppHandle, Emitter, Manager};

use crate::paths;

/// Одна дорожка: моно с частотой устройства.
struct Track {
    samples: Mutex<Vec<f32>>,
    peak: Mutex<f32>,
    rate: u32,
    started: Instant,
}

impl Track {
    fn push(&self, mono: &mut dyn Iterator<Item = f32>) {
        let mut buf = self.samples.lock().unwrap();
        let mut pk = self.peak.lock().unwrap();
        let before = buf.len();
        for v in mono {
            *pk = pk.max(v.abs());
            buf.push(v);
        }
        // WASAPI loopback не присылает данных, пока ничего не играет. Пропуск заполняется тишиной
        // по часам, иначе системный звук «съезжается» и расходится с микрофоном.
        let chunk = buf.len() - before;
        let expected = (self.started.elapsed().as_secs_f64() * self.rate as f64) as usize;
        let slack = self.rate as usize / 5;
        if expected > before + chunk + slack {
            let gap = expected - before - chunk;
            buf.splice(before..before, std::iter::repeat(0.0).take(gap));
        }
    }
}

struct Active {
    stop: Arc<AtomicBool>,
    thread: JoinHandle<Result<Vec<(Vec<f32>, u32)>, String>>,
    started: Instant,
    source: String,
}

#[derive(Default)]
pub struct Recorder {
    active: Mutex<Option<Active>>,
}

#[derive(Clone, Serialize)]
struct Level {
    seconds: f64,
    db: f32,
    source: String,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RecordStatus {
    recording: bool,
    seconds: f64,
    source: String,
}

fn to_mono<'a, T: Copy + 'a>(data: &'a [T], channels: usize, conv: impl Fn(T) -> f32 + 'a) -> impl Iterator<Item = f32> + 'a {
    data.chunks(channels).map(move |f| f.iter().map(|&x| conv(x)).sum::<f32>() / channels as f32)
}

/// Поток захвата с устройства. Для устройства вывода cpal на WASAPI включает loopback.
fn open(device: &cpal::Device, loopback: bool, what: &str) -> Result<(cpal::Stream, Arc<Track>), String> {
    let config = if loopback { device.default_output_config() } else { device.default_input_config() }
        .map_err(|e| format!("Нет доступа: {what}: {e}"))?;
    let channels = config.channels() as usize;
    let track = Arc::new(Track {
        samples: Mutex::new(Vec::new()),
        peak: Mutex::new(0.0),
        rate: config.sample_rate().0,
        started: Instant::now(),
    });
    let what_owned = what.to_string();
    let err_fn = move |e| eprintln!("QaztribberLight: {what_owned}: {e}");
    let t = track.clone();
    let stream = match config.sample_format() {
        cpal::SampleFormat::F32 => device.build_input_stream(
            &config.clone().into(),
            move |data: &[f32], _| t.push(&mut to_mono(data, channels, |x| x)),
            err_fn,
            None,
        ),
        cpal::SampleFormat::I16 => device.build_input_stream(
            &config.clone().into(),
            move |data: &[i16], _| t.push(&mut to_mono(data, channels, |x| x as f32 / 32768.0)),
            err_fn,
            None,
        ),
        cpal::SampleFormat::I32 => device.build_input_stream(
            &config.clone().into(),
            move |data: &[i32], _| t.push(&mut to_mono(data, channels, |x| x as f32 / 2147483648.0)),
            err_fn,
            None,
        ),
        cpal::SampleFormat::U16 => device.build_input_stream(
            &config.clone().into(),
            move |data: &[u16], _| t.push(&mut to_mono(data, channels, |x| (x as f32 - 32768.0) / 32768.0)),
            err_fn,
            None,
        ),
        other => return Err(format!("Формат не поддерживается: {what}: {other:?}")),
    }
    .map_err(|e| format!("Нет доступа: {what}: {e}"))?;
    stream.play().map_err(|e| format!("Не удалось начать запись: {what}: {e}"))?;
    Ok((stream, track))
}

/// `source`: "mic" — микрофон, "system" — системный звук, "both" — оба, сведённые в одну дорожку.
#[tauri::command]
pub fn record_start(app: AppHandle, source: Option<String>) -> Result<RecordStatus, String> {
    let rec = app.state::<Recorder>();
    let mut active = rec.active.lock().unwrap();
    if let Some(a) = active.as_ref() {
        return Ok(RecordStatus {
            recording: true,
            seconds: a.started.elapsed().as_secs_f64(),
            source: a.source.clone(),
        });
    }
    let source = source.unwrap_or_else(|| "mic".into());
    let want_system = source == "system" || source == "both";
    let want_mic = source != "system";
    let stop = Arc::new(AtomicBool::new(false));
    let (ready_tx, ready_rx) = std::sync::mpsc::channel::<Result<Instant, String>>();
    let stop2 = stop.clone();
    let app2 = app.clone();
    let thread_source = source.clone();
    // Потоки cpal живут в своём потоке: Stream на Windows не Send.
    let thread = std::thread::spawn(move || -> Result<Vec<(Vec<f32>, u32)>, String> {
        let host = cpal::default_host();
        let mut streams = Vec::new();
        let opened = (|| -> Result<(), String> {
            if want_system {
                let device = host
                    .default_output_device()
                    .ok_or("Не найдено устройство вывода звука (колонки или наушники).")?;
                streams.push(open(&device, true, "системный звук")?);
            }
            if want_mic {
                let device = host
                    .default_input_device()
                    .ok_or("Микрофон не найден. Подключите микрофон и попробуйте снова.")?;
                streams.push(open(&device, false, "микрофон")?);
            }
            Ok(())
        })();
        if let Err(e) = opened {
            let _ = ready_tx.send(Err(e.clone()));
            return Err(e);
        }
        let started = Instant::now();
        let _ = ready_tx.send(Ok(started));
        #[cfg(windows)]
        unsafe {
            use windows_sys::Win32::System::Power::{SetThreadExecutionState, ES_CONTINUOUS, ES_SYSTEM_REQUIRED};
            SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED);
        }
        while !stop2.load(Ordering::SeqCst) {
            std::thread::sleep(Duration::from_millis(100));
            let pk = streams.iter().map(|(_, t)| std::mem::take(&mut *t.peak.lock().unwrap())).fold(0f32, f32::max);
            let db = if pk > 0.0 { 20.0 * pk.log10() } else { -80.0 };
            let _ = app2.emit("record-level", Level {
                seconds: started.elapsed().as_secs_f64(),
                db: db.max(-80.0),
                source: thread_source.clone(),
            });
        }
        #[cfg(windows)]
        unsafe {
            use windows_sys::Win32::System::Power::{SetThreadExecutionState, ES_CONTINUOUS};
            SetThreadExecutionState(ES_CONTINUOUS);
        }
        Ok(streams
            .into_iter()
            .map(|(stream, track)| {
                drop(stream);
                (std::mem::take(&mut *track.samples.lock().unwrap()), track.rate)
            })
            .collect())
    });
    match ready_rx.recv() {
        Ok(Ok(started)) => {
            let status = RecordStatus {
                recording: true,
                seconds: started.elapsed().as_secs_f64(),
                source: source.clone(),
            };
            *active = Some(Active { stop, thread, started, source });
            Ok(status)
        }
        Ok(Err(e)) => {
            let _ = thread.join();
            Err(e)
        }
        Err(_) => Err("Не удалось начать запись".into()),
    }
}

/// Сведение дорожек 16 кГц: сумма с мягким ограничением, чтобы громкие места не хрипели.
fn mix(tracks: Vec<Vec<f32>>) -> Vec<f32> {
    let n = tracks.iter().map(|t| t.len()).max().unwrap_or(0);
    (0..n)
        .map(|i| {
            let s: f32 = tracks.iter().map(|t| t.get(i).copied().unwrap_or(0.0)).sum();
            if s.abs() <= 0.9 { s } else { s.signum() * (0.9 + 0.1 * ((s.abs() - 0.9) / 0.1).tanh()) }
        })
        .collect()
}

/// Текущее состояние для интерфейса после сворачивания или возвращения окна.
#[tauri::command]
pub fn record_status(app: AppHandle) -> RecordStatus {
    let recorder = app.state::<Recorder>();
    let active = recorder.active.lock().unwrap();
    match active.as_ref() {
        Some(a) => RecordStatus {
            recording: true,
            seconds: a.started.elapsed().as_secs_f64(),
            source: a.source.clone(),
        },
        None => RecordStatus { recording: false, seconds: 0.0, source: "mic".into() },
    }
}

/// Останавливает запись и возвращает путь к WAV (или null, если записи не было).
#[tauri::command]
pub async fn record_stop(app: AppHandle) -> Result<Option<String>, String> {
    let Some(active) = app.state::<Recorder>().active.lock().unwrap().take() else { return Ok(None) };
    active.stop.store(true, Ordering::SeqCst);
    tauri::async_runtime::spawn_blocking(move || -> Result<Option<String>, String> {
        let tracks = active.thread.join().map_err(|_| "Сбой записи".to_string())??;
        let mut resampled = Vec::new();
        for (samples, rate) in tracks {
            if !samples.is_empty() {
                resampled.push(giga_engine::audio::resample(&samples, rate, 16_000).map_err(|e| e.to_string())?);
            }
        }
        let mono16 = mix(resampled);
        if mono16.is_empty() {
            return Ok(None);
        }
        let dir = paths::recordings_dir();
        std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
        let name = format!("Запись {}.wav", chrono::Local::now().format("%Y-%m-%d %H.%M.%S"));
        let path = dir.join(name);
        giga_engine::audio::write_wav(&path, &mono16, 16_000).map_err(|e| e.to_string())?;
        Ok(Some(path.to_string_lossy().into_owned()))
    })
    .await
    .map_err(|e| e.to_string())?
}
