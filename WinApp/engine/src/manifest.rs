//! Описание экспортированной модели (`manifest.json`, пишет tools/export_model.py).
//! Порт `ModelManifest.swift`: движок не знает о модели ничего, кроме этого файла.

use std::collections::HashMap;
use std::path::Path;

use serde::Deserialize;

use crate::Error;

#[derive(Debug, Clone, Deserialize)]
pub struct FeatureParams {
    pub sample_rate: usize,
    pub n_mels: usize,
    pub hop_length: usize,
    pub win_length: usize,
    pub n_fft: usize,
    pub center: bool,
    pub mel_scale: String,
    pub mel_norm: Option<String>,
    pub window: String,
    pub power: f64,
    pub f_min: f64,
    pub f_max: Option<f64>,
    pub clamp_min: f64,
    pub clamp_max: f64,
}

/// Размерность: число или имя динамической оси.
#[derive(Debug, Clone, Deserialize)]
#[serde(untagged)]
pub enum ShapeDim {
    Fixed(i64),
    Dynamic(String),
}

#[derive(Debug, Clone, Deserialize)]
pub struct IoSpec {
    pub name: String,
    pub dtype: String,
    pub shape: Vec<ShapeDim>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct Graph {
    pub file: String,
    pub inputs: Vec<IoSpec>,
    pub outputs: Vec<IoSpec>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct StateSpec {
    pub shape: Vec<usize>,
    pub dtype: String,
}

impl StateSpec {
    pub fn count(&self) -> usize {
        self.shape.iter().product()
    }
}

#[derive(Debug, Clone, Deserialize)]
pub struct Encoder {
    pub variants: HashMap<String, Graph>,
    pub subsampling_factor: usize,
    pub frame_shift_ms: f64,
    pub encoder_dim: usize,
    pub states: Vec<StateSpec>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct Frontend {
    pub file: String,
    pub states: Vec<StateSpec>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct Head {
    pub vocab: Vec<String>,
    pub sentencepiece: bool,
    pub blank_id: usize,
    pub pred_hidden: usize,
    pub pred_rnn_layers: usize,
    pub max_symbols: usize,
    pub decoder: Graph,
    pub joint: Graph,
}

#[derive(Debug, Clone, Deserialize)]
pub struct Vad {
    pub file: String,
    pub features: FeatureParams,
    pub subsampling_factor: usize,
    pub window_sec: f64,
}

impl Vad {
    pub fn step_sec(&self) -> f64 {
        (self.subsampling_factor * self.features.hop_length) as f64 / self.features.sample_rate as f64
    }
}

#[derive(Debug, Clone, Deserialize)]
pub struct Manifest {
    pub format: i64,
    pub model_name: String,
    pub features: FeatureParams,
    pub languages: Vec<String>,
    #[serde(default)]
    pub language_names_ru: HashMap<String, String>,
    pub language_slots: usize,
    pub encoder: Encoder,
    pub frontend: Frontend,
    pub heads: HashMap<String, Head>,
    pub vad: Vad,
    pub files: HashMap<String, String>,
    #[serde(default)]
    pub sizes: HashMap<String, u64>,
}

impl Manifest {
    pub fn load(dir: &Path) -> Result<Manifest, Error> {
        let data = std::fs::read(dir.join("manifest.json"))?;
        serde_json::from_slice(&data).map_err(|e| Error::Model(format!("manifest.json: {e}")))
    }

    /// Варианты точности энкодера в порядке предпочтения.
    pub fn precision_variants(&self) -> Vec<String> {
        ["int8", "fp16", "fp32"]
            .iter()
            .filter(|v| self.encoder.variants.contains_key(**v))
            .map(|v| v.to_string())
            .collect()
    }
}
