@preconcurrency import AVFoundation
import Foundation

/// Захват микрофона через `AVAudioEngine`: пакеты Float32 16 кГц моно и уровень сигнала.
public final class MicrophoneStream: @unchecked Sendable {
    public struct Packet: Sendable {
        public var samples: [Float]
        /// Уровень RMS в дБFS (от -80 до 0).
        public var levelDB: Float
    }

    private let engine = AVAudioEngine()
    private var continuation: AsyncStream<Packet>.Continuation?
    private var resampler: Resampler?
    private let lock = NSLock()
    /// Исходный сигнал, если нужно сохранить запись (живая запись сохраняет m4a).
    public private(set) var recorded: [Float] = []
    public var keepRecording = false

    public init() {}

    public static func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    public static var permissionStatus: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

    /// Запускает захват. Пакеты приходят примерно каждые `bufferMs` миллисекунд.
    public func start(bufferMs: Int = 100) throws -> AsyncStream<Packet> {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { throw AudioError.microphoneDenied }
        resampler = try Resampler(inputFormat: format)
        recorded.removeAll()
        let (stream, continuation) = AsyncStream<Packet>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation
        let frames = AVAudioFrameCount(format.sampleRate * Double(bufferMs) / 1000)
        input.installTap(onBus: 0, bufferSize: frames, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            guard let samples = try? self.resampler?.convert(buffer), !samples.isEmpty else { return }
            if self.keepRecording { self.recorded.append(contentsOf: samples) }
            var sum: Float = 0
            for s in samples { sum += s * s }
            let rms = sqrt(sum / Float(samples.count))
            let db = max(-80, 20 * log10(max(rms, 1e-6)))
            self.continuation?.yield(Packet(samples: samples, levelDB: db))
        }
        engine.prepare()
        try engine.start()
        return stream
    }

    public func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        lock.lock()
        continuation?.finish()
        continuation = nil
        lock.unlock()
    }
}

/// Запись Float32 16 кГц моно в m4a (AAC).
public enum AudioWriter {
    public static func writeM4A(_ samples: [Float], to url: URL) throws {
        let format = Resampler.targetFormat
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48_000,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let chunk = 16_000
        var offset = 0
        while offset < samples.count {
            let n = min(chunk, samples.count - offset)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { break }
            buffer.frameLength = AVAudioFrameCount(n)
            samples.withUnsafeBufferPointer { src in
                buffer.floatChannelData![0].update(from: src.baseAddress! + offset, count: n)
            }
            try file.write(from: buffer)
            offset += n
        }
    }
}
