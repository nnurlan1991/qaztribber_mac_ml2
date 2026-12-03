//! VAD и сегментация длинных записей (порт `VAD.swift` / `gigaam.vad_utils`).

use std::path::Path;

use ort::session::Session;

use crate::manifest;
use crate::mel::MelExtractor;
use crate::onnx::{f32_input, i64_input, out_f32, session};
use crate::Error;

pub struct Vad {
    pub config: manifest::Vad,
    session: Session,
    mel: MelExtractor,
    batch_size: usize,
}

impl Vad {
    pub fn new(config: &manifest::Vad, dir: &Path) -> Result<Vad, Error> {
        Ok(Vad {
            config: config.clone(),
            session: session(&dir.join(&config.file), 2)?,
            mel: MelExtractor::new(&config.features),
            batch_size: 32,
        })
    }

    /// Вероятности речи с шагом `step_sec` (порт `speech_probabilities`), независимыми окнами по 10 с.
    pub fn speech_probabilities(&mut self, audio: &[f32], cancelled: &dyn Fn() -> bool) -> Result<Vec<f32>, Error> {
        let p = self.config.features.clone();
        let min_samples = if p.center { p.n_fft / 2 + 1 } else { p.n_fft };
        if audio.len() < min_samples {
            return Ok(Vec::new());
        }
        let frames = self.mel.frame_count(audio.len());
        let hop = p.hop_length;
        let factor = self.config.subsampling_factor;
        let step_samples = factor * hop;
        let window_steps = round_half_even(self.config.window_sec * p.sample_rate as f64 / step_samples as f64) as usize;
        let window = window_steps * factor;
        let complete = frames / window;
        let tail = frames % window;
        let n_mels = p.n_mels;

        let feature_frames = |mel: &MelExtractor, start: usize, count: usize| -> Vec<f32> {
            let s = start * hop;
            let n = (count - 1) * hop + p.n_fft;
            let e = audio.len().min(s + n);
            mel.compute(&audio[s..e]).0
        };

        let mut probs = Vec::with_capacity(frames / factor + 1);
        let mut begin = 0;
        while begin < complete {
            if cancelled() {
                return Err(Error::Cancelled);
            }
            let batch = self.batch_size.min(complete - begin);
            let count = batch * window;
            let features = feature_frames(&self.mel, begin * window, count); // [n_mels][count]
            let mut input = vec![0f32; batch * n_mels * window];
            for b in 0..batch {
                for m in 0..n_mels {
                    let src = m * count + b * window;
                    let dst = (b * n_mels + m) * window;
                    input[dst..dst + window].copy_from_slice(&features[src..src + window]);
                }
            }
            let out = self
                .session
                .run(vec![
                    ("features", f32_input(&[batch, n_mels, window], input)?),
                    ("lengths", i64_input(&[batch], vec![window as i64; batch])?),
                ])
                .map_err(crate::onnx::ort_err)?;
            probs.extend(out_f32(&out, "logits")?.1.into_iter().map(sigmoid));
            begin += batch;
        }
        if tail > 0 {
            let features = feature_frames(&self.mel, complete * window, tail);
            let out = self
                .session
                .run(vec![
                    ("features", f32_input(&[1, n_mels, tail], features)?),
                    ("lengths", i64_input(&[1], vec![tail as i64])?),
                ])
                .map_err(crate::onnx::ort_err)?;
            probs.extend(out_f32(&out, "logits")?.1.into_iter().map(sigmoid));
        }
        Ok(probs)
    }
}

fn sigmoid(x: f32) -> f32 {
    1.0 / (1.0 + (-x).exp())
}

pub fn round_half_even(x: f64) -> f64 {
    let r = x.round();
    if (x - x.trunc()).abs() == 0.5 {
        2.0 * (x / 2.0).round()
    } else {
        r
    }
}

/// Python `math.ceil(x - 1e-9)` в стиле эталона.
fn ceil_eps(x: f64) -> i64 {
    (x - 1e-9).ceil() as i64
}

/// Параметры сегментации, значения по умолчанию как в `transcribe_longform`.
#[derive(Clone, Debug)]
pub struct SegmentationOptions {
    pub merge_gap: f64,
    pub pad: f64,
    pub strict_limit_duration: f64,
    pub threshold: f32,
    pub neg_threshold: f32,
    pub min_speech_duration: f64,
    pub min_silence_duration: f64,
}

impl Default for SegmentationOptions {
    fn default() -> Self {
        SegmentationOptions {
            merge_gap: 0.7,
            pad: 0.2,
            strict_limit_duration: 30.0,
            threshold: 0.5,
            neg_threshold: 0.35,
            min_speech_duration: 0.1,
            min_silence_duration: 0.1,
        }
    }
}

/// Порт `speech_timestamps`.
pub fn speech_timestamps(probs: &[f32], step_sec: f64, duration: f64, o: &SegmentationOptions) -> Vec<(f64, f64)> {
    let min_silence_steps = ceil_eps(o.min_silence_duration / step_sec);
    let steps_per_sec = 1.0 / step_sec;
    let mut speeches = Vec::new();
    let mut triggered = false;
    let mut start = 0usize;
    let mut temp_end: Option<usize> = None;
    for (step, &prob) in probs.iter().enumerate() {
        if prob >= o.threshold {
            temp_end = None;
            if !triggered {
                triggered = true;
                start = step;
            }
            continue;
        }
        if prob < o.neg_threshold && triggered {
            if temp_end.is_none() {
                temp_end = Some(step);
            }
            let te = temp_end.unwrap();
            if ((step - te + 1) as i64) < min_silence_steps {
                continue;
            }
            if (te - start) as f64 * step_sec > o.min_speech_duration {
                speeches.push((start as f64 / steps_per_sec, te as f64 / steps_per_sec));
            }
            temp_end = None;
            triggered = false;
        }
    }
    if triggered && duration - start as f64 / steps_per_sec > o.min_speech_duration {
        speeches.push((start as f64 / steps_per_sec, duration));
    }
    speeches
}

/// Порт `_min_prob_cuts`.
fn min_prob_cuts(start: f64, end: f64, probs: &[f32], steps_per_sec: f64, limit: f64, margin: f64) -> Vec<f64> {
    if end - start <= limit {
        return Vec::new();
    }
    let parts = ((end - start) / limit).ceil() as i64;
    let lo = ceil_eps((start + margin) * steps_per_sec);
    let hi = ceil_eps((end - margin) * steps_per_sec);
    let mut steps = Vec::new();
    let mut k = lo;
    while k < hi {
        let t = k as f64 / steps_per_sec;
        if ((t - start) / limit).ceil() as i64 + ((end - t) / limit).ceil() as i64 == parts {
            steps.push(k);
        }
        k += 1;
    }
    if steps.is_empty() {
        return (1..parts).map(|i| start + (end - start) * i as f64 / parts as f64).collect();
    }
    // min по вероятности, при равенстве первый (как Python min).
    let prob = |k: i64| probs.get(k.max(0) as usize).copied();
    let mut best = steps[0];
    for &k in &steps {
        if let (Some(a), Some(b)) = (prob(k), prob(best)) {
            if a < b {
                best = k;
            }
        }
    }
    let cut = best as f64 / steps_per_sec;
    let mut out = min_prob_cuts(start, cut, probs, steps_per_sec, limit, margin);
    out.push(cut);
    out.extend(min_prob_cuts(cut, end, probs, steps_per_sec, limit, margin));
    out
}

/// Порт `segment_audio_file`: границы сегментов в секундах.
pub fn boundaries(probs: &[f32], step_sec: f64, total: f64, o: &SegmentationOptions) -> Vec<(f64, f64)> {
    let speech = speech_timestamps(probs, step_sec, total, o);
    let inner = o.strict_limit_duration - (2.0 * o.pad).max(o.merge_gap) - 1e-3;
    let margin = 0.1 * o.strict_limit_duration;
    let mut segs: Vec<(f64, f64)> = Vec::new();
    for (start, end) in speech {
        let cuts = min_prob_cuts(start, end, probs, 1.0 / step_sec, inner, margin);
        let mut edges = vec![start];
        edges.extend(cuts);
        edges.push(end);
        for i in 0..edges.len() - 1 {
            segs.push((edges[i], edges[i + 1]));
        }
    }
    let mut groups: Vec<(usize, usize)> = Vec::new();
    for q in 0..segs.len() {
        if !groups.is_empty() && segs[q].0 - segs[q - 1].1 <= o.merge_gap + 1e-9 {
            groups.last_mut().unwrap().1 = q;
        } else {
            groups.push((q, q));
        }
    }
    let mut result = Vec::new();
    for (i, j) in groups {
        let mut start = (segs[i].0 - o.pad).max(0.0);
        let end = (segs[j].1 + o.pad).min(total);
        let mut k = i;
        while end - start > o.strict_limit_duration + 1e-9 {
            let mut best: Option<(f64, f64, usize)> = None;
            for m in k..j {
                let mid = (segs[m].1 + segs[m + 1].0) / 2.0;
                if mid - start > o.strict_limit_duration + 1e-9 {
                    break;
                }
                let cand = (segs[m + 1].0 - segs[m].1, mid, m);
                // max по (зазор, середина, индекс), как Python max по кортежу.
                best = match best {
                    None => Some(cand),
                    Some(b) => {
                        let greater = cand.0 > b.0 || (cand.0 == b.0 && (cand.1 > b.1 || (cand.1 == b.1 && cand.2 > b.2)));
                        Some(if greater { cand } else { b })
                    }
                };
            }
            let Some(b) = best else { break };
            result.push((start, b.1));
            start = b.1;
            k = b.2 + 1;
        }
        result.push((start, end));
    }
    result
}
