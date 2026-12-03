//! Проверка движка из терминала: giga-cli <папка модели> <аудио> [--lang auto]
use std::path::PathBuf;
use std::time::Instant;

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() < 3 {
        eprintln!("giga-cli <папка модели> <аудио> [--lang auto]");
        std::process::exit(2);
    }
    let lang = args.iter().position(|a| a == "--lang").and_then(|i| args.get(i + 1)).cloned().unwrap_or("auto".into());
    let t0 = Instant::now();
    let mut model = giga_engine::Model::load(&PathBuf::from(&args[1])).expect("модель");
    eprintln!("Модель {} загружена за {:.1} с", model.precision, t0.elapsed().as_secs_f64());
    let t1 = Instant::now();
    let samples = giga_engine::audio::decode_file(&PathBuf::from(&args[2]), &|| false).expect("аудио");
    eprintln!("Аудио {:.1} с прочитано за {:.2} с", samples.len() as f64 / 16000.0, t1.elapsed().as_secs_f64());
    let t2 = Instant::now();
    let r = giga_engine::transcribe(&mut model, &samples, &lang, &|| false,
        &mut |s| eprintln!("  {:?}", s), &mut |_| {}).expect("распознавание");
    let took = t2.elapsed().as_secs_f64();
    eprintln!("RTF {:.3} ({:.1} с на {:.1} с аудио)", took / r.duration.max(0.01), took, r.duration);
    for h in ["e2e", "raw"] {
        println!("[{h}] {}", r.text(h));
    }
}
