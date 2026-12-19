import Foundation
import os

public enum CoordinatorPhase: Equatable, Sendable {
    case idle
    case armed
    case recording
    case finalizing
    case copiedToast
    case emptyToast
    case errorToast
    case permissionToast
}

public enum HUDState: Equatable, Sendable {
    case hidden
    case waking(message: String)
    case listening(
        confirmedText: String,
        volatileText: String,
        audioLevel: Float,
        countdownSeconds: Int?
    )
    case finalizing(confirmedText: String, volatileText: String)
    case copied(message: String)
    case empty(message: String)
    case error(message: String)
    case permission(message: String)
}

public struct CoordinatorTiming: Sendable {
    public var shortcutGuardMs: UInt64
    public var lateShortcutMs: UInt64
    public var safetyCapSeconds: UInt64
    public var safetyWarningSeconds: UInt64
    public var watchdogIntervalMs: UInt64
    public var warmFlushDeadlineMs: UInt64
    public var coldFlushDeadlineMs: UInt64
    public var copiedToastMs: UInt64
    public var emptyToastMs: UInt64
    public var errorToastMs: UInt64
    public var permissionToastMs: UInt64
    public var idleUnloadSeconds: UInt64

    public init(
        shortcutGuardMs: UInt64 = KeyStreamConstants.defaultShortcutGuardMs,
        lateShortcutMs: UInt64 = KeyStreamConstants.lateShortcutMs,
        safetyCapSeconds: UInt64 = KeyStreamConstants.safetyCapSeconds,
        safetyWarningSeconds: UInt64 = KeyStreamConstants.safetyWarningSeconds,
        watchdogIntervalMs: UInt64 = KeyStreamConstants.watchdogIntervalMs,
        warmFlushDeadlineMs: UInt64 = KeyStreamConstants.warmFlushDeadlineMs,
        coldFlushDeadlineMs: UInt64 = KeyStreamConstants.coldFlushDeadlineMs,
        copiedToastMs: UInt64 = KeyStreamConstants.copiedToastMs,
        emptyToastMs: UInt64 = KeyStreamConstants.emptyToastMs,
        errorToastMs: UInt64 = KeyStreamConstants.errorToastMs,
        permissionToastMs: UInt64 = KeyStreamConstants.permissionToastMs,
        idleUnloadSeconds: UInt64 = KeyStreamConstants.defaultIdleUnloadSeconds
    ) {
        self.shortcutGuardMs = shortcutGuardMs
        self.lateShortcutMs = lateShortcutMs
        self.safetyCapSeconds = safetyCapSeconds
        self.safetyWarningSeconds = safetyWarningSeconds
        self.watchdogIntervalMs = watchdogIntervalMs
        self.warmFlushDeadlineMs = warmFlushDeadlineMs
        self.coldFlushDeadlineMs = coldFlushDeadlineMs
        self.copiedToastMs = copiedToastMs
        self.emptyToastMs = emptyToastMs
        self.errorToastMs = errorToastMs
        self.permissionToastMs = permissionToastMs
        self.idleUnloadSeconds = idleUnloadSeconds
    }
}

/// Authoritative Swift actor owning the KeyStream state machine, timers, session isolation,
/// audio ring buffer lifecycle, and clipboard emission.
public actor DictationCoordinator {
    private static let logger = Logger(subsystem: "org.postfiat.keystream", category: "DictationCoordinator")

    private let engine: any StreamingASREngine
    private let audioCapture: any AudioCapturing
    private let clipboard: any ClipboardWriting
    private let permissions: any PermissionsChecking
    private let keyStatePoller: any KeyStatePolling
    public nonisolated let history: SessionHistory
    public nonisolated let ringBuffer: LockedPCMRingBuffer

    private var settings: KeyStreamSettings
    private var timing: CoordinatorTiming

    public private(set) var phase: CoordinatorPhase = .idle
    public private(set) var activeSessionID: UInt64 = 0
    public private(set) var currentHUD: HUDState = .hidden

    private var confirmedText: String = ""
    private var volatileText: String = ""
    private var latestAudioLevel: Float = 0
    private var hasReceivedAnyText: Bool = false
    private var recordingStartedAt: ContinuousClock.Instant?
    private var sessionWasColdWake: Bool = false
    private var countdownRemaining: Int?

    private var guardTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var safetyTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var idleUnloadTask: Task<Void, Never>?
    private var transcriptTask: Task<Void, Never>?
    private var startupTask: Task<Void, Never>?
    private var finalizeTask: Task<Void, Never>?

    private let hudContinuation: AsyncStream<HUDState>.Continuation
    public nonisolated(unsafe) let hudStates: AsyncStream<HUDState>

    private let onHistoryChanged: (@Sendable () -> Void)?

    public init(
        engine: any StreamingASREngine,
        audioCapture: any AudioCapturing,
        clipboard: any ClipboardWriting,
        permissions: any PermissionsChecking,
        keyStatePoller: any KeyStatePolling,
        history: SessionHistory = SessionHistory(),
        ringBuffer: LockedPCMRingBuffer = LockedPCMRingBuffer(),
        settings: KeyStreamSettings = KeyStreamSettings(),
        timing: CoordinatorTiming? = nil,
        onHistoryChanged: (@Sendable () -> Void)? = nil
    ) {
        self.engine = engine
        self.audioCapture = audioCapture
        self.clipboard = clipboard
        self.permissions = permissions
        self.keyStatePoller = keyStatePoller
        self.history = history
        self.ringBuffer = ringBuffer
        self.settings = settings
        self.timing = timing ?? CoordinatorTiming(
            shortcutGuardMs: settings.shortcutGuardMs,
            idleUnloadSeconds: settings.idleUnload.rawValue
        )
        self.onHistoryChanged = onHistoryChanged

        var cont: AsyncStream<HUDState>.Continuation!
        self.hudStates = AsyncStream<HUDState>(bufferingPolicy: .bufferingNewest(64)) { c in
            cont = c
        }
        self.hudContinuation = cont
    }

    deinit {
        hudContinuation.finish()
    }

    public func updateSettings(_ newSettings: KeyStreamSettings) async {
        self.settings = newSettings
        self.timing.shortcutGuardMs = newSettings.shortcutGuardMs
        self.timing.idleUnloadSeconds = newSettings.idleUnload.rawValue
        await audioCapture.updatePreference(newSettings.micPreference)
        if phase == .idle {
            scheduleIdleUnloadTimer()
        }
    }

    /// Explicit user click on a Menu Bar history entry — the only clipboard write path outside Finalizing -> CopiedToast.
    public func copyHistoryEntry(id: UUID) async -> Bool {
        let entries = await history.allEntries()
        guard let entry = entries.first(where: { $0.id == id }) else { return false }
        clipboard.write(entry.text, options: clipboardOptions())
        return true
    }

    public func handleMemoryPressure() async {
        guard phase == .idle else { return }
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        await engine.unload()
    }

    public func handleWillSleep() async {
        switch phase {
        case .armed:
            cancelGuardAndWatchdog()
            transitionToIdle(wipeBuffer: false)
            await audioCapture.handleWillSleep()
        case .recording:
            await cancelActiveSession(sessionID: activeSessionID, showHUD: false)
            await audioCapture.handleWillSleep()
        case .finalizing:
            await cancelActiveSession(sessionID: activeSessionID, showHUD: false)
            await audioCapture.handleWillSleep()
        default:
            await audioCapture.handleWillSleep()
        }
    }

    public func handleDidWake() async {
        await audioCapture.handleDidWake()
    }

    public func shutdown() async {
        cancelAllTasks()
        await audioCapture.stopCapture()
        await engine.cancelSession(id: activeSessionID)
        await engine.unload()
        ringBuffer.wipe()
        await history.clear()
        setHUD(.hidden)
        phase = .idle
    }

    // MARK: - Authoritative Input Event Entry Point (Strict FIFO)

    public func handle(_ event: InputEvent) async {
        switch (phase, event) {
        // Idle & Toast states -> pttDown arms a fresh session
        case (.idle, .pttDown),
             (.copiedToast, .pttDown),
             (.emptyToast, .pttDown),
             (.errorToast, .pttDown),
             (.permissionToast, .pttDown):
            armNewSession()

        // Idle & Toast states -> pttUp ignored (e.g., release after 600s cap or cancel)
        case (.idle, .pttUp),
             (.copiedToast, .pttUp),
             (.emptyToast, .pttUp),
             (.errorToast, .pttUp),
             (.permissionToast, .pttUp):
            break

        // Armed -> any early release, combo key, extra modifier, escape, or mouse click aborts silently
        case (.armed, .pttUp),
             (.armed, .escDown),
             (.armed, .otherKeyDown),
             (.armed, .otherModifierDown),
             (.armed, .mouseDown):
            cancelGuardAndWatchdog()
            transitionToIdle(wipeBuffer: false)

        // Recording -> Escape always cancels cleanly
        case (.recording, .escDown):
            await cancelActiveSession(sessionID: activeSessionID, showHUD: false)

        // Recording -> late shortcut or modifier-click before speech starts cancels silently
        case (.recording, .otherKeyDown),
             (.recording, .otherModifierDown),
             (.recording, .mouseDown):
            if shouldTreatAsLateShortcut() {
                await cancelActiveSession(sessionID: activeSessionID, showHUD: false)
            }
            // Otherwise ignore stray keypress/click so active dictation is preserved.

        // Recording -> normal release moves into Finalizing (retaining PCM ring buffer until drain completes)
        case (.recording, .pttUp):
            await beginFinalizing(sessionID: activeSessionID)

        // Finalizing -> ignore pttDown until flush settles; other events are no-ops
        case (.finalizing, _):
            break

        default:
            break
        }
    }

    // MARK: - Arming & Guard

    private func armNewSession() {
        toastTask?.cancel()
        toastTask = nil
        cancelGuardAndWatchdog()

        activeSessionID &+= 1
        let sid = activeSessionID
        phase = .armed
        setHUD(.hidden)

        // Invariant 2: Do NOT start AVAudioEngine or warm up model during Armed.
        let guardNs = timing.shortcutGuardMs * 1_000_000
        guardTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: guardNs)
            guard !Task.isCancelled else { return }
            await self?.onGuardElapsed(sessionID: sid)
        }

        startWatchdog(sessionID: sid)
    }

    private func onGuardElapsed(sessionID: UInt64) async {
        guard sessionID == activeSessionID, phase == .armed else { return }
        guardTask = nil

        let perm = permissions.snapshot()
        if !perm.microphoneGranted {
            cancelGuardAndWatchdog()
            showToast(
                phase: .permissionToast,
                hud: .permission(message: "Microphone access required — open Menu Bar"),
                durationMs: timing.permissionToastMs,
                sessionID: sessionID
            )
            return
        }

        let installed = await engine.isModelInstalled
        if !installed {
            cancelGuardAndWatchdog()
            showToast(
                phase: .permissionToast,
                hud: .permission(message: "Download speech model in Menu Bar"),
                durationMs: timing.permissionToastMs,
                sessionID: sessionID
            )
            return
        }

        // Transition Armed -> Recording
        idleUnloadTask?.cancel()
        idleUnloadTask = nil

        phase = .recording
        confirmedText = ""
        volatileText = ""
        latestAudioLevel = 0
        hasReceivedAnyText = false
        countdownRemaining = nil
        recordingStartedAt = ContinuousClock.now
        ringBuffer.wipe()

        let alreadyLoaded = await engine.isLoaded
        sessionWasColdWake = !alreadyLoaded
        let settling = await audioCapture.isSettlingAfterWake

        if settling {
            setHUD(.waking(message: "Waking audio…"))
        } else if !alreadyLoaded {
            setHUD(.waking(message: "Waking local engine…"))
        } else {
            setHUD(.listening(confirmedText: "", volatileText: "", audioLevel: 0, countdownSeconds: nil))
        }

        startSafetyTimer(sessionID: sessionID)

        // Start audio capture immediately so audio buffers in ringBuffer even if model is cold-loading.
        startupTask = Task { [weak self] in
            await self?.runRecordingPipeline(sessionID: sessionID, needsWarmUp: !alreadyLoaded)
        }
    }

    private func runRecordingPipeline(sessionID: UInt64, needsWarmUp: Bool) async {
        guard sessionID == activeSessionID, phase == .recording || phase == .finalizing else { return }

        if phase == .recording {
            do {
                try await audioCapture.startCapture(into: ringBuffer) { [weak self] audioEvent in
                    Task { [weak self] in
                        await self?.handleAudioEvent(audioEvent, sessionID: sessionID)
                    }
                }
            } catch {
                guard sessionID == activeSessionID, phase == .recording else { return }
                await failSession(sessionID: sessionID, message: "Microphone unavailable")
                return
            }

            if sessionID != activeSessionID || phase != .recording {
                await audioCapture.stopCapture()
            }
        }

        // Allow engine warm-up & session creation to complete even if user already released into Finalizing,
        // so audio buffered in ringBuffer drains cleanly before finishSession().
        guard sessionID == activeSessionID, phase == .recording || phase == .finalizing else {
            return
        }

        do {
            if needsWarmUp {
                try await engine.warmUp()
            }
            guard sessionID == activeSessionID, phase == .recording || phase == .finalizing else { return }

            let stream = try await engine.beginSession(id: sessionID, ringBuffer: ringBuffer)
            guard sessionID == activeSessionID, phase == .recording || phase == .finalizing else {
                await engine.cancelSession(id: sessionID)
                return
            }

            if phase == .recording, case .waking = currentHUD {
                setHUD(.listening(
                    confirmedText: confirmedText,
                    volatileText: volatileText,
                    audioLevel: latestAudioLevel,
                    countdownSeconds: countdownRemaining
                ))
            }

            // Drain any PCM frames buffered while the model was warming up.
            await engine.notifyAudioAvailable(sessionID: sessionID)

            transcriptTask = Task { [weak self] in
                for await partial in stream {
                    await self?.handlePartialTranscript(partial)
                }
            }
        } catch {
            guard sessionID == activeSessionID, phase == .recording || phase == .finalizing else { return }
            await failSession(sessionID: sessionID, message: "Speech engine error — reset")
        }
    }

    // MARK: - Live Audio & Transcript Handlers

    private func handleAudioEvent(_ event: AudioCaptureEvent, sessionID: UInt64) async {
        guard sessionID == activeSessionID, phase == .recording else { return }
        switch event {
        case let .levelUpdate(level):
            latestAudioLevel = level
            if case .listening = currentHUD {
                setHUD(.listening(
                    confirmedText: confirmedText,
                    volatileText: volatileText,
                    audioLevel: latestAudioLevel,
                    countdownSeconds: countdownRemaining
                ))
            }
        case .audioFramesAppended:
            await engine.notifyAudioAvailable(sessionID: sessionID)
        case .zeroSignalDetected:
            await failSession(sessionID: sessionID, message: "No microphone signal")
        case .deviceDisconnected:
            await failSession(sessionID: sessionID, message: "Microphone disconnected — switched to fallback")
        case let .engineFailure(msg):
            await failSession(sessionID: sessionID, message: msg)
        }
    }

    private func handlePartialTranscript(_ partial: PartialTranscript) {
        guard partial.sessionID == activeSessionID,
              phase == .recording || phase == .finalizing else {
            return
        }
        confirmedText = partial.confirmedText
        volatileText = partial.volatileText
        if partial.hasAnyText {
            hasReceivedAnyText = true
        }
        if phase == .recording {
            setHUD(.listening(
                confirmedText: confirmedText,
                volatileText: volatileText,
                audioLevel: latestAudioLevel,
                countdownSeconds: countdownRemaining
            ))
        } else if phase == .finalizing {
            setHUD(.finalizing(confirmedText: confirmedText, volatileText: volatileText))
        }
    }

    // MARK: - Finalizing, Cancellation, and Failure

    private func beginFinalizing(sessionID: UInt64) async {
        guard sessionID == activeSessionID, phase == .recording else { return }
        cancelGuardAndWatchdog()
        safetyTask?.cancel()
        safetyTask = nil

        phase = .finalizing
        setHUD(.finalizing(confirmedText: confirmedText, volatileText: volatileText))

        // Invariant 5: Stop mic immediately, but retain ringBuffer until Finalizing finishes draining.
        await audioCapture.stopCapture()

        let deadlineMs = sessionWasColdWake ? timing.coldFlushDeadlineMs : timing.warmFlushDeadlineMs
        let startup = startupTask

        finalizeTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.awaitFinalizationWithDeadline(
                sessionID: sessionID,
                startup: startup,
                deadlineMs: deadlineMs
            )
            await self.completeFinalization(sessionID: sessionID, outcome: outcome)
        }
    }

    private enum FinalizeOutcome: Sendable {
        case completed(String)
        case timedOut
        case failed(String)
    }

    private func awaitFinalizationWithDeadline(
        sessionID: UInt64,
        startup: Task<Void, Never>?,
        deadlineMs: UInt64
    ) async -> FinalizeOutcome {
        await withTaskGroup(of: FinalizeOutcome.self) { group in
            group.addTask {
                if let startup {
                    await startup.value
                }
                do {
                    await self.engine.notifyAudioAvailable(sessionID: sessionID)
                    let finalText = try await self.engine.finishSession(id: sessionID)
                    return .completed(finalText)
                } catch {
                    return .failed(error.localizedDescription)
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: deadlineMs * 1_000_000)
                return .timedOut
            }
            let first = await group.next() ?? .timedOut
            group.cancelAll()
            return first
        }
    }

    private func completeFinalization(sessionID: UInt64, outcome: FinalizeOutcome) async {
        guard sessionID == activeSessionID, phase == .finalizing else { return }

        transcriptTask?.cancel()
        transcriptTask = nil
        startupTask?.cancel()
        startupTask = nil
        finalizeTask = nil

        // Salvageable text = normalized combination of confirmed + volatile text already received.
        let salvageable = TextNormalizer.normalize(segments: [confirmedText, volatileText])

        // Wipe PCM buffer unconditionally now that draining is complete (Invariant 5).
        ringBuffer.wipe()

        switch outcome {
        case let .completed(rawFinal):
            let normalized = TextNormalizer.normalize(rawFinal)
            let chosen = normalized.isEmpty ? salvageable : normalized
            if chosen.isEmpty {
                showToast(
                    phase: .emptyToast,
                    hud: .empty(message: "No speech detected"),
                    durationMs: timing.emptyToastMs,
                    sessionID: sessionID
                )
            } else {
                await commitToClipboard(chosen, partial: false, sessionID: sessionID)
            }

        case .timedOut:
            Self.logger.warning("flush_timeout for session=\(sessionID, privacy: .public)")
            await engine.cancelSession(id: sessionID)
            if !salvageable.isEmpty {
                await commitToClipboard(salvageable, partial: true, sessionID: sessionID)
            } else {
                showToast(
                    phase: .errorToast,
                    hud: .error(message: "Transcription timed out"),
                    durationMs: timing.errorToastMs,
                    sessionID: sessionID
                )
            }

        case .failed:
            await engine.cancelSession(id: sessionID)
            if !salvageable.isEmpty {
                await commitToClipboard(salvageable, partial: true, sessionID: sessionID)
            } else {
                showToast(
                    phase: .errorToast,
                    hud: .error(message: "Speech engine error — reset"),
                    durationMs: timing.errorToastMs,
                    sessionID: sessionID
                )
            }
        }

        scheduleIdleUnloadTimer()
    }

    private func commitToClipboard(_ normalizedText: String, partial: Bool, sessionID: UInt64) async {
        clipboard.write(normalizedText, options: clipboardOptions())
        await history.append(normalizedText)
        onHistoryChanged?()

        let pill = TextNormalizer.copiedPillText(for: normalizedText, partial: partial)
        showToast(
            phase: .copiedToast,
            hud: .copied(message: pill),
            durationMs: timing.copiedToastMs,
            sessionID: sessionID
        )
    }

    private func cancelActiveSession(sessionID: UInt64, showHUD: Bool) async {
        guard sessionID == activeSessionID else { return }
        cancelGuardAndWatchdog()
        safetyTask?.cancel()
        safetyTask = nil
        startupTask?.cancel()
        startupTask = nil
        transcriptTask?.cancel()
        transcriptTask = nil
        finalizeTask?.cancel()
        finalizeTask = nil

        await audioCapture.stopCapture()
        await engine.cancelSession(id: sessionID)
        ringBuffer.wipe()

        if !showHUD {
            transitionToIdle(wipeBuffer: false)
        }
        scheduleIdleUnloadTimer()
    }

    private func failSession(sessionID: UInt64, message: String) async {
        guard sessionID == activeSessionID else { return }
        cancelGuardAndWatchdog()
        safetyTask?.cancel()
        safetyTask = nil
        startupTask?.cancel()
        startupTask = nil
        transcriptTask?.cancel()
        transcriptTask = nil
        finalizeTask?.cancel()
        finalizeTask = nil

        await audioCapture.stopCapture()
        await engine.cancelSession(id: sessionID)
        ringBuffer.wipe()

        showToast(
            phase: .errorToast,
            hud: .error(message: message),
            durationMs: timing.errorToastMs,
            sessionID: sessionID
        )
        scheduleIdleUnloadTimer()
    }

    // MARK: - Helpers & Timers

    private func shouldTreatAsLateShortcut() -> Bool {
        guard !hasReceivedAnyText, let started = recordingStartedAt else {
            return false
        }
        let elapsed = ContinuousClock.now - started
        let limit = Duration.milliseconds(Int64(timing.lateShortcutMs))
        return elapsed <= limit
    }

    private func startWatchdog(sessionID: UInt64) {
        watchdogTask?.cancel()
        let intervalNs = timing.watchdogIntervalMs * 1_000_000
        let binding = settings.pttKey
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: intervalNs)
                guard !Task.isCancelled, let self else { return }
                let stillPressed = self.keyStatePoller.isPhysicallyPressed(binding)
                if !stillPressed {
                    await self.onWatchdogDetectedRelease(sessionID: sessionID)
                    return
                }
            }
        }
    }

    private func onWatchdogDetectedRelease(sessionID: UInt64) async {
        guard sessionID == activeSessionID else { return }
        if phase == .armed {
            cancelGuardAndWatchdog()
            transitionToIdle(wipeBuffer: false)
        } else if phase == .recording {
            Self.logger.info("Watchdog recovered missed key-up for session=\(sessionID, privacy: .public).")
            await beginFinalizing(sessionID: sessionID)
        }
    }

    private func startSafetyTimer(sessionID: UInt64) {
        safetyTask?.cancel()
        let warnAt = timing.safetyWarningSeconds
        let capAt = timing.safetyCapSeconds
        safetyTask = Task { [weak self] in
            if warnAt < capAt {
                try? await Task.sleep(nanoseconds: warnAt * 1_000_000_000)
                guard !Task.isCancelled else { return }
                for remaining in stride(from: Int(capAt - warnAt), through: 1, by: -1) {
                    await self?.updateCountdown(remaining, sessionID: sessionID)
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard !Task.isCancelled else { return }
                }
            } else {
                try? await Task.sleep(nanoseconds: capAt * 1_000_000_000)
                guard !Task.isCancelled else { return }
            }
            await self?.onSafetyCapElapsed(sessionID: sessionID)
        }
    }

    private func updateCountdown(_ seconds: Int, sessionID: UInt64) {
        guard sessionID == activeSessionID, phase == .recording else { return }
        countdownRemaining = seconds
        if case .listening = currentHUD {
            setHUD(.listening(
                confirmedText: confirmedText,
                volatileText: volatileText,
                audioLevel: latestAudioLevel,
                countdownSeconds: seconds
            ))
        }
    }

    private func onSafetyCapElapsed(sessionID: UInt64) async {
        guard sessionID == activeSessionID, phase == .recording else { return }
        await beginFinalizing(sessionID: sessionID)
    }

    private func showToast(
        phase newPhase: CoordinatorPhase,
        hud: HUDState,
        durationMs: UInt64,
        sessionID: UInt64
    ) {
        toastTask?.cancel()
        phase = newPhase
        setHUD(hud)
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: durationMs * 1_000_000)
            guard !Task.isCancelled else { return }
            await self?.dismissToastIfCurrent(sessionID: sessionID)
        }
    }

    private func dismissToastIfCurrent(sessionID: UInt64) {
        guard sessionID == activeSessionID else { return }
        switch phase {
        case .copiedToast, .emptyToast, .errorToast, .permissionToast:
            transitionToIdle(wipeBuffer: false)
        default:
            break
        }
    }

    private func transitionToIdle(wipeBuffer: Bool) {
        if wipeBuffer {
            ringBuffer.wipe()
        }
        phase = .idle
        confirmedText = ""
        volatileText = ""
        latestAudioLevel = 0
        hasReceivedAnyText = false
        countdownRemaining = nil
        recordingStartedAt = nil
        setHUD(.hidden)
    }

    private func scheduleIdleUnloadTimer() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        guard timing.idleUnloadSeconds > 0 else { return }
        let delayNs = timing.idleUnloadSeconds * 1_000_000_000
        let sid = activeSessionID
        idleUnloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled else { return }
            await self?.unloadEngineIfStillIdle(sinceSessionID: sid)
        }
    }

    private func unloadEngineIfStillIdle(sinceSessionID: UInt64) async {
        guard phase == .idle, activeSessionID == sinceSessionID else { return }
        await engine.unload()
    }

    private func cancelGuardAndWatchdog() {
        guardTask?.cancel()
        guardTask = nil
        watchdogTask?.cancel()
        watchdogTask = nil
    }

    private func cancelAllTasks() {
        cancelGuardAndWatchdog()
        safetyTask?.cancel()
        safetyTask = nil
        toastTask?.cancel()
        toastTask = nil
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        transcriptTask?.cancel()
        transcriptTask = nil
        startupTask?.cancel()
        startupTask = nil
        finalizeTask?.cancel()
        finalizeTask = nil
    }

    private func clipboardOptions() -> ClipboardWriteOptions {
        ClipboardWriteOptions(
            localOnly: settings.localClipboardOnly,
            concealed: settings.concealFromClipboardManagers
        )
    }

    private func setHUD(_ state: HUDState) {
        currentHUD = state
        hudContinuation.yield(state)
    }
}
