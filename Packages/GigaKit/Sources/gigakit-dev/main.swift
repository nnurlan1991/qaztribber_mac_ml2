import Darwin
import Foundation
import GigaKit

// gigakit-dev: утилита разработчика. В приложение не входит.
//
//   gigakit-dev transcribe <model_dir> <audio> [--lang auto] [--precision fp32|fp16|int8] [--coreml] [--words]
//   gigakit-dev stream <model_dir> <audio> [--lang auto] [--context 320]     поток из файла пакетами по 100 мс
//   gigakit-dev mic <model_dir> [--lang auto] [--context 320]                поток с микрофона в терминал
//   gigakit-dev bench <model_dir> <audio> [--precision ...] [--coreml]       RTF, первая частичная задержка, память
//   gigakit-dev features <model_dir> <audio> <out.npy>                       признаки для сверки

let args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String, _ fallback: String? = nil) -> String? {
    if let i = args.firstIndex(of: name), i + 1 < args.count { return args[i + 1] }
    return fallback
}
func flag(_ name: String) -> Bool { args.contains(name) }
func url(_ s: String) -> URL { URL(fileURLWithPath: (s as NSString).expandingTildeInPath) }
func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

func residentMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : 0
}

func peakMB() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_maxrss) / 1_048_576
}

func loadModel() throws -> GigaModel {
    guard args.count >= 2 else { fail("Нужна папка модели") }
    let started = Date()
    let model = try GigaModel(directory: url(args[1]), precision: option("--precision"),
                              provider: flag("--coreml") ? .coreML : .cpu)
    let elapsed = Date().timeIntervalSince(started)
    FileHandle.standardError.write("Модель \(model.precision), энкодер \(model.encoderProvider.rawValue), загрузка \(String(format: "%.1f", elapsed)) с\n".data(using: .utf8)!)
    return model
}

struct NoControl: TaskControl {
    func checkpoint() async throws {}
    func progress(processedSec: Double, totalSec: Double) async {
        FileHandle.standardError.write(String(format: "\r%.0f / %.0f с", processedSec, totalSec).data(using: .utf8)!)
    }
}

let command = args.first ?? ""
do {
    switch command {
    case "record-system":
        // gigakit-dev record-system <секунды> <out.m4a>: проверка захвата системного звука.
        guard #available(macOS 14.2, *), args.count >= 3 else { fail("record-system <секунды> <out.m4a>, macOS 14.2+") }
        let sys = SystemAudioStream()
        sys.keepRecording = true
        _ = try sys.start()
        try await Task.sleep(nanoseconds: UInt64((Double(args[1]) ?? 5) * 1e9))
        sys.stop()
        let peak = sys.recorded.map(abs).max() ?? 0
        print("Записано \(sys.recorded.count) отсчётов, пик \(peak)")
        try AudioWriter.writeM4A(sys.recorded, to: url(args[2]))
    case "transcribe":
        let model = try loadModel()
        let samples = try AudioDecoder.decode(url: url(args[2]))
        let started = Date()
        let result = try await LongformTranscriber.transcribe(model: model, samples: samples, language: option("--lang", "auto")!,
                                                             wordTimestamps: flag("--words"), control: NoControl())
        let elapsed = Date().timeIntervalSince(started)
        FileHandle.standardError.write("\n".data(using: .utf8)!)
        if flag("--json") {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            print(String(decoding: try encoder.encode(result), as: UTF8.self))
        } else {
            for name in model.headNames {
                print("[\(name)] \(result.text(name))")
            }
        }
        FileHandle.standardError.write(String(format: "RTF %.3f (%.1f с на %.1f с аудио), пик памяти %.0f МБ\n",
                                              elapsed / max(result.duration, 0.001), elapsed, result.duration, peakMB()).data(using: .utf8)!)

    case "stream":
        let model = try loadModel()
        let samples = try AudioDecoder.decode(url: url(args[2]))
        let recognizer = try StreamingRecognizer(model: model, language: option("--lang", "auto")!,
                                                 futureContextMs: Int(option("--context", "320")!)!)
        var offset = 0
        while offset < samples.count {
            let packet = Array(samples[offset..<min(samples.count, offset + 1600)])
            offset += packet.count
            let partial = try recognizer.transcribePartial(packet)
            if let e2e = partial["e2e"], !e2e.text.isEmpty || !e2e.draft.isEmpty {
                print(String(format: "%6.2f с  %@ ‖ %@", Double(offset) / 16000, e2e.confirmed, e2e.draft))
            }
        }
        let tail = try recognizer.flush()
        for name in model.headNames { print("[\(name)] \(tail[name]!.confirmed)") }

    case "mic":
        let model = try loadModel()
        guard await MicrophoneStream.requestPermission() else { fail("Нет доступа к микрофону") }
        let recognizer = try StreamingRecognizer(model: model, language: option("--lang", "auto")!,
                                                 futureContextMs: Int(option("--context", "320")!)!)
        let mic = MicrophoneStream()
        let stream = try mic.start()
        signal(SIGINT, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        source.setEventHandler { mic.stop() }
        source.resume()
        print("Говорите. Ctrl+C для остановки.")
        for await packet in stream {
            let partial = try recognizer.transcribePartial(packet.samples)
            let e2e = partial["e2e"]!
            print("\r\u{1B}[2K\(e2e.confirmed) \u{1B}[2m\(e2e.draft)\u{1B}[0m", terminator: "")
            fflush(stdout)
        }
        let tail = try recognizer.flush()
        print("\n[e2e] \(tail["e2e"]!.confirmed)")

    case "bench":
        let memBefore = residentMB()
        let loadStart = Date()
        let model = try loadModel()
        let loadTime = Date().timeIntervalSince(loadStart)
        let samples = try AudioDecoder.decode(url: url(args[2]))
        let duration = Double(samples.count) / 16000
        // Полный контекст.
        let started = Date()
        let result = try await LongformTranscriber.transcribe(model: model, samples: samples, language: option("--lang", "auto")!)
        let full = Date().timeIntervalSince(started)
        // Поток 320 мс: задержка первого частичного результата и время на пакет.
        let recognizer = try StreamingRecognizer(model: model, language: option("--lang", "auto")!, futureContextMs: 320)
        var firstPartial: Double?
        var offset = 0
        var maxPacket = 0.0
        let streamStart = Date()
        while offset < samples.count {
            let packet = Array(samples[offset..<min(samples.count, offset + 1600)])
            offset += packet.count
            let t = Date()
            let partial = try recognizer.transcribePartial(packet)
            maxPacket = max(maxPacket, Date().timeIntervalSince(t))
            if firstPartial == nil, let e2e = partial["e2e"], !(e2e.confirmed + e2e.draft).isEmpty {
                firstPartial = Double(offset) / 16000 + Date().timeIntervalSince(t)
            }
        }
        let flushStart = Date()
        _ = try recognizer.flush()
        let flushTime = Date().timeIntervalSince(flushStart)
        let streamTime = Date().timeIntervalSince(streamStart)
        print("""
        precision=\(model.precision) provider=\(model.encoderProvider.rawValue)
        load_s=\(String(format: "%.2f", loadTime)) audio_s=\(String(format: "%.1f", duration))
        full_rtf=\(String(format: "%.3f", full / duration)) stream_rtf=\(String(format: "%.3f", streamTime / duration))
        first_partial_s=\(firstPartial.map { String(format: "%.2f", $0) } ?? "-") max_packet_ms=\(String(format: "%.0f", maxPacket * 1000)) flush_ms=\(String(format: "%.0f", flushTime * 1000))
        rss_before_mb=\(String(format: "%.0f", memBefore)) rss_after_mb=\(String(format: "%.0f", residentMB())) peak_mb=\(String(format: "%.0f", peakMB()))
        e2e: \(result.text("e2e"))
        """)

    case "features":
        let model = try loadModel()
        let samples = try AudioDecoder.decode(url: url(args[2]))
        let mel = MelFeatureExtractor(params: model.manifest.features)
        let (f, frames) = mel.compute(samples)
        try Npy.write(f, shape: [model.manifest.features.nMels, frames], to: url(args[3]))

    default:
        print("""
        gigakit-dev transcribe <model_dir> <audio> [--lang auto] [--precision fp32|fp16|int8] [--coreml] [--words] [--json]
        gigakit-dev stream <model_dir> <audio> [--lang auto] [--context 320]
        gigakit-dev mic <model_dir> [--lang auto] [--context 320]
        gigakit-dev bench <model_dir> <audio> [--precision ...] [--coreml]
        gigakit-dev features <model_dir> <audio> <out.npy>
        """)
    }
} catch {
    fail("Ошибка: \(error.localizedDescription)")
}
