import Foundation
import os
#if canImport(CoreGraphics)
import CoreGraphics
#endif

public enum InputEvent: Equatable, Sendable {
    case pttDown
    case pttUp
    case escDown
    case otherKeyDown
    case otherModifierDown
    case mouseDown
}

/// Pure, unit-testable classifier for CGEvent flagsChanged / keyDown / mouseDown events.
public enum HotkeyClassifier: Sendable {
    /// Device-independent modifier flags indicating non-PTT modifiers (Shift, Control, Option, Command, Fn).
    private static let shiftMask: UInt64 = 0x0002_0000
    private static let controlMask: UInt64 = 0x0004_0000
    private static let optionMask: UInt64 = 0x0008_0000
    private static let commandMask: UInt64 = 0x0010_0000
    private static let fnMask: UInt64 = KeyStreamConstants.nxSecondaryFnMask

    public static func isPTTPressed(flagsRawValue: UInt64, binding: PTTKeyBinding) -> Bool {
        (flagsRawValue & binding.deviceFlagMask) != 0
    }

    /// Returns true if any modifier *other* than the bound physical PTT key is currently held.
    public static func hasOtherModifiers(flagsRawValue: UInt64, binding: PTTKeyBinding) -> Bool {
        let allRelevant: UInt64 = shiftMask | controlMask | optionMask | commandMask | fnMask
        let activeGeneric = flagsRawValue & allRelevant

        // Check if any generic modifier outside the bound key's group is down.
        let otherGeneric = activeGeneric & ~binding.genericModifierMask
        if otherGeneric != 0 {
            return true
        }

        // Also check the opposite-side key of the SAME modifier group (e.g., Left Ctrl while Right Ctrl is bound).
        switch binding {
        case .rightControl:
            return (flagsRawValue & KeyStreamConstants.nxDeviceLCtrlMask) != 0
        case .rightOption:
            return (flagsRawValue & KeyStreamConstants.nxDeviceLAltMask) != 0
        case .rightCommand:
            return (flagsRawValue & KeyStreamConstants.nxDeviceLCmdMask) != 0
        case .fnGlobe:
            return false
        }
    }

    public static func classifyFlagsChanged(
        keyCode: UInt16,
        flagsRawValue: UInt64,
        binding: PTTKeyBinding,
        wasPTTDown: Bool
    ) -> (event: InputEvent?, isPTTDown: Bool) {
        let pttNowDown = isPTTPressed(flagsRawValue: flagsRawValue, binding: binding)
        let otherModDown = hasOtherModifiers(flagsRawValue: flagsRawValue, binding: binding)

        if !wasPTTDown && pttNowDown {
            // Only arm if the physical keyCode matches our binding AND no other modifier is active.
            if keyCode == binding.keyCode && !otherModDown {
                return (.pttDown, true)
            }
            return (nil, false)
        }

        if wasPTTDown && !pttNowDown {
            return (.pttUp, false)
        }

        if wasPTTDown && pttNowDown && otherModDown {
            return (.otherModifierDown, true)
        }

        return (nil, wasPTTDown)
    }

    public static func classifyKeyDown(keyCode: UInt16) -> InputEvent {
        if keyCode == KeyStreamConstants.escapeKeyCode {
            return .escDown
        }
        return .otherKeyDown
    }
}

public protocol KeyStatePolling: Sendable {
    func isPhysicallyPressed(_ binding: PTTKeyBinding) -> Bool
}

public final class MacKeyStatePoller: KeyStatePolling, @unchecked Sendable {
    public init() {}

    public func isPhysicallyPressed(_ binding: PTTKeyBinding) -> Bool {
        #if canImport(CoreGraphics)
        let flags = CGEventSource.flagsState(.combinedSessionState).rawValue
        if HotkeyClassifier.isPTTPressed(flagsRawValue: flags, binding: binding) {
            return true
        }
        return CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(binding.keyCode))
        #else
        return false
        #endif
    }
}

#if canImport(CoreGraphics)
/// Listen-only CGEventTap with strict FIFO AsyncStream delivery and automatic tap-disable recovery.
/// Requires only Input Monitoring permission — never requests Accessibility.
public final class HotkeyMonitor: @unchecked Sendable {
    private static let logger = Logger(subsystem: "org.postfiat.keystream", category: "HotkeyMonitor")

    private struct TapState {
        var binding: PTTKeyBinding
        var isPTTDown: Bool = false
        var captureModeHandler: (@Sendable (PTTKeyBinding) -> Void)?
        var tapTimeoutRecoveries: Int = 0
    }

    private let stateLock: OSAllocatedUnfairLock<TapState>
    private let continuation: AsyncStream<InputEvent>.Continuation
    public let events: AsyncStream<InputEvent>

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?

    public init(binding: PTTKeyBinding) {
        self.stateLock = OSAllocatedUnfairLock(initialState: TapState(binding: binding))
        var cont: AsyncStream<InputEvent>.Continuation!
        self.events = AsyncStream<InputEvent>(bufferingPolicy: .bufferingNewest(256)) { c in
            cont = c
        }
        self.continuation = cont
    }

    deinit {
        stop()
        continuation.finish()
    }

    public func updateBinding(_ binding: PTTKeyBinding) {
        stateLock.withLock {
            $0.binding = binding
            $0.isPTTDown = false
        }
    }

    public func setOneShotCaptureHandler(_ handler: (@Sendable (PTTKeyBinding) -> Void)?) {
        stateLock.withLock { $0.captureModeHandler = handler }
    }

    /// Starts the listen-only event tap on a dedicated high-priority run loop thread.
    /// Returns false if Input Monitoring permission has not been granted.
    @discardableResult
    public func start() -> Bool {
        guard eventTap == nil else { return true }

        // Note: tapDisabledByTimeout and tapDisabledByUserInput are unmaskable and delivered automatically.
        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
                monitor.handleTapEvent(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: refcon
        ) else {
            Self.logger.error("Failed to create listen-only CGEventTap (Input Monitoring likely missing).")
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        self.eventTap = tap
        self.runLoopSource = source

        let readySem = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            guard let self, let source = self.runLoopSource, let activeTap = self.eventTap else {
                readySem.signal()
                return
            }
            let rl = CFRunLoopGetCurrent()
            self.tapRunLoop = rl
            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: activeTap, enable: true)
            readySem.signal()
            CFRunLoopRun()
        }
        thread.name = "org.postfiat.keystream.eventtap"
        thread.qualityOfService = .userInteractive
        self.tapThread = thread
        thread.start()
        readySem.wait()
        return true
    }

    public func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let rl = tapRunLoop {
            if let source = runLoopSource {
                CFRunLoopRemoveSource(rl, source, .commonModes)
            }
            CFRunLoopStop(rl)
        }
        eventTap = nil
        runLoopSource = nil
        tapRunLoop = nil
        tapThread = nil
    }

    /// Executes strictly within < 0.5 ms on the event-tap thread — zero blocking I/O.
    private func handleTapEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            let count = stateLock.withLock { state -> Int in
                state.tapTimeoutRecoveries += 1
                return state.tapTimeoutRecoveries
            }
            Self.logger.warning("CGEventTap disabled by system; re-enabled immediately (recoveries=\(count, privacy: .public)).")
            return
        }

        switch type {
        case .flagsChanged:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags.rawValue

            // Interactive 1-press key binding mode in Onboarding / Settings.
            let captureHandler: (@Sendable (PTTKeyBinding) -> Void)? = stateLock.withLock { state in
                guard let handler = state.captureModeHandler,
                      let candidate = PTTKeyBinding.from(keyCode: keyCode),
                      HotkeyClassifier.isPTTPressed(flagsRawValue: flags, binding: candidate) else {
                    return nil
                }
                state.captureModeHandler = nil
                state.binding = candidate
                state.isPTTDown = false
                return handler
            }
            if let captureHandler, let bound = PTTKeyBinding.from(keyCode: keyCode) {
                DispatchQueue.main.async { captureHandler(bound) }
                return
            }

            let emitted: InputEvent? = stateLock.withLock { state in
                let result = HotkeyClassifier.classifyFlagsChanged(
                    keyCode: keyCode,
                    flagsRawValue: flags,
                    binding: state.binding,
                    wasPTTDown: state.isPTTDown
                )
                state.isPTTDown = result.isPTTDown
                return result.event
            }
            if let emitted {
                continuation.yield(emitted)
            }

        case .keyDown:
            let isDown = stateLock.withLock { $0.isPTTDown }
            guard isDown else { return }
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            continuation.yield(HotkeyClassifier.classifyKeyDown(keyCode: keyCode))

        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            let isDown = stateLock.withLock { $0.isPTTDown }
            guard isDown else { return }
            continuation.yield(.mouseDown)

        default:
            break
        }
    }
}
#endif
