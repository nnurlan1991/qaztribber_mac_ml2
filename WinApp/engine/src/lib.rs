//! Движок распознавания QaztribberLight: порт GigaKit (Mac-версия) на Rust и ONNX Runtime (`ort`).
//! Модель GigaAM multilingual_v2_rnnt в ONNX, те же файлы и manifest.json, что у Qaztribber Native.

pub mod audio;
pub mod manifest;
pub mod mel;
pub mod model;
pub mod onnx;
pub mod text;
pub mod vad;

use std::collections::HashMap;

use serde::Serialize;

pub use model::Model;
pub use vad::SegmentationOptions;

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("{0}")]
    Model(String),
    #[error("ONNX Runtime: {0}")]
    Onnx(String),
    #[error("Не удалось прочитать аудио: {0}")]
    Audio(String),
    #[error("Отменено")]
    Cancelled,
    #[error("{0}")]
    Io(#[from] std::io::Error),
}

#[derive(Debug, Clone, Serialize)]
pub struct Segment {
    pub start: f64,
    pub end: f64,
    pub text: String,
}

/// Результат распознавания: сегменты по головам (`e2e` с пунктуацией, `raw` без неё).
#[derive(Debug, Clone, Serialize)]
pub struct Transcript {
    pub heads: HashMap<String, Vec<Segment>>,
    pub language: String,
    pub duration: f64,
}

impl Transcript {
    pub fn text(&self, head: &str) -> String {
        self.heads
            .get(head)
            .map(|s| s.iter().map(|x| x.text.as_str()).filter(|t| !t.is_empty()).collect::<Vec<_>>().join(" "))
            .unwrap_or_default()
    }
}

/// Этапы для строки состояния (как `TranscribeStage` в GigaKit).
#[derive(Debug, Clone)]
pub enum Stage {
    DetectingSpeech { total_sec: f64 },
    Segmented { count: usize, total_sec: f64 },
    Segment { index: usize, count: usize, start: f64, end: f64 },
}

pub const SAMPLE_RATE: usize = 16_000;
pub const LONGFORM_THRESHOLD_SEC: f64 = 30.0;

/// Порт `LongformTranscriber.transcribe`: до 30 с целиком, длиннее через VAD-сегментацию,
/// каждый сегмент распознаётся с полным контекстом.
pub fn transcribe(
    model: &mut Model,
    samples: &[f32],
    language: &str,
    cancelled: &dyn Fn() -> bool,
    on_stage: &mut dyn FnMut(Stage),
    on_progress: &mut dyn FnMut(f64),
) -> Result<Transcript, Error> {
    let sr = SAMPLE_RATE as f64;
    let total = samples.len() as f64 / sr;
    let mut heads: HashMap<String, Vec<Segment>> = model.head_names().into_iter().map(|n| (n, Vec::new())).collect();
    let bounds: Vec<(f64, f64)> = if total <= LONGFORM_THRESHOLD_SEC {
        if samples.is_empty() { vec![] } else { vec![(0.0, total)] }
    } else {
        if cancelled() {
            return Err(Error::Cancelled);
        }
        on_stage(Stage::DetectingSpeech { total_sec: total });
        let vad = model.vad()?;
        let probs = vad.speech_probabilities(samples, cancelled)?;
        let step = vad.config.step_sec();
        vad::boundaries(&probs, step, total, &SegmentationOptions::default())
    };
    on_stage(Stage::Segmented { count: bounds.len(), total_sec: total });
    on_progress(0.0);
    for (i, &(start, end)) in bounds.iter().enumerate() {
        if cancelled() {
            return Err(Error::Cancelled);
        }
        on_stage(Stage::Segment { index: i + 1, count: bounds.len(), start, end });
        let lo = vad::round_half_even(start * sr) as usize;
        let hi = samples.len().min(vad::round_half_even(end * sr) as usize);
        if hi <= lo {
            continue;
        }
        let texts = model.recognize(&samples[lo..hi], language)?;
        for (name, text) in texts {
            heads.entry(name).or_default().push(Segment { start, end, text });
        }
        if total > 0.0 {
            on_progress((end / total).min(1.0));
        }
    }
    on_progress(1.0);
    Ok(Transcript { heads, language: language.to_string(), duration: total })
}
