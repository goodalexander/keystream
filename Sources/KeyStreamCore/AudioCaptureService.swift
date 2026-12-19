import Foundation
import os
#if canImport(AVFoundation)
import AVFoundation
#endif
#if canImport(CoreAudio)
import CoreAudio
#endif

public struct AudioInputDevice: Identifiable, Equatable, Sendable {
    public let id: String // CoreAudio UID
    public let deviceID: UInt32
    public let name: String
    public let isBuiltIn: Bool

    public init(id: String, deviceID: UInt32, name: String, isBuiltIn: Bool) {
        self.id = id
        self.deviceID = deviceID
        self.name = name
        self.isBuiltIn = isBuiltIn
    }
}

public enum AudioCaptureEvent: Sendable {
    case levelUpdate(Float)
    case audioFramesAppended
    case zeroSignalDetected
    case deviceDisconnected
    case engineFailure(String)
}

public protocol AudioCapturing: Actor {
    var isSettlingAfterWake: Bool { get }
    func updatePreference(_ preference: MicPreference) async
    func prepareIfNeeded() async throws
    func startCapture(
        into ringBuffer: LockedPCMRingBuffer,
        onEvent: @escaping @Sendable (AudioCaptureEvent) -> Void
    ) async throws
    func stopCapture() async
    func handleWillSleep() async
    func handleDidWake() async
    func availableInputDevices() async -> [AudioInputDevice]
}

#if canImport(AVFoundation) && canImport(CoreAudio)
/// Manages a prepared-stopped AVAudioEngine with automatic Bluetooth A2DP protection,
/// 16 kHz mono Float32 conversion into LockedPCMRingBuffer, zero-signal detection,
/// and proactive sleep/wake + route-change recovery.
public actor MacAudioCaptureService: AudioCapturing {
    private static let logger = Logger(subsystem: "org.postfiat.keystream", category: "AudioCapture")

    private var preference: MicPreference
    private var engine: AVAudioEngine?
    private var isCapturing: Bool = false
    private var activeDeviceID: AudioDeviceID?
    nonisolated(unsafe) private var configObserver: NSObjectProtocol?
    private var settleTask: Task<Void, Never>?
    public private(set) var isSettlingAfterWake: Bool = false

    private var activeEventCallback: (@Sendable (AudioCaptureEvent) -> Void)?

    public init(preference: MicPreference = .builtInWhenBluetoothOutput) {
        self.preference = preference
    }

    deinit {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public func updatePreference(_ preference: MicPreference) async {
        self.preference = preference
        if !isCapturing {
            teardownEngine()
            try? await prepareIfNeeded()
        }
    }

    public func prepareIfNeeded() async throws {
        if engine != nil { return }
        try buildAndPrepareEngine()
    }

    public func startCapture(
        into ringBuffer: LockedPCMRingBuffer,
        onEvent: @escaping @Sendable (AudioCaptureEvent) -> Void
    ) async throws {
        if isSettlingAfterWake, let settleTask {
            await settleTask.value
        }
        if engine == nil {
            try buildAndPrepareEngine()
        }
        guard let engine else {
            throw ASRError.engineFailure("Audio engine unavailable.")
        }

        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            teardownEngine()
            throw ASRError.engineFailure("Microphone unavailable.")
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: KeyStreamConstants.sampleRate,
            channels: 1,
            interleaved: false
        ),
        let converter = AVAudioConverter(from: hwFormat, to: targetFormat) else {
            throw ASRError.engineFailure("Unable to configure 16 kHz audio converter.")
        }

        let consecutiveZeroSamples = OSAllocatedUnfairLock<Int>(initialState: 0)
        let zeroThresholdSamples = Int(KeyStreamConstants.sampleRate * KeyStreamConstants.zeroSignalTimeoutSeconds)
        let zeroReported = OSAllocatedUnfairLock<Bool>(initialState: false)

        self.activeEventCallback = onEvent
        inputNode.removeTap(onBus: 0)

        let tapBufferSize = AVAudioFrameCount(max(512, Int(hwFormat.sampleRate * 0.08)))
        inputNode.installTap(onBus: 0, bufferSize: tapBufferSize, format: hwFormat) { buffer, _ in
            let ratio = KeyStreamConstants.sampleRate / hwFormat.sampleRate
            let outCapacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 64
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
                return
            }

            var error: NSError?
            var consumed = false
            converter.convert(to: outBuffer, error: &error) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }

            if error != nil || outBuffer.frameLength == 0 {
                return
            }

            guard let channelPtr = outBuffer.floatChannelData?[0] else { return }
            let count = Int(outBuffer.frameLength)
            let ptr = UnsafeBufferPointer(start: channelPtr, count: count)

            var sumSquares: Float = 0
            var allExactZero = true
            for sample in ptr {
                if sample != 0 {
                    allExactZero = false
                }
                sumSquares += sample * sample
            }

            ringBuffer.write(ptr)
            let rms = sqrt(sumSquares / Float(max(1, count)))
            let normalizedLevel = min(1.0, rms * 10.0)
            onEvent(.levelUpdate(normalizedLevel))
            onEvent(.audioFramesAppended)

            if allExactZero {
                let totalZero = consecutiveZeroSamples.withLock { val -> Int in
                    val += count
                    return val
                }
                if totalZero >= zeroThresholdSamples {
                    let shouldFire = zeroReported.withLock { fired -> Bool in
                        if fired { return false }
                        fired = true
                        return true
                    }
                    if shouldFire {
                        onEvent(.zeroSignalDetected)
                    }
                }
            } else {
                consecutiveZeroSamples.withLock { $0 = 0 }
            }
        }

        do {
            try engine.start()
            isCapturing = true
        } catch {
            inputNode.removeTap(onBus: 0)
            teardownEngine()
            throw ASRError.engineFailure("Failed to start microphone: \(error.localizedDescription)")
        }
    }

    public func stopCapture() async {
        guard let engine else {
            isCapturing = false
            activeEventCallback = nil
            return
        }
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning {
            engine.stop()
        }
        // Re-prepare stopped graph so next start remains fast without keeping mic open.
        engine.prepare()
        isCapturing = false
        activeEventCallback = nil
    }

    public func handleWillSleep() async {
        await stopCapture()
        teardownEngine()
    }

    public func handleDidWake() async {
        scheduleProactiveRebuild()
    }

    public func availableInputDevices() async -> [AudioInputDevice] {
        Self.queryInputDevices()
    }

    private func buildAndPrepareEngine() throws {
        teardownEngine()
        let newEngine = AVAudioEngine()
        let selectedDeviceID = resolveTargetInputDeviceID()
        if let deviceID = selectedDeviceID,
           let audioUnit = newEngine.inputNode.audioUnit {
            var devID = deviceID
            let status = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status != noErr {
                Self.logger.warning("Could not pin input AudioDeviceID=\(deviceID, privacy: .public) (OSStatus=\(status, privacy: .public)); falling back to default.")
            } else {
                self.activeDeviceID = deviceID
            }
        }

        // Touch inputNode so CoreAudio initializes the input bus before prepare().
        _ = newEngine.inputNode.outputFormat(forBus: 0)
        newEngine.prepare()
        self.engine = newEngine

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: nil
        ) { [weak self] _ in
            Task { [weak self] in
                await self?.handleConfigurationChange()
            }
        }
    }

    private func handleConfigurationChange() async {
        if isCapturing {
            let cb = activeEventCallback
            await stopCapture()
            teardownEngine()
            cb?(.deviceDisconnected)
            scheduleProactiveRebuild()
        } else {
            scheduleProactiveRebuild()
        }
    }

    private func scheduleProactiveRebuild() {
        settleTask?.cancel()
        teardownEngine()
        isSettlingAfterWake = true
        settleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: KeyStreamConstants.wakeSettleMs * 1_000_000)
            guard !Task.isCancelled else { return }
            await self?.completeProactiveRebuild()
        }
    }

    private func completeProactiveRebuild() {
        isSettlingAfterWake = false
        try? buildAndPrepareEngine()
    }

    private func teardownEngine() {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            if engine.isRunning {
                engine.stop()
            }
            engine.reset()
        }
        engine = nil
        activeDeviceID = nil
        isCapturing = false
    }

    private func resolveTargetInputDeviceID() -> AudioDeviceID? {
        let devices = Self.queryInputDevices()
        switch preference {
        case .systemDefault:
            return nil
        case let .deviceUID(uid, _):
            return devices.first(where: { $0.id == uid })?.deviceID
        case .builtInWhenBluetoothOutput:
            guard Self.isDefaultOutputBluetooth() else { return nil }
            return devices.first(where: { $0.isBuiltIn })?.deviceID
        }
    }

    // MARK: - CoreAudio HAL Queries

    private static func isDefaultOutputBluetooth() -> Bool {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address, 0, nil, &size, &deviceID
        ) == noErr, deviceID != kAudioObjectUnknown else {
            return false
        }

        var transport: UInt32 = 0
        var tSize = UInt32(MemoryLayout<UInt32>.size)
        var tAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &tAddr, 0, nil, &tSize, &transport) == noErr else {
            return false
        }
        return transport == kAudioDeviceTransportTypeBluetooth ||
               transport == kAudioDeviceTransportTypeBluetoothLE
    }

    private static func queryInputDevices() -> [AudioInputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size
        ) == noErr, size > 0 else {
            return []
        }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceIDs
        ) == noErr else {
            return []
        }

        var results: [AudioInputDevice] = []
        for id in deviceIDs where hasInputChannels(deviceID: id) {
            guard let uid = stringProperty(deviceID: id, selector: kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(deviceID: id, selector: kAudioObjectPropertyName) else {
                continue
            }
            let builtIn = transportType(deviceID: id) == kAudioDeviceTransportTypeBuiltIn
            results.append(AudioInputDevice(id: uid, deviceID: id, name: name, isBuiltIn: builtIn))
        }
        return results
    }

    private static func hasInputChannels(deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioBufferList>.size) else {
            return false
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, raw) == noErr else {
            return false
        }
        let bufferList = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return bufferList.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
    }

    private static func transportType(deviceID: AudioDeviceID) -> UInt32 {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport)
        return transport
    }

    private static func stringProperty(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfStr) == noErr,
              let value = cfStr?.takeUnretainedValue() else {
            return nil
        }
        return value as String
    }
}
#endif
