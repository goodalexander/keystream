import KeyStreamCore
import XCTest

// MARK: - Test Doubles

private final class MockPermissions: PermissionsChecking, @unchecked Sendable {
    var current: PermissionSnapshot
    init(_ snapshot: PermissionSnapshot = PermissionSnapshot(microphoneGranted: true, inputMonitoringGranted: true)) {
        self.current = snapshot
    }
    func snapshot() -> PermissionSnapshot { current }
    func requestMicrophone() async -> Bool { current.microphoneGranted }
    func requestInputMonitoring() -> Bool { current.inputMonitoringGranted }
    func isSecureEventInputEnabled() -> Bool { current.secureInputActive }
}

private final class MockClipboard: ClipboardWriting, @unchecked Sendable {
    private let lock = NSLock()
    private var writes: [(String, ClipboardWriteOptions)] = []

    func write(_ text: String, options: ClipboardWriteOptions) {
        lock.lock()
        writes.append((text, options))
        lock.unlock()
    }

    var allWrites: [(String, ClipboardWriteOptions)] {
        lock.lock()
        defer { lock.unlock() }
        return writes
    }
}

private final class MockKeyStatePoller: KeyStatePolling, @unchecked Sendable {
    private let lock = NSLock()
    private var pressed: Bool = true

    func setPressed(_ value: Bool) {
        lock.lock()
        pressed = value
        lock.unlock()
    }

    func isPhysicallyPressed(_ binding: PTTKeyBinding) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return pressed
    }
}

private actor MockAudioCapture: AudioCapturing {
    var isSettlingAfterWake: Bool = false
    var startCount: Int = 0
    var stopCount: Int = 0
    var failStart: Bool = false
    var eventCallback: (@Sendable (AudioCaptureEvent) -> Void)?

    func updatePreference(_ preference: MicPreference) async {}
    func prepareIfNeeded() async throws {}

    func startCapture(
        into ringBuffer: LockedPCMRingBuffer,
        onEvent: @escaping @Sendable (AudioCaptureEvent) -> Void
    ) async throws {
        if failStart {
            throw ASRError.engineFailure("Mic failed")
        }
        startCount += 1
        eventCallback = onEvent
        ringBuffer.write([0.1, -0.1, 0.2, -0.2])
        onEvent(.audioFramesAppended)
    }

    func stopCapture() async {
        stopCount += 1
        eventCallback = nil
    }

    func handleWillSleep() async {
        await stopCapture()
    }

    func handleDidWake() async {}
    func availableInputDevices() async -> [AudioInputDevice] { [] }

    func emit(_ event: AudioCaptureEvent) {
        eventCallback?(event)
    }
}

private actor MockASREngine: StreamingASREngine {
    nonisolated let engineName: String = "MockASR"
    var isModelInstalled: Bool = true
    var isLoaded: Bool = true
    var warmUpCount: Int = 0
    var unloadCount: Int = 0
    var cancelCount: Int = 0
    var finishDelayNs: UInt64 = 0
    var finalTextToReturn: String = "Hello from KeyStream."
    var throwOnFinish: Bool = false
    var samplesSeenAtFinish: Int = 0

    private var activeRing: LockedPCMRingBuffer?
    private var activeContinuation: AsyncStream<PartialTranscript>.Continuation?

    func warmUp() async throws {
        warmUpCount += 1
        isLoaded = true
    }

    func beginSession(
        id: UInt64,
        ringBuffer: LockedPCMRingBuffer
    ) async throws -> AsyncStream<PartialTranscript> {
        activeRing = ringBuffer
        var cont: AsyncStream<PartialTranscript>.Continuation!
        let stream = AsyncStream<PartialTranscript> { c in
            cont = c
        }
        activeContinuation = cont
        return stream
    }

    func emitPartial(_ partial: PartialTranscript) {
        activeContinuation?.yield(partial)
    }

    func notifyAudioAvailable(sessionID: UInt64) async {}

    func finishSession(id: UInt64) async throws -> String {
        if finishDelayNs > 0 {
            try? await Task.sleep(nanoseconds: finishDelayNs)
        }
        if let ring = activeRing {
            samplesSeenAtFinish = ring.availableSamples
        }
        activeContinuation?.finish()
        activeContinuation = nil
        if throwOnFinish {
            throw ASRError.engineFailure("Mock finish error")
        }
        return finalTextToReturn
    }

    func cancelSession(id: UInt64) async {
        cancelCount += 1
        activeContinuation?.finish()
        activeContinuation = nil
    }

    func unload() async {
        unloadCount += 1
        isLoaded = false
    }

    func setFinalText(_ text: String) { finalTextToReturn = text }
    func setFinishDelayMs(_ ms: UInt64) { finishDelayNs = ms * 1_000_000 }
    func setInstalled(_ installed: Bool) { isModelInstalled = installed }
    func setLoaded(_ loaded: Bool) { isLoaded = loaded }
}

// MARK: - State Machine & Invariant Tests

final class DictationCoordinatorTests: XCTestCase {
    private func makeTiming() -> CoordinatorTiming {
        CoordinatorTiming(
            shortcutGuardMs: 30,
            lateShortcutMs: 250,
            safetyCapSeconds: 600,
            safetyWarningSeconds: 570,
            watchdogIntervalMs: 40,
            warmFlushDeadlineMs: 150,
            coldFlushDeadlineMs: 250,
            copiedToastMs: 80,
            emptyToastMs: 80,
            errorToastMs: 80,
            permissionToastMs: 80,
            idleUnloadSeconds: 0
        )
    }

    func testFastTapInsideGuardNeverOpensMicOrWarmsModel() async throws {
        let engine = MockASREngine()
        await engine.setLoaded(false)
        let audio = MockAudioCapture()
        let clipboard = MockClipboard()
        let coord = DictationCoordinator(
            engine: engine,
            audioCapture: audio,
            clipboard: clipboard,
            permissions: MockPermissions(),
            keyStatePoller: MockKeyStatePoller(),
            timing: makeTiming()
        )

        await coord.handle(.pttDown)
        let armedPhase = await coord.phase
        XCTAssertEqual(armedPhase, .armed)
        await coord.handle(.otherKeyDown) // Fast RightCtrl+C inside guard

        try await Task.sleep(nanoseconds: 60_000_000)
        let finalPhase = await coord.phase
        let starts = await audio.startCount
        let warms = await engine.warmUpCount
        XCTAssertEqual(finalPhase, .idle)
        XCTAssertEqual(starts, 0)
        XCTAssertEqual(warms, 0)
        XCTAssertTrue(clipboard.allWrites.isEmpty)
    }

    func testFullSuccessLoopCopiesLocalOnlyAndWipesBufferAfterFinalizing() async throws {
        let engine = MockASREngine()
        await engine.setFinalText("  Ship   KeyStream   today. \n")
        let audio = MockAudioCapture()
        let clipboard = MockClipboard()
        let coord = DictationCoordinator(
            engine: engine,
            audioCapture: audio,
            clipboard: clipboard,
            permissions: MockPermissions(),
            keyStatePoller: MockKeyStatePoller(),
            timing: makeTiming()
        )

        await coord.handle(.pttDown)
        try await Task.sleep(nanoseconds: 60_000_000)
        let recPhase = await coord.phase
        XCTAssertEqual(recPhase, .recording)

        await coord.handle(.pttUp)
        try await Task.sleep(nanoseconds: 40_000_000)

        let toastPhase = await coord.phase
        XCTAssertEqual(toastPhase, .copiedToast)
        let seenDuringFinish = await engine.samplesSeenAtFinish
        XCTAssertGreaterThan(seenDuringFinish, 0, "Ring buffer must remain intact until Finalizing drains it.")
        XCTAssertEqual(coord.ringBuffer.availableSamples, 0, "Ring buffer must be wiped after Finalizing completes.")

        XCTAssertEqual(clipboard.allWrites.count, 1)
        XCTAssertEqual(clipboard.allWrites[0].0, "Ship KeyStream today.")
        XCTAssertEqual(clipboard.allWrites[0].1, ClipboardWriteOptions(localOnly: true, concealed: false))

        let hist = await coord.history.allEntries()
        XCTAssertEqual(hist.count, 1)
        XCTAssertEqual(hist[0].text, "Ship KeyStream today.")

        // Re-copy via history entry works explicitly.
        let recopied = await coord.copyHistoryEntry(id: hist[0].id)
        XCTAssertTrue(recopied)
        XCTAssertEqual(clipboard.allWrites.count, 2)
    }

    func testEscapeCancelLeavesClipboardUntouched() async throws {
        let engine = MockASREngine()
        let audio = MockAudioCapture()
        let clipboard = MockClipboard()
        let coord = DictationCoordinator(
            engine: engine,
            audioCapture: audio,
            clipboard: clipboard,
            permissions: MockPermissions(),
            keyStatePoller: MockKeyStatePoller(),
            timing: makeTiming()
        )

        await coord.handle(.pttDown)
        try await Task.sleep(nanoseconds: 60_000_000)
        await coord.handle(.escDown)

        let phase = await coord.phase
        let hud = await coord.currentHUD
        XCTAssertEqual(phase, .idle)
        XCTAssertEqual(hud, .hidden)
        XCTAssertTrue(clipboard.allWrites.isEmpty)
        XCTAssertEqual(coord.ringBuffer.availableSamples, 0)
    }

    func testLateShortcutBeforeSpeechCancelsButStrayKeyAfterSpeechIsIgnored() async throws {
        let engine = MockASREngine()
        let audio = MockAudioCapture()
        let clipboard = MockClipboard()
        let coord = DictationCoordinator(
            engine: engine,
            audioCapture: audio,
            clipboard: clipboard,
            permissions: MockPermissions(),
            keyStatePoller: MockKeyStatePoller(),
            timing: makeTiming()
        )

        // 1. Late shortcut before any text -> cancels silently
        await coord.handle(.pttDown)
        try await Task.sleep(nanoseconds: 55_000_000)
        await coord.handle(.mouseDown)
        let phaseAfterLateClick = await coord.phase
        XCTAssertEqual(phaseAfterLateClick, .idle)
        XCTAssertTrue(clipboard.allWrites.isEmpty)

        // 2. Stray keypress AFTER speech has started -> ignored, dictation continues
        await coord.handle(.pttDown)
        try await Task.sleep(nanoseconds: 55_000_000)
        let sid = await coord.activeSessionID
        await engine.emitPartial(PartialTranscript(sessionID: sid, confirmedText: "Keep going", volatileText: ""))
        try await Task.sleep(nanoseconds: 25_000_000)
        await coord.handle(.otherKeyDown)
        let stillRecording = await coord.phase
        XCTAssertEqual(stillRecording, .recording)
    }

    func testFlushTimeoutWithNoTextShowsErrorNotEmpty() async throws {
        let engine = MockASREngine()
        await engine.setFinishDelayMs(500) // Exceeds 150ms warm flush deadline
        let audio = MockAudioCapture()
        let clipboard = MockClipboard()
        let coord = DictationCoordinator(
            engine: engine,
            audioCapture: audio,
            clipboard: clipboard,
            permissions: MockPermissions(),
            keyStatePoller: MockKeyStatePoller(),
            timing: makeTiming()
        )

        await coord.handle(.pttDown)
        try await Task.sleep(nanoseconds: 55_000_000)
        await coord.handle(.pttUp)
        try await Task.sleep(nanoseconds: 220_000_000)

        let phase = await coord.phase
        let hud = await coord.currentHUD
        XCTAssertEqual(phase, .errorToast)
        XCTAssertEqual(hud, .error(message: "Transcription timed out"))
        XCTAssertTrue(clipboard.allWrites.isEmpty)
    }

    func testFlushTimeoutWithSalvageableTextCommitsPartial() async throws {
        let engine = MockASREngine()
        await engine.setFinishDelayMs(500)
        let audio = MockAudioCapture()
        let clipboard = MockClipboard()
        let coord = DictationCoordinator(
            engine: engine,
            audioCapture: audio,
            clipboard: clipboard,
            permissions: MockPermissions(),
            keyStatePoller: MockKeyStatePoller(),
            timing: makeTiming()
        )

        await coord.handle(.pttDown)
        try await Task.sleep(nanoseconds: 55_000_000)
        let sid = await coord.activeSessionID
        await engine.emitPartial(PartialTranscript(sessionID: sid, confirmedText: "Partial", volatileText: "text"))
        try await Task.sleep(nanoseconds: 25_000_000)
        await coord.handle(.pttUp)
        try await Task.sleep(nanoseconds: 220_000_000)

        let phase = await coord.phase
        XCTAssertEqual(phase, .copiedToast)
        XCTAssertEqual(clipboard.allWrites.count, 1)
        XCTAssertEqual(clipboard.allWrites[0].0, "Partial text")
    }

    func testWatchdogRecoversMissedKeyUp() async throws {
        let engine = MockASREngine()
        await engine.setFinalText("Recovered release")
        let audio = MockAudioCapture()
        let clipboard = MockClipboard()
        let poller = MockKeyStatePoller()
        let coord = DictationCoordinator(
            engine: engine,
            audioCapture: audio,
            clipboard: clipboard,
            permissions: MockPermissions(),
            keyStatePoller: poller,
            timing: makeTiming()
        )

        await coord.handle(.pttDown)
        try await Task.sleep(nanoseconds: 55_000_000)
        let recPhase = await coord.phase
        XCTAssertEqual(recPhase, .recording)

        // Simulate physical release without CGEventTap delivering pttUp
        poller.setPressed(false)
        try await Task.sleep(nanoseconds: 120_000_000)

        XCTAssertEqual(clipboard.allWrites.count, 1)
        XCTAssertEqual(clipboard.allWrites[0].0, "Recovered release")
    }

    func testSilenceOnlyPreservesClipboardAndShowsEmptyToast() async throws {
        let engine = MockASREngine()
        await engine.setFinalText("   ")
        let audio = MockAudioCapture()
        let clipboard = MockClipboard()
        let coord = DictationCoordinator(
            engine: engine,
            audioCapture: audio,
            clipboard: clipboard,
            permissions: MockPermissions(),
            keyStatePoller: MockKeyStatePoller(),
            timing: makeTiming()
        )

        await coord.handle(.pttDown)
        try await Task.sleep(nanoseconds: 55_000_000)
        await coord.handle(.pttUp)
        try await Task.sleep(nanoseconds: 40_000_000)

        let emptyPhase = await coord.phase
        XCTAssertEqual(emptyPhase, .emptyToast)
        XCTAssertTrue(clipboard.allWrites.isEmpty)
    }

    func testMissingMicrophoneShowsPermissionToastWithoutOpeningMic() async throws {
        let engine = MockASREngine()
        let audio = MockAudioCapture()
        let clipboard = MockClipboard()
        let perms = MockPermissions(PermissionSnapshot(microphoneGranted: false, inputMonitoringGranted: true))
        let coord = DictationCoordinator(
            engine: engine,
            audioCapture: audio,
            clipboard: clipboard,
            permissions: perms,
            keyStatePoller: MockKeyStatePoller(),
            timing: makeTiming()
        )

        await coord.handle(.pttDown)
        try await Task.sleep(nanoseconds: 55_000_000)

        let permPhase = await coord.phase
        let startCount = await audio.startCount
        XCTAssertEqual(permPhase, .permissionToast)
        XCTAssertEqual(startCount, 0)
        XCTAssertTrue(clipboard.allWrites.isEmpty)
    }

    func testWillSleepCancelsActiveRecordingCleanly() async throws {
        let engine = MockASREngine()
        let audio = MockAudioCapture()
        let clipboard = MockClipboard()
        let coord = DictationCoordinator(
            engine: engine,
            audioCapture: audio,
            clipboard: clipboard,
            permissions: MockPermissions(),
            keyStatePoller: MockKeyStatePoller(),
            timing: makeTiming()
        )

        await coord.handle(.pttDown)
        try await Task.sleep(nanoseconds: 55_000_000)
        await coord.handleWillSleep()

        let sleepPhase = await coord.phase
        XCTAssertEqual(sleepPhase, .idle)
        XCTAssertTrue(clipboard.allWrites.isEmpty)
    }
}
