//! Чтение аудио и аудиодорожки видео во Float32 16 кГц моно (symphonia + rubato).
//! Каналы сводятся усреднением (как ffmpeg и Mac-версия).

use std::fs::File;
use std::path::Path;

use rubato::{Resampler, SincFixedIn, SincInterpolationParameters, SincInterpolationType, WindowFunction};
use symphonia::core::audio::SampleBuffer;
use symphonia::core::codecs::{DecoderOptions, CODEC_TYPE_NULL};
use symphonia::core::errors::Error as SymError;
use symphonia::core::formats::FormatOptions;
use symphonia::core::io::MediaSourceStream;
use symphonia::core::meta::MetadataOptions;
use symphonia::core::probe::Hint;

use crate::{Error, SAMPLE_RATE};

/// Расширения, которые принимает приложение (как у Mac-версии, плюс ogg/vorbis).
pub const SUPPORTED_EXTENSIONS: &[&str] = &[
    "wav", "mp3", "m4a", "aac", "flac", "ogg", "aif", "aiff", "aifc", "caf", "mp4", "mov", "m4v",
];

pub fn is_supported(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .map(|e| SUPPORTED_EXTENSIONS.contains(&e.to_lowercase().as_str()))
        .unwrap_or(false)
}

/// Декодирует файл в моно 16 кГц.
pub fn decode_file(path: &Path, cancelled: &dyn Fn() -> bool) -> Result<Vec<f32>, Error> {
    let (mono, rate) = decode_native(path, cancelled)?;
    resample(&mono, rate, SAMPLE_RATE as u32)
}

/// Декодирует первую аудиодорожку в моно с исходной частотой.
fn decode_native(path: &Path, cancelled: &dyn Fn() -> bool) -> Result<(Vec<f32>, u32), Error> {
    let file = File::open(path).map_err(|e| Error::Audio(e.to_string()))?;
    let mss = MediaSourceStream::new(Box::new(file), Default::default());
    let mut hint = Hint::new();
    if let Some(ext) = path.extension().and_then(|e| e.to_str()) {
        hint.with_extension(&ext.to_lowercase());
    }
    let probed = symphonia::default::get_probe()
        .format(&hint, mss, &FormatOptions::default(), &MetadataOptions::default())
        .map_err(|e| Error::Audio(format!("формат не распознан ({e})")))?;
    let mut format = probed.format;
    let track = format
        .tracks()
        .iter()
        .find(|t| t.codec_params.codec != CODEC_TYPE_NULL && t.codec_params.sample_rate.is_some())
        .ok_or_else(|| Error::Audio("в файле нет поддерживаемой аудиодорожки".into()))?;
    let track_id = track.id;
    let mut rate = track.codec_params.sample_rate.unwrap_or(SAMPLE_RATE as u32);
    let mut decoder = symphonia::default::get_codecs()
        .make(&track.codec_params, &DecoderOptions::default())
        .map_err(|e| Error::Audio(format!("кодек не поддерживается ({e})")))?;

    let mut mono: Vec<f32> = Vec::new();
    let mut buf: Option<SampleBuffer<f32>> = None;
    let mut packets = 0usize;
    loop {
        let packet = match format.next_packet() {
            Ok(p) => p,
            Err(SymError::IoError(e)) if e.kind() == std::io::ErrorKind::UnexpectedEof => break,
            Err(SymError::ResetRequired) => break,
            Err(e) => return Err(Error::Audio(e.to_string())),
        };
        packets += 1;
        if packets % 256 == 0 && cancelled() {
            return Err(Error::Cancelled);
        }
        if packet.track_id() != track_id {
            continue;
        }
        let decoded = match decoder.decode(&packet) {
            Ok(d) => d,
            Err(SymError::DecodeError(_)) => continue, // битый пакет пропускаем
            Err(e) => return Err(Error::Audio(e.to_string())),
        };
        let spec = *decoded.spec();
        rate = spec.rate;
        let channels = spec.channels.count().max(1);
        let need = decoded.capacity() as u64;
        if buf.as_ref().map(|b| (b.capacity() as u64) < need * channels as u64).unwrap_or(true) {
            buf = Some(SampleBuffer::<f32>::new(need, spec));
        }
        let b = buf.as_mut().unwrap();
        b.copy_interleaved_ref(decoded);
        let s = b.samples();
        if channels == 1 {
            mono.extend_from_slice(s);
        } else {
            let scale = 1.0 / channels as f32;
            for frame in s.chunks_exact(channels) {
                mono.push(frame.iter().sum::<f32>() * scale);
            }
        }
    }
    Ok((mono, rate))
}

/// Ресемплинг windowed-sinc высокого качества.
pub fn resample(input: &[f32], from: u32, to: u32) -> Result<Vec<f32>, Error> {
    if from == to || input.is_empty() {
        return Ok(input.to_vec());
    }
    let params = SincInterpolationParameters {
        sinc_len: 256,
        f_cutoff: 0.95,
        interpolation: SincInterpolationType::Linear,
        oversampling_factor: 256,
        window: WindowFunction::BlackmanHarris2,
    };
    let ratio = to as f64 / from as f64;
    let chunk = 4096;
    let mut r = SincFixedIn::<f32>::new(ratio, 1.0, params, chunk, 1).map_err(|e| Error::Audio(e.to_string()))?;
    let delay = r.output_delay();
    let expected = (input.len() as f64 * ratio).ceil() as usize;
    let mut out: Vec<f32> = Vec::with_capacity(expected + delay + chunk);
    let mut pos = 0;
    while pos + chunk <= input.len() {
        let res = r.process(&[&input[pos..pos + chunk]], None).map_err(|e| Error::Audio(e.to_string()))?;
        out.extend_from_slice(&res[0]);
        pos += chunk;
    }
    if pos < input.len() {
        let res = r.process_partial(Some(&[&input[pos..]]), None).map_err(|e| Error::Audio(e.to_string()))?;
        out.extend_from_slice(&res[0]);
    }
    while out.len() < expected + delay {
        let res = r.process_partial::<&[f32]>(None, None).map_err(|e| Error::Audio(e.to_string()))?;
        if res[0].is_empty() {
            break;
        }
        out.extend_from_slice(&res[0]);
    }
    let end = (delay + expected).min(out.len());
    Ok(out[delay.min(end)..end].to_vec())
}

/// Сохраняет моно-запись в WAV (16 бит).
pub fn write_wav(path: &Path, samples: &[f32], rate: u32) -> Result<(), Error> {
    let spec = hound::WavSpec { channels: 1, sample_rate: rate, bits_per_sample: 16, sample_format: hound::SampleFormat::Int };
    let mut w = hound::WavWriter::create(path, spec).map_err(|e| Error::Audio(e.to_string()))?;
    for &s in samples {
        w.write_sample((s.clamp(-1.0, 1.0) * 32767.0).round() as i16).map_err(|e| Error::Audio(e.to_string()))?;
    }
    w.finalize().map_err(|e| Error::Audio(e.to_string()))
}
