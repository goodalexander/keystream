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
    var hasActiveSession: Bool = false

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
        hasActiveSession = true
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
        hasActiveSession = false
        activeContinuation?.finish()
        activeContinuation = nil
        if throwOnFinish {
            throw ASRError.engineFailure("Mock finish error")
        }
        return finalTextToReturn
    }

    func cancelSession(id: UInt64) async {
        cancelCount += 1
        hasActiveSession = false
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
            lateShortcutMs: 400,
            safetyCapSeconds: 600,
            safetyWarningSeconds: 570,
            watchdogIntervalMs: 40,
            warmFlushDeadlineMs: 150,
            coldFlushDeadlineMs: 250,
            copiedToastMs: 250,
            emptyToastMs: 250,
            errorToastMs: 250,
            permissionToastMs: 250,
            idleUnloadSeconds: 0
        )
    }

    private func waitUntil(
        timeoutMs: UInt64 = 1_500,
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(Int64(timeoutMs))
        while ContinuousClock.now < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    private func waitUntilRecordingReady(
        _ coord: DictationCoordinator,
        _ engine: MockASREngine
    ) async -> Bool {
        await waitUntil {
            let phase = await coord.phase
            let active = await engine.hasActiveSession
            return phase == .recording && active
        }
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
        let started = await waitUntilRecordingReady(coord, engine)
        XCTAssertTrue(started)

        await coord.handle(.pttUp)
        let copied = await waitUntil { await coord.phase == .copiedToast }
        XCTAssertTrue(copied)

        let seenDuringFinish = await engine.samplesSeenAtFinish
        XCTAssertGreaterThan(seenDuringFinish, 0, "Ring buffer must remain intact until Finalizing drains it.")
        XCTAssertEqual(coord.ringBuffer.availableSamples, 0, "Ring buffer must be wiped after Finalizing completes.")

        let writes = clipboard.allWrites
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(writes.first?.0, "Ship KeyStream today.")
        XCTAssertEqual(writes.first?.1, ClipboardWriteOptions(localOnly: true, concealed: false))

        let hist = await coord.history.allEntries()
        XCTAssertEqual(hist.count, 1)
        if let entry = hist.first {
            XCTAssertEqual(entry.text, "Ship KeyStream today.")
            let recopied = await coord.copyHistoryEntry(id: entry.id)
            XCTAssertTrue(recopied)
            XCTAssertEqual(clipboard.allWrites.count, 2)
        }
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
        let recording = await waitUntil { await coord.phase == .recording }
        XCTAssertTrue(recording)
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
        let rec1 = await waitUntil { await coord.phase == .recording }
        XCTAssertTrue(rec1)
        await coord.handle(.mouseDown)
        let phaseAfterLateClick = await coord.phase
        XCTAssertEqual(phaseAfterLateClick, .idle)
        XCTAssertTrue(clipboard.allWrites.isEmpty)

        // 2. Stray keypress AFTER speech has started -> ignored, dictation continues
        await coord.handle(.pttDown)
        let rec2 = await waitUntilRecordingReady(coord, engine)
        XCTAssertTrue(rec2)
        let sid = await coord.activeSessionID
        await engine.emitPartial(PartialTranscript(sessionID: sid, confirmedText: "Keep going", volatileText: ""))
        let gotText = await waitUntil {
            if case let .listening(confirmed, _, _, _) = await coord.currentHUD {
                return confirmed == "Keep going"
            }
            return false
        }
        XCTAssertTrue(gotText)

        await coord.handle(.otherKeyDown)
        let stillRecording = await coord.phase
        XCTAssertEqual(stillRecording, .recording)
    }

    func testFlushTimeoutWithNoTextShowsErrorNotEmpty() async throws {
        let engine = MockASREngine()
        await engine.setFinishDelayMs(600) // Exceeds 150ms warm flush deadline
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
        let rec = await waitUntilRecordingReady(coord, engine)
        XCTAssertTrue(rec)
        await coord.handle(.pttUp)

        let errored = await waitUntil { await coord.phase == .errorToast }
        XCTAssertTrue(errored)
        let hud = await coord.currentHUD
        XCTAssertEqual(hud, .error(message: "Transcription timed out"))
        XCTAssertTrue(clipboard.allWrites.isEmpty)
    }

    func testFlushTimeoutWithSalvageableTextCommitsPartial() async throws {
        let engine = MockASREngine()
        await engine.setFinishDelayMs(600)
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
        let rec = await waitUntilRecordingReady(coord, engine)
        XCTAssertTrue(rec)
        let sid = await coord.activeSessionID
        await engine.emitPartial(PartialTranscript(sessionID: sid, confirmedText: "Partial", volatileText: "text"))
        let gotPartial = await waitUntil {
            if case let .listening(c, v, _, _) = await coord.currentHUD {
                return c == "Partial" && v == "text"
            }
            return false
        }
        XCTAssertTrue(gotPartial)

        await coord.handle(.pttUp)
        let copied = await waitUntil { await coord.phase == .copiedToast }
        XCTAssertTrue(copied)
        XCTAssertEqual(clipboard.allWrites.count, 1)
        XCTAssertEqual(clipboard.allWrites.first?.0, "Partial text")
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
        let rec = await waitUntilRecordingReady(coord, engine)
        XCTAssertTrue(rec)

        // Simulate physical release without CGEventTap delivering pttUp
        poller.setPressed(false)
        let copied = await waitUntil { !clipboard.allWrites.isEmpty }
        XCTAssertTrue(copied)
        XCTAssertEqual(clipboard.allWrites.first?.0, "Recovered release")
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
        let rec = await waitUntilRecordingReady(coord, engine)
        XCTAssertTrue(rec)
        await coord.handle(.pttUp)

        let empty = await waitUntil { await coord.phase == .emptyToast }
        XCTAssertTrue(empty)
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
        let perm = await waitUntil { await coord.phase == .permissionToast }
        XCTAssertTrue(perm)
        let startCount = await audio.startCount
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
        let rec = await waitUntil { await coord.phase == .recording }
        XCTAssertTrue(rec)
        await coord.handleWillSleep()

        let sleepPhase = await coord.phase
        XCTAssertEqual(sleepPhase, .idle)
        XCTAssertTrue(clipboard.allWrites.isEmpty)
    }
}
