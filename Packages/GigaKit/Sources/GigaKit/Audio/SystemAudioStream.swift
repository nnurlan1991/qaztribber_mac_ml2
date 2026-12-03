@preconcurrency import AVFoundation
import CoreAudio
import Foundation

/// Захват системного звука (всё, что играет на Маке, кроме самого приложения) через Core Audio
/// process tap (macOS 14.2+): глобальный тап → приватное агрегатное устройство → IOProc.
/// Разрешение «Запись системного аудио» система спрашивает при первом запуске захвата.
/// Интерфейс как у `MicrophoneStream`: пакеты Float32 16 кГц моно, уровень, сохранение записи.
@available(macOS 14.2, *)
public final class SystemAudioStream: @unchecked Sendable {
    public typealias Packet = MicrophoneStream.Packet

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var continuation: AsyncStream<Packet>.Continuation?
    private var resampler: Resampler?
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "kz.aidilab.qaztribber.system-audio", qos: .userInitiated)
    public private(set) var recorded: [Float] = []
    public var keepRecording = false

    public init() {}

    public func start() throws -> AsyncStream<Packet> {
        // Тап на весь системный звук, кроме своего процесса (плеер приложения в запись не попадает).
        var exclude: [AudioObjectID] = []
        if let own = try? Self.processObject(pid: getpid()) { exclude.append(own) }
        let tap = CATapDescription(monoGlobalTapButExcludeProcesses: exclude)
        tap.uuid = UUID()
        tap.muteBehavior = .unmuted
        tap.isPrivate = true
        try check(AudioHardwareCreateProcessTap(tap, &tapID), "создать тап системного звука")

        let outputUID = try Self.defaultOutputUID()
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Qaztribber System Audio",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: tap.uuid.uuidString,
            ]],
        ]
        do {
            try check(AudioHardwareCreateAggregateDevice(description as CFDictionary, &deviceID), "создать агрегатное устройство")

            var asbd = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            try check(AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd), "прочитать формат тапа")
            guard let format = AVAudioFormat(streamDescription: &asbd) else {
                throw AudioError.unsupportedFormat("системный звук")
            }
            resampler = try Resampler(inputFormat: format)
            recorded.removeAll()
            let (stream, continuation) = AsyncStream<Packet>.makeStream(bufferingPolicy: .unbounded)
            self.continuation = continuation

            try check(AudioDeviceCreateIOProcIDWithBlock(&procID, deviceID, queue) { [weak self] _, input, _, _, _ in
                guard let self,
                      let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil),
                      buffer.frameLength > 0 else { return }
                self.lock.lock()
                defer { self.lock.unlock() }
                guard let samples = try? self.resampler?.convert(buffer), !samples.isEmpty else { return }
                if self.keepRecording { self.recorded.append(contentsOf: samples) }
                self.continuation?.yield(Packet(samples: samples, levelDB: levelDB(samples)))
            }, "подключиться к устройству")
            try check(AudioDeviceStart(deviceID, procID), "начать захват системного звука")
            return stream
        } catch {
            stop()
            throw error
        }
    }

    public func stop() {
        if deviceID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(deviceID, procID)
                AudioDeviceDestroyIOProcID(deviceID, procID)
            }
            AudioHardwareDestroyAggregateDevice(deviceID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        deviceID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        lock.lock()
        continuation?.finish()
        continuation = nil
        lock.unlock()
    }

    private static func processObject(pid: pid_t) throws -> AudioObjectID {
        var pid = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                             UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object), "найти процесс")
        return object
    }

    private static func defaultOutputUID() throws -> String {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device),
                  "найти устройство вывода")
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        address.mSelector = kAudioDevicePropertyDeviceUID
        try check(AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid), "прочитать устройство вывода")
        guard let uid else { throw AudioError.unsupportedFormat("нет устройства вывода") }
        return uid.takeRetainedValue() as String
    }
}

/// Уровень RMS в дБFS (от -80 до 0).
func levelDB(_ samples: [Float]) -> Float {
    var sum: Float = 0
    for s in samples { sum += s * s }
    let rms = sqrt(sum / Float(max(samples.count, 1)))
    return max(-80, 20 * log10(max(rms, 1e-6)))
}

private func check(_ status: OSStatus, _ what: String) throws {
    guard status == noErr else { throw AudioError.systemAudio("Не удалось \(what) (код \(status))") }
}

/// Сведение двух записей 16 кГц (микрофон и системный звук) в одну: сумма с мягким ограничением.
public enum AudioMixer {
    public static func mix(_ a: [Float], _ b: [Float]) -> [Float] {
        let n = max(a.count, b.count)
        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let s = (i < a.count ? a[i] : 0) + (i < b.count ? b[i] : 0)
            out[i] = abs(s) <= 0.9 ? s : copysign(0.9 + 0.1 * tanh((abs(s) - 0.9) / 0.1), s)
        }
        return out
    }
}
