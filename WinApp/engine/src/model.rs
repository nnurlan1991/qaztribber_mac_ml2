//! Загруженная модель: фронтенд, энкодер, головы RNN-T и VAD (порт `GigaModel.swift`,
//! `RNNTDecoder.swift`). Для файлов нужен только режим полного контекста: весь фрагмент
//! прогоняется через фронтенд и энкодер за один вызов, потоковое состояние не нужно.

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use ort::session::Session;

use crate::manifest::{Head, Manifest, ShapeDim};
use crate::mel::MelExtractor;
use crate::onnx::{f32_input, i64_input, out_f32, out_i64, session};
use crate::text::{language_vector, Tokenizer};
use crate::vad::Vad;
use crate::Error;

pub struct HeadDecoder {
    pub name: String,
    pub tokenizer: Tokenizer,
    head: Head,
    decoder: Session,
    joint: Session,
    window: usize,
}

impl HeadDecoder {
    fn new(name: &str, head: &Head, dir: &Path) -> Result<HeadDecoder, Error> {
        // Окно в 8 кадров для joint работает, только если ось кадров у входа `enc` динамическая.
        let dynamic = head
            .joint
            .inputs
            .iter()
            .find(|i| i.name == "enc")
            .and_then(|i| i.shape.get(2))
            .map(|d| matches!(d, ShapeDim::Dynamic(_)) || matches!(d, ShapeDim::Fixed(v) if *v < 0))
            .unwrap_or(false);
        Ok(HeadDecoder {
            name: name.to_string(),
            tokenizer: Tokenizer { vocab: head.vocab.clone(), sentencepiece: head.sentencepiece },
            head: head.clone(),
            decoder: session(&dir.join(&head.decoder.file), 1)?,
            joint: session(&dir.join(&head.joint.file), 1)?,
            window: if dynamic { 8 } else { 1 },
        })
    }

    fn predict(&mut self, label: Option<usize>, state: Option<&(Vec<f32>, Vec<f32>)>) -> Result<(Vec<f32>, (Vec<f32>, Vec<f32>)), Error> {
        let (layers, hidden) = (self.head.pred_rnn_layers, self.head.pred_hidden);
        let zeros = vec![0f32; layers * hidden];
        let (h, c) = match state {
            Some((h, c)) => (h.clone(), c.clone()),
            None => (zeros.clone(), zeros),
        };
        let out = self.decoder.run(vec![
            ("x", i64_input(&[1, 1], vec![label.unwrap_or(self.head.blank_id) as i64])?),
            ("hi", f32_input(&[layers, 1, hidden], h)?),
            ("ci", f32_input(&[layers, 1, hidden], c)?),
        ]).map_err(crate::onnx::ort_err)?;
        let dec = out_f32(&out, "dec")?.1;
        let ho = out_f32(&out, "ho")?.1;
        let co = out_f32(&out, "co")?.1;
        Ok((dec, (ho, co)))
    }

    /// Жадный поиск RNN-T (порт `RNNTGreedyDecoding.decode` для batch = 1) по кадрам `encoded` [dim][T].
    pub fn decode(&mut self, encoded: &[f32], dim: usize, t_frames: usize) -> Result<Vec<usize>, Error> {
        let mut tokens = Vec::new();
        if t_frames == 0 {
            return Ok(tokens);
        }
        let blank = self.head.blank_id;
        let vocab = blank + 1;
        let window = self.window;
        let mut previous: Option<usize> = None;
        let mut hidden: Option<(Vec<f32>, Vec<f32>)> = None;
        let mut prediction: Option<(Vec<f32>, (Vec<f32>, Vec<f32>))> = None;
        let mut position = 0usize;
        let mut repeats = 0usize;
        let mut enc = vec![0f32; dim * window];
        while position < t_frames && self.head.max_symbols > 0 {
            if prediction.is_none() {
                let state = if previous.is_none() { None } else { hidden.as_ref() };
                prediction = Some(self.predict(previous, state)?);
            }
            for w in 0..window {
                let t = (position + w).min(t_frames - 1);
                for d in 0..dim {
                    enc[d * window + w] = encoded[d * t_frames + t];
                }
            }
            let g = prediction.as_ref().unwrap().0.clone();
            let out = self.joint.run(vec![
                ("enc", f32_input(&[1, dim, window], enc.clone())?),
                ("dec", f32_input(&[1, self.head.pred_hidden, 1], g)?),
            ]).map_err(crate::onnx::ort_err)?;
            let logits = out_f32(&out, "joint")?.1; // [1, window, 1, V]
            let count = window.min(t_frames - position);
            let mut emitted: Option<(usize, usize)> = None;
            for delta in 0..count {
                let base = delta * vocab;
                let mut best = 0;
                let mut best_value = logits[base];
                for v in 1..vocab {
                    if logits[base + v] > best_value {
                        best_value = logits[base + v];
                        best = v;
                    }
                }
                if best != blank {
                    emitted = Some((delta, best));
                    break;
                }
            }
            let Some((delta, token)) = emitted else {
                position += count;
                repeats = 0;
                continue;
            };
            position += delta;
            repeats = if delta > 0 { 1 } else { repeats + 1 };
            tokens.push(token);
            previous = Some(token);
            hidden = prediction.take().map(|p| p.1);
            if repeats >= self.head.max_symbols {
                position += 1;
                repeats = 0;
            }
        }
        Ok(tokens)
    }
}

pub struct Model {
    pub dir: PathBuf,
    pub manifest: Manifest,
    pub precision: String,
    frontend: Session,
    encoder: Session,
    pub heads: Vec<HeadDecoder>,
    mel: MelExtractor,
    vad: Option<Vad>,
}

impl Model {
    /// Загружает модель из папки с `manifest.json`. Точность энкодера выбирается автоматически (int8, если есть).
    pub fn load(dir: &Path) -> Result<Model, Error> {
        let manifest = Manifest::load(dir)?;
        let precision = manifest
            .precision_variants()
            .into_iter()
            .next()
            .ok_or_else(|| Error::Model("в manifest.json нет энкодера".into()))?;
        let frontend = session(&dir.join(&manifest.frontend.file), 2)?;
        let encoder = session(&dir.join(&manifest.encoder.variants[&precision].file), 0)?;
        let mut names: Vec<String> = manifest.heads.keys().cloned().collect();
        names.sort_by_key(|n| match n.as_str() {
            "e2e" => (0, String::new()),
            "raw" => (1, String::new()),
            other => (2, other.to_string()),
        });
        let mut heads = Vec::new();
        for name in names {
            heads.push(HeadDecoder::new(&name, &manifest.heads[&name], dir)?);
        }
        let mel = MelExtractor::new(&manifest.features);
        Ok(Model { dir: dir.to_path_buf(), manifest, precision, frontend, encoder, heads, mel, vad: None })
    }

    pub fn head_names(&self) -> Vec<String> {
        self.heads.iter().map(|h| h.name.clone()).collect()
    }

    pub fn vad(&mut self) -> Result<&mut Vad, Error> {
        if self.vad.is_none() {
            self.vad = Some(Vad::new(&self.manifest.vad, &self.dir)?);
        }
        Ok(self.vad.as_mut().unwrap())
    }

    /// Распознаёт фрагмент целиком с полным контекстом. Возвращает текст по головам.
    pub fn recognize(&mut self, samples: &[f32], language: &str) -> Result<HashMap<String, String>, Error> {
        let lang = language_vector(&self.manifest.languages, self.manifest.language_slots, language)?;
        let (encoded, dim, frames) = self.encode(samples, lang)?;
        let mut result = HashMap::new();
        for head in self.heads.iter_mut() {
            let tokens = head.decode(&encoded, dim, frames)?;
            result.insert(head.name.clone(), head.tokenizer.decode(&tokens));
        }
        Ok(result)
    }

    /// Фронтенд и энкодер за один проход (порт `GigaModel.encode` с final = true, chunk = nil).
    /// Возвращает выход `[dim][frames]`, dim и число кадров.
    fn encode(&mut self, samples: &[f32], language: Vec<f32>) -> Result<(Vec<f32>, usize, usize), Error> {
        let (features, count) = self.mel.compute(samples);
        let dim = self.manifest.encoder.encoder_dim;
        if count == 0 {
            return Ok((Vec::new(), dim, 0));
        }
        let factor = self.manifest.encoder.subsampling_factor;
        let physical = count.div_ceil(factor) * factor;
        let n_mels = self.manifest.features.n_mels;
        let mut mel_input = vec![0f32; n_mels * physical];
        for m in 0..n_mels {
            mel_input[m * physical..m * physical + count].copy_from_slice(&features[m * count..(m + 1) * count]);
        }

        let mut feeds = vec![
            ("features".to_string(), f32_input(&[1, n_mels, physical], mel_input)?),
            ("feature_lengths".to_string(), i64_input(&[1], vec![count as i64])?),
        ];
        for (i, spec) in self.manifest.frontend.states.iter().enumerate() {
            feeds.push((format!("front_{i}"), f32_input(&spec.shape, vec![0f32; spec.count()])?));
        }
        let front = self.frontend.run(feeds).map_err(crate::onnx::ort_err)?;
        let (pre_shape, pre) = out_f32(&front, "pre_encoded")?;
        let valid = out_i64(&front, "encoded_lengths")?[0];
        drop(front);

        let mut feeds = vec![
            ("features".to_string(), f32_input(&pre_shape, pre)?),
            ("feature_lengths".to_string(), i64_input(&[1], vec![valid])?),
            ("context_frames".to_string(), i64_input(&[1], vec![-1])?),
            ("position".to_string(), i64_input(&[1], vec![0])?),
            ("cache_valid".to_string(), i64_input(&[1], vec![0])?),
            ("language_vector".to_string(), f32_input(&[1, language.len()], language)?),
        ];
        for (i, spec) in self.manifest.encoder.states.iter().enumerate() {
            feeds.push((format!("cache_{i}"), f32_input(&spec.shape, vec![0f32; spec.count()])?));
        }
        let out = self.encoder.run(feeds).map_err(crate::onnx::ort_err)?;
        let (shape, encoded) = out_f32(&out, "encoded")?;
        let length = out_i64(&out, "encoded_lengths")?[0].max(0) as usize;
        let (dim, frames) = (shape[1], shape[2]);
        let used = length.min(frames);
        if used == frames {
            return Ok((encoded, dim, used));
        }
        let mut sliced = vec![0f32; dim * used];
        for d in 0..dim {
            sliced[d * used..(d + 1) * used].copy_from_slice(&encoded[d * frames..d * frames + used]);
        }
        Ok((sliced, dim, used))
    }
}
