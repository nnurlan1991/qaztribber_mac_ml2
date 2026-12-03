//! Запись с микрофона (cpal). Запись сохраняется в WAV 16 кГц моно и попадает в список,
//! как обычный файл (в Mac-версии так же, только m4a).

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use serde::Serialize;
use tauri::{AppHandle, Emitter, Manager};

use crate::paths;

struct Active {
    stop: Arc<AtomicBool>,
    thread: JoinHandle<Result<(Vec<f32>, u32), String>>,
}

#[derive(Default)]
pub struct Recorder {
    active: Mutex<Option<Active>>,
}

#[derive(Clone, Serialize)]
struct Level {
    seconds: f64,
    db: f32,
}

#[tauri::command]
pub fn record_start(app: AppHandle) -> Result<(), String> {
    let rec = app.state::<Recorder>();
    let mut active = rec.active.lock().unwrap();
    if active.is_some() {
        return Ok(());
    }
    let stop = Arc::new(AtomicBool::new(false));
    let (ready_tx, ready_rx) = std::sync::mpsc::channel::<Result<(), String>>();
    let stop2 = stop.clone();
    let app2 = app.clone();
    // Поток cpal живёт в своём потоке: Stream на Windows не Send.
    let thread = std::thread::spawn(move || -> Result<(Vec<f32>, u32), String> {
        let host = cpal::default_host();
        let fail = |m: String, tx: &std::sync::mpsc::Sender<Result<(), String>>| {
            let _ = tx.send(Err(m.clone()));
            Err(m)
        };
        let Some(device) = host.default_input_device() else {
            return fail("Микрофон не найден. Подключите микрофон и попробуйте снова.".into(), &ready_tx);
        };
        let config = match device.default_input_config() {
            Ok(c) => c,
            Err(e) => return fail(format!("Нет доступа к микрофону: {e}"), &ready_tx),
        };
        let rate = config.sample_rate().0;
        let channels = config.channels() as usize;
        let samples: Arc<Mutex<Vec<f32>>> = Arc::new(Mutex::new(Vec::new()));
        let peak = Arc::new(Mutex::new(0f32));
        let err_fn = |e| eprintln!("QaztribberLight: микрофон: {e}");
        let (s1, p1) = (samples.clone(), peak.clone());
        let push = move |mono: &mut dyn Iterator<Item = f32>| {
            let mut buf = s1.lock().unwrap();
            let mut pk = p1.lock().unwrap();
            for v in mono {
                *pk = pk.max(v.abs());
                buf.push(v);
            }
        };
        let stream = match config.sample_format() {
            cpal::SampleFormat::F32 => device.build_input_stream(
                &config.clone().into(),
                move |data: &[f32], _| {
                    push(&mut data.chunks(channels).map(|f| f.iter().sum::<f32>() / channels as f32))
                },
                err_fn,
                None,
            ),
            cpal::SampleFormat::I16 => device.build_input_stream(
                &config.clone().into(),
                move |data: &[i16], _| {
                    push(&mut data
                        .chunks(channels)
                        .map(|f| f.iter().map(|&x| x as f32 / 32768.0).sum::<f32>() / channels as f32))
                },
                err_fn,
                None,
            ),
            cpal::SampleFormat::U16 => device.build_input_stream(
                &config.clone().into(),
                move |data: &[u16], _| {
                    push(&mut data
                        .chunks(channels)
                        .map(|f| f.iter().map(|&x| (x as f32 - 32768.0) / 32768.0).sum::<f32>() / channels as f32))
                },
                err_fn,
                None,
            ),
            other => return fail(format!("Формат микрофона не поддерживается: {other:?}"), &ready_tx),
        };
        let stream = match stream {
            Ok(s) => s,
            Err(e) => return fail(format!("Нет доступа к микрофону: {e}"), &ready_tx),
        };
        if let Err(e) = stream.play() {
            return fail(format!("Не удалось начать запись: {e}"), &ready_tx);
        }
        let _ = ready_tx.send(Ok(()));
        let started = Instant::now();
        while !stop2.load(Ordering::SeqCst) {
            std::thread::sleep(Duration::from_millis(100));
            let pk = std::mem::take(&mut *peak.lock().unwrap());
            let db = if pk > 0.0 { 20.0 * pk.log10() } else { -80.0 };
            let _ = app2.emit("record-level", Level { seconds: started.elapsed().as_secs_f64(), db: db.max(-80.0) });
        }
        drop(stream);
        let data = std::mem::take(&mut *samples.lock().unwrap());
        Ok((data, rate))
    });
    match ready_rx.recv() {
        Ok(Ok(())) => {
            *active = Some(Active { stop, thread });
            Ok(())
        }
        Ok(Err(e)) => {
            let _ = thread.join();
            Err(e)
        }
        Err(_) => Err("Не удалось начать запись".into()),
    }
}

/// Останавливает запись и возвращает путь к WAV (или null, если записи не было).
#[tauri::command]
pub async fn record_stop(app: AppHandle) -> Result<Option<String>, String> {
    let Some(active) = app.state::<Recorder>().active.lock().unwrap().take() else { return Ok(None) };
    active.stop.store(true, Ordering::SeqCst);
    tauri::async_runtime::spawn_blocking(move || -> Result<Option<String>, String> {
        let (samples, rate) = active.thread.join().map_err(|_| "Сбой записи".to_string())??;
        if samples.is_empty() {
            return Ok(None);
        }
        let mono16 = giga_engine::audio::resample(&samples, rate, 16_000).map_err(|e| e.to_string())?;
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
