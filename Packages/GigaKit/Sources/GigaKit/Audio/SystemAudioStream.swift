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
    private var tapUUID = UUID()
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var continuation: AsyncStream<Packet>.Continuation?
    private var resampler: Resampler?
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "kz.aidilab.qaztribber.system-audio", qos: .userInitiated)
    /// Синхронизирует жизненный цикл подключения (старт/пересборка/остановка) и флаг active.
    private let lifecycleLock = NSLock()
    private var active = false
    /// Очередь пересборки при смене устройства вывода; не IO-очередь, чтобы не мешать IOProc.
    private let stateQueue = DispatchQueue(label: "kz.aidilab.qaztribber.system-audio.state")
    private var outputListener: AudioObjectPropertyListenerBlock?
    /// «Будильник» тапа: тишайший бесконечный вывод. Тап активируется, только когда в устройство
    /// вывода кто-то пишет, — без этого запись, начатая до начала совещания, теряет первые секунды
    /// или всю системную дорожку.
    private var armEngine: AVAudioEngine?
    private var armPlayer: AVAudioPlayerNode?
    public private(set) var recorded: [Float] = []
    public var keepRecording = false

    public init() {}

    public func start() throws -> AsyncStream<Packet> {
        // Тап на весь системный звук, кроме своего процесса (плеер приложения в запись не попадает).
        var exclude: [AudioObjectID] = []
        if let own = try? Self.processObject(pid: getpid()) { exclude.append(own) }
        let tap = CATapDescription(monoGlobalTapButExcludeProcesses: exclude)
        tap.uuid = UUID()
        tapUUID = tap.uuid
        tap.muteBehavior = .unmuted
        tap.isPrivate = true
        try check(AudioHardwareCreateProcessTap(tap, &tapID), "создать тап системного звука")

        recorded.removeAll()
        let (stream, continuation) = AsyncStream<Packet>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation

        lifecycleLock.lock()
        do {
            try attachToDefaultOutput()
            active = true
        } catch {
            lifecycleLock.unlock()
            stop()
            throw error
        }
        lifecycleLock.unlock()
        installOutputListener()
        armTapWithSilence()
        return stream
    }

    public func stop() {
        lifecycleLock.lock()
        active = false
        removeOutputListener()
        armPlayer?.stop()
        armEngine?.stop()
        armEngine = nil
        armPlayer = nil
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
        Self.unmuteDefaultOutput()
        lifecycleLock.unlock()
        lock.lock()
        continuation?.finish()
        continuation = nil
        lock.unlock()
    }

    /// Подключается к текущему устройству вывода по умолчанию: агрегат с тапом → IOProc → старт.
    /// Вызывать под lifecycleLock.
    private func attachToDefaultOutput() throws {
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
                kAudioSubTapUIDKey: tapUUID.uuidString,
            ]],
        ]
        var newDevice = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(description as CFDictionary, &newDevice), "создать агрегатное устройство")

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
        var newProc: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcIDWithBlock(&newProc, newDevice, queue) { [weak self] _, input, _, _, _ in
            guard let self,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil),
                  buffer.frameLength > 0 else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            guard let samples = try? self.resampler?.convert(buffer), !samples.isEmpty else { return }
            if self.keepRecording { self.recorded.append(contentsOf: samples) }
            self.continuation?.yield(Packet(samples: samples, levelDB: levelDB(samples)))
        }, "подключиться к устройству")
        try check(AudioDeviceStart(newDevice, newProc), "начать захват системного звука")
        deviceID = newDevice
        procID = newProc
    }

    /// Устройство вывода по умолчанию сменилось (например, подключили наушники): пересобираем
    /// агрегат на новом устройстве, не прерывая запись — `recorded` копится непрерывно.
    private func rebuildForDeviceChange() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard active else { return }
        if let procID {
            AudioDeviceStop(deviceID, procID)
            AudioDeviceDestroyIOProcID(deviceID, procID)
            self.procID = nil
        }
        if deviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(deviceID)
            deviceID = kAudioObjectUnknown
        }
        do {
            try attachToDefaultOutput()
            NSLog("Qaztribber: захват системного звука переключён на новое устройство вывода")
        } catch {
            NSLog("Qaztribber: не удалось переключить захват системного звука на новое устройство: %@",
                  error.localizedDescription)
        }
        Self.unmuteDefaultOutput()
    }

    /// Разрушение агрегата с тапом паркует DSP устройства вывода и оставляет его замьюченным —
    /// тогда весь звук, заигравший позже (например, совещание), молчит до ручного размьючивания.
    private static func unmuteDefaultOutput() {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return }
        var mute = UInt32(0)
        var addrMute = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
                                                  mScope: kAudioObjectPropertyScopeOutput,
                                                  mElement: kAudioObjectPropertyElementMain)
        if AudioObjectSetPropertyData(device, &addrMute, 0, nil, UInt32(MemoryLayout<UInt32>.size), &mute) == noErr {
            NSLog("Qaztribber: звук устройства вывода восстановлен")
        }
    }

    private func installOutputListener() {
        guard outputListener == nil else { return }
        var address = Self.defaultOutputAddress
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.rebuildForDeviceChange()
        }
        guard AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, stateQueue, block) == noErr
        else { return }
        outputListener = block
    }

    private func removeOutputListener() {
        guard let outputListener else { return }
        var address = Self.defaultOutputAddress
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, stateQueue, outputListener)
        self.outputListener = nil
    }

    private static var defaultOutputAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                                   mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    /// Прокручивает тишину через устройство вывода, чтобы coreaudiod запустил тап сразу,
    /// а не через ~2 с после первого звука. Свой звук приложения в тап исключён.
    private func armTapWithSilence() {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        let fmt = engine.mainMixerNode.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0,
              let silence = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(fmt.sampleRate)) else { return }
        silence.frameLength = silence.frameCapacity
        engine.connect(player, to: engine.mainMixerNode, format: fmt)
        do {
            try engine.start()
            player.scheduleBuffer(silence, at: nil, options: .loops)
            player.play()
            armEngine = engine
            armPlayer = player
        } catch {
            NSLog("Qaztribber: не удалось активировать тап тишиной: %@", error.localizedDescription)
        }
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
