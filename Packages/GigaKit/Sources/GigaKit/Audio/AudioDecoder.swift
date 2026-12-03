@preconcurrency import AVFoundation
import Foundation

public enum AudioError: Error, LocalizedError, Sendable {
    case unsupportedFormat(String)
    case oggNotSupported
    case decodeFailed(String)
    case noAudioTrack
    case microphoneDenied
    case systemAudio(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let f): return "Неподдерживаемый формат аудио: \(f)"
        case .oggNotSupported: return "Формат OGG/Opus пока не поддерживается, сконвертируйте файл в M4A."
        case .decodeFailed(let m): return "Не удалось прочитать аудио: \(m)"
        case .noAudioTrack: return "В файле нет аудиодорожки."
        case .microphoneDenied: return "Нет доступа к микрофону."
        case .systemAudio(let m): return m
        }
    }
}

/// Декодирует WAV, MP3, M4A, AAC, FLAC, AIFF и аудиодорожку MP4/MOV во Float32 16 кГц моно.
public enum AudioDecoder {
    public static let supportedExtensions: Set<String> = ["wav", "mp3", "m4a", "aac", "flac", "aif", "aiff", "aifc", "caf", "mp4", "mov", "m4v"]

    public static func decode(url: URL) throws -> [Float] {
        let ext = url.pathExtension.lowercased()
        if ["ogg", "oga", "opus", "webm"].contains(ext) { throw AudioError.oggNotSupported }
        if ["mp4", "mov", "m4v"].contains(ext) {
            return try decodeWithAssetReader(url: url)
        }
        do {
            return try decodeWithAudioFile(url: url)
        } catch {
            return try decodeWithAssetReader(url: url)
        }
    }

    /// Длительность файла в секундах без полного декодирования.
    public static func duration(url: URL) -> Double? {
        if let file = try? AVAudioFile(forReading: url) {
            return Double(file.length) / file.processingFormat.sampleRate
        }
        return nil
    }

    static func decodeWithAudioFile(url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let resampler = try Resampler(inputFormat: format)
        let chunk: AVAudioFrameCount = 1 << 16
        var result: [Float] = []
        result.reserveCapacity(Int(Double(file.length) * 16_000 / format.sampleRate) + 16)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else {
            throw AudioError.unsupportedFormat("\(format)")
        }
        while file.framePosition < file.length {
            try file.read(into: buffer, frameCount: chunk)
            if buffer.frameLength == 0 { break }
            let last = file.framePosition >= file.length
            result.append(contentsOf: try resampler.convert(buffer, final: last))
        }
        return result
    }

    static func decodeWithAssetReader(url: URL) throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let semaphore = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var track: AVAssetTrack?
        nonisolated(unsafe) var loadError: Error?
        Task {
            do { track = try await asset.loadTracks(withMediaType: .audio).first } catch { loadError = error }
            semaphore.signal()
        }
        semaphore.wait()
        if let loadError { throw AudioError.decodeFailed(loadError.localizedDescription) }
        guard let track else { throw AudioError.noAudioTrack }
        let reader = try AVAssetReader(asset: asset)
        // Читаем во Float32 исходной частоты, моно сводим сами, ресемплинг через AVAudioConverter.
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
            AVNumberOfChannelsKey: 1,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        guard reader.startReading() else {
            throw AudioError.decodeFailed(reader.error?.localizedDescription ?? "AVAssetReader")
        }
        var resampler: Resampler?
        var result: [Float] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let desc = CMSampleBufferGetFormatDescription(sample),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee else { continue }
            let frames = CMSampleBufferGetNumSamples(sample)
            guard frames > 0 else { continue }
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: asbd.mSampleRate, channels: 1, interleaved: false)!
            if resampler == nil { resampler = try Resampler(inputFormat: format) }
            guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { continue }
            pcm.frameLength = AVAudioFrameCount(frames)
            let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sample, at: 0, frameCount: Int32(frames), into: pcm.mutableAudioBufferList)
            guard status == noErr else { throw AudioError.decodeFailed("CMSampleBuffer \(status)") }
            result.append(contentsOf: try resampler!.convert(pcm))
        }
        if reader.status == .failed {
            throw AudioError.decodeFailed(reader.error?.localizedDescription ?? "AVAssetReader")
        }
        return result
    }
}
