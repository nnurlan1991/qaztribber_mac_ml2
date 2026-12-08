@preconcurrency import AVFoundation
import Foundation

/// Преобразует PCM-буферы любого формата во Float32 16 кГц моно через `AVAudioConverter`.
public final class Resampler: @unchecked Sendable {
    public static let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    private var converter: AVAudioConverter?
    private var converterInputRate: Double = 0
    private var didLogInvalidFormat = false

    public init(inputFormat: AVAudioFormat) throws {
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let mono = Self.monoFormat(sampleRate: inputFormat.sampleRate) else {
            throw AudioError.unsupportedFormat("\(inputFormat)")
        }
        if mono.sampleRate != Self.targetFormat.sampleRate {
            converter = try Self.makeConverter(from: mono)
            converterInputRate = mono.sampleRate
        }
    }

    /// Конвертирует один буфер. `final = true` сбрасывает остаток в конвертере.
    public func convert(_ buffer: AVAudioPCMBuffer, final: Bool = false) throws -> [Float] {
        guard buffer.frameLength > 0 else { return [] }
        let source = try downmix(buffer)
        let rate = source.format.sampleRate
        guard rate > 0, let samples = source.floatChannelData?[0] else {
            throw invalidFormat(source.format)
        }
        if rate == Self.targetFormat.sampleRate {
            return Array(UnsafeBufferPointer(start: samples, count: Int(source.frameLength)))
        }
        if converter == nil || converterInputRate != rate {
            converter = try Self.makeConverter(from: source.format)
            converterInputRate = rate
        }
        guard let converter else { throw invalidFormat(source.format) }
        let ratio = Self.targetFormat.sampleRate / rate
        let capacity = AVAudioFrameCount(Double(source.frameLength) * ratio) + 4096
        var result: [Float] = []
        var consumed = false
        while true {
            guard let out = AVAudioPCMBuffer(pcmFormat: Self.targetFormat, frameCapacity: capacity) else { break }
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, inputStatus in
                if consumed {
                    inputStatus.pointee = final ? .endOfStream : .noDataNow
                    return nil
                }
                consumed = true
                inputStatus.pointee = .haveData
                return source
            }
            if let error { throw AudioError.decodeFailed(error.localizedDescription) }
            if out.frameLength > 0, let outSamples = out.floatChannelData?[0] {
                result.append(contentsOf: UnsafeBufferPointer(start: outSamples, count: Int(out.frameLength)))
            }
            if status == .endOfStream || status == .inputRanDry || status == .error { break }
            if out.frameLength == 0 { break }
        }
        if final { converter.reset() }
        return result
    }

    private static func monoFormat(sampleRate: Double) -> AVAudioFormat? {
        guard sampleRate > 0 else { return nil }
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                             channels: 1, interleaved: false)
    }

    private static func makeConverter(from format: AVAudioFormat) throws -> AVAudioConverter {
        guard let converter = AVAudioConverter(from: format, to: targetFormat) else {
            throw AudioError.unsupportedFormat("\(format)")
        }
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
        return converter
    }

    private func invalidFormat(_ format: AVAudioFormat) -> AudioError {
        if !didLogInvalidFormat {
            NSLog("Qaztribber: некорректный формат аудиобуфера: %@", String(describing: format))
            didLogInvalidFormat = true
        }
        return AudioError.unsupportedFormat(String(describing: format))
    }

    /// Сводит каналы к моно усреднением (как ffmpeg) в формате Float32 исходной частоты.
    private func downmix(_ buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        let fmt = buffer.format
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else { throw invalidFormat(fmt) }
        if fmt.channelCount == 1 && fmt.commonFormat == .pcmFormatFloat32 && !fmt.isInterleaved {
            return buffer
        }
        // Сначала в Float32 неинтерливный с теми же каналами.
        guard let floatFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: fmt.sampleRate,
                                              channels: fmt.channelCount, interleaved: false) else {
            throw invalidFormat(fmt)
        }
        var floatBuffer = buffer
        if fmt != floatFormat {
            guard let c = AVAudioConverter(from: fmt, to: floatFormat),
                  let b = AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: buffer.frameLength) else {
                throw invalidFormat(fmt)
            }
            try c.convert(to: b, from: buffer)
            floatBuffer = b
        }
        let channels = Int(floatFormat.channelCount)
        let frames = Int(floatBuffer.frameLength)
        guard let mono = Self.monoFormat(sampleRate: fmt.sampleRate),
              let out = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(frames)),
              let dst = out.floatChannelData?[0],
              let src = floatBuffer.floatChannelData else {
            throw invalidFormat(fmt)
        }
        out.frameLength = AVAudioFrameCount(frames)
        let scale = 1 / Float(channels)
        for i in 0..<frames {
            var sum: Float = 0
            for c in 0..<channels { sum += src[c][i] }
            dst[i] = sum * scale
        }
        didLogInvalidFormat = false
        return out
    }
}