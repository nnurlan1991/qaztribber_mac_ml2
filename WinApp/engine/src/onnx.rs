//! Тонкая обёртка над `ort`: сессии с нужными настройками и обмен тензорами f32/i64.

use std::path::Path;
use std::sync::OnceLock;

use ort::environment::Environment;
use ort::session::builder::{AutoDevicePolicy, GraphOptimizationLevel};
use ort::session::{Session, SessionInputValue, SessionOutputs};
use ort::value::Tensor;

use crate::Error;

fn env() -> Result<&'static Environment, Error> {
    static ENV: OnceLock<Environment> = OnceLock::new();
    if let Some(e) = ENV.get() {
        return Ok(e);
    }
    #[cfg(windows)]
    let builder = {
        // onnxruntime.dll лежит рядом с exe; в System32 Windows 11 бывает своя, старая.
        let dll = std::env::current_exe()
            .ok()
            .and_then(|p| p.parent().map(|d| d.join("onnxruntime.dll")))
            .filter(|p| p.exists())
            .unwrap_or_else(|| "onnxruntime.dll".into());
        ort::init_from(&dll).map_err(ort_err)?
    };
    #[cfg(not(windows))]
    let builder = ort::init();
    let e = builder.with_name("giga_engine").build().map_err(ort_err)?;
    Ok(ENV.get_or_init(|| e))
}

pub fn ort_err<E: std::fmt::Display>(e: E) -> Error {
    Error::Onnx(e.to_string())
}

/// Создаёт сессию на CPU. `threads = 0` оставляет выбор ONNX Runtime (по числу ядер).
pub fn session(path: &Path, threads: usize) -> Result<Session, Error> {
    if !path.exists() {
        return Err(Error::Model(format!("Нет файла модели {}", path.display())));
    }
    let mut b = Session::builder(env()?)
        .map_err(ort_err)?
        .with_optimization_level(GraphOptimizationLevel::All)
        .map_err(ort_err)?
        .with_inter_threads(1)
        .map_err(ort_err)?
        // Только CPU: автоматический выбор ort подключает CoreML/DirectML, они медленнее
        // на этой модели и искажают голову raw (проверено на Mac: CoreML).
        .with_auto_device(AutoDevicePolicy::PreferCPU)
        .map_err(ort_err)?;
    if threads > 0 {
        b = b.with_intra_threads(threads).map_err(ort_err)?;
    }
    b.commit_from_file(path).map_err(ort_err)
}

pub fn f32_input(shape: &[usize], data: Vec<f32>) -> Result<SessionInputValue<'static>, Error> {
    let shape: Vec<i64> = shape.iter().map(|&d| d as i64).collect();
    Ok(Tensor::from_array((shape, data)).map_err(ort_err)?.into())
}

pub fn i64_input(shape: &[usize], data: Vec<i64>) -> Result<SessionInputValue<'static>, Error> {
    let shape: Vec<i64> = shape.iter().map(|&d| d as i64).collect();
    Ok(Tensor::from_array((shape, data)).map_err(ort_err)?.into())
}

/// Выход f32: форма и данные.
pub fn out_f32(outputs: &SessionOutputs, name: &str) -> Result<(Vec<usize>, Vec<f32>), Error> {
    let v = outputs.get(name).ok_or_else(|| Error::Onnx(format!("нет выхода {name}")))?;
    let (shape, data) = v.try_extract_tensor::<f32>().map_err(ort_err)?;
    Ok((shape.iter().map(|&d| d as usize).collect(), data.to_vec()))
}

/// Выход int64 (или int32/bool, приводится к i64).
pub fn out_i64(outputs: &SessionOutputs, name: &str) -> Result<Vec<i64>, Error> {
    let v = outputs.get(name).ok_or_else(|| Error::Onnx(format!("нет выхода {name}")))?;
    if let Ok((_, d)) = v.try_extract_tensor::<i64>() {
        return Ok(d.to_vec());
    }
    if let Ok((_, d)) = v.try_extract_tensor::<i32>() {
        return Ok(d.iter().map(|&x| x as i64).collect());
    }
    let (_, d) = v.try_extract_tensor::<bool>().map_err(ort_err)?;
    Ok(d.iter().map(|&x| x as i64).collect())
}
