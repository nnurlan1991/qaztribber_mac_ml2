//! Лог-мел признаки (порт `MelFeatureExtractor.swift` / `gigaam.preprocess.FeatureExtractor`):
//! STFT с окном Ханна (periodic), |X|^2, мел-фильтры HTK, log(clamp).
//! Выход в порядке [mel][frame], как тензор `[n_mels, frames]` в PyTorch.

use std::sync::Arc;

use rustfft::num_complex::Complex32;
use rustfft::{Fft, FftPlanner};

use crate::manifest::FeatureParams;

pub struct MelExtractor {
    pub params: FeatureParams,
    window: Vec<f32>,
    filterbank: Vec<f32>, // [n_mels][n_freqs]
    n_freqs: usize,
    fft: Arc<dyn Fft<f32>>,
}

impl MelExtractor {
    pub fn new(params: &FeatureParams) -> MelExtractor {
        assert!(params.window == "hann", "Поддерживается только окно Ханна");
        assert!(params.power == 2.0, "Поддерживается только power = 2");
        assert!(params.mel_norm.is_none(), "Нормировка мел-фильтров не поддерживается");
        let n = params.n_fft;
        // torch.hann_window(win_length, periodic=True), дополненное нулями до n_fft по центру.
        let mut window = vec![0f32; n];
        let offset = (n - params.win_length) / 2;
        for i in 0..params.win_length {
            window[offset + i] =
                (0.5 - 0.5 * (2.0 * std::f64::consts::PI * i as f64 / params.win_length as f64).cos()) as f32;
        }
        let n_freqs = n / 2 + 1;
        let filterbank = mel_filterbank(
            n_freqs,
            params.f_min,
            params.f_max.unwrap_or((params.sample_rate / 2) as f64),
            params.n_mels,
            params.sample_rate,
            params.mel_scale == "htk",
        );
        let fft = FftPlanner::<f32>::new().plan_fft_forward(n);
        MelExtractor { params: params.clone(), window, filterbank, n_freqs, fft }
    }

    /// Число кадров для `count` сэмплов.
    pub fn frame_count(&self, count: usize) -> usize {
        let p = &self.params;
        if p.center {
            return count / p.hop_length + 1;
        }
        if count < p.n_fft {
            0
        } else {
            (count - p.n_fft) / p.hop_length + 1
        }
    }

    /// Признаки `[n_mels * frames]` в порядке mel-major и число кадров.
    pub fn compute(&self, samples: &[f32]) -> (Vec<f32>, usize) {
        let p = &self.params;
        let padded;
        let signal: &[f32] = if p.center {
            padded = reflect_pad(samples, p.n_fft / 2);
            &padded
        } else {
            samples
        };
        let n = p.n_fft;
        let frames = if signal.len() >= n { (signal.len() - n) / p.hop_length + 1 } else { 0 };
        let n_mels = p.n_mels;
        let mut out = vec![0f32; n_mels * frames];
        if frames == 0 {
            return (out, 0);
        }
        let mut buf = vec![Complex32::new(0.0, 0.0); n];
        let mut scratch = vec![Complex32::new(0.0, 0.0); self.fft.get_inplace_scratch_len()];
        let mut power = vec![0f32; self.n_freqs];
        let (lo, hi) = (p.clamp_min as f32, p.clamp_max as f32);
        for t in 0..frames {
            let start = t * p.hop_length;
            for i in 0..n {
                buf[i] = Complex32::new(signal[start + i] * self.window[i], 0.0);
            }
            self.fft.process_with_scratch(&mut buf, &mut scratch);
            for k in 0..self.n_freqs {
                power[k] = buf[k].re * buf[k].re + buf[k].im * buf[k].im;
            }
            for m in 0..n_mels {
                let row = &self.filterbank[m * self.n_freqs..(m + 1) * self.n_freqs];
                let mut acc = 0f32;
                for k in 0..self.n_freqs {
                    acc += row[k] * power[k];
                }
                out[m * frames + t] = acc.clamp(lo, hi).ln();
            }
        }
        (out, frames)
    }
}

fn reflect_pad(x: &[f32], pad: usize) -> Vec<f32> {
    if x.len() <= pad {
        return x.to_vec();
    }
    let mut out = Vec::with_capacity(x.len() + 2 * pad);
    for i in (1..=pad).rev() {
        out.push(x[i]);
    }
    out.extend_from_slice(x);
    for i in 0..pad {
        out.push(x[x.len() - 2 - i]);
    }
    out
}

/// Порт `torchaudio.functional.melscale_fbanks` (norm=None). Возвращает [n_mels][n_freqs].
fn mel_filterbank(n_freqs: usize, f_min: f64, f_max: f64, n_mels: usize, sample_rate: usize, htk: bool) -> Vec<f32> {
    let f_sp = 200.0 / 3.0;
    let min_log_hz = 1000.0;
    let min_log_mel = min_log_hz / f_sp;
    let logstep = 6.4f64.ln() / 27.0;
    let hz_to_mel = |f: f64| -> f64 {
        if htk {
            2595.0 * (1.0 + f / 700.0).log10()
        } else if f >= min_log_hz {
            min_log_mel + (f / min_log_hz).ln() / logstep
        } else {
            f / f_sp
        }
    };
    let mel_to_hz = |m: f64| -> f64 {
        if htk {
            700.0 * (10f64.powf(m / 2595.0) - 1.0)
        } else if m >= min_log_mel {
            min_log_hz * (logstep * (m - min_log_mel)).exp()
        } else {
            f_sp * m
        }
    };
    let all_freqs: Vec<f64> =
        (0..n_freqs).map(|i| (sample_rate / 2) as f64 * i as f64 / (n_freqs - 1) as f64).collect();
    let (m_min, m_max) = (hz_to_mel(f_min), hz_to_mel(f_max));
    let f_pts: Vec<f64> = (0..n_mels + 2)
        .map(|i| mel_to_hz(m_min + (m_max - m_min) * i as f64 / (n_mels + 1) as f64))
        .collect();
    let mut fb = vec![0f32; n_mels * n_freqs];
    for m in 0..n_mels {
        let down_diff = f_pts[m + 1] - f_pts[m];
        let up_diff = f_pts[m + 2] - f_pts[m + 1];
        for k in 0..n_freqs {
            let down = (all_freqs[k] - f_pts[m]) / down_diff;
            let up = (f_pts[m + 2] - all_freqs[k]) / up_diff;
            fb[m * n_freqs + k] = down.min(up).max(0.0) as f32;
        }
    }
    fb
}
