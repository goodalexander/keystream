import Foundation
#if canImport(AVFoundation)
import AVFoundation
#endif
#if canImport(IOKit)
import IOKit.hid
#endif
#if canImport(Carbon)
import Carbon.HIToolbox
#endif
#if canImport(AppKit)
import AppKit
#endif

public struct PermissionSnapshot: Equatable, Sendable {
    public let microphoneGranted: Bool
    public let inputMonitoringGranted: Bool
    public let secureInputActive: Bool

    public init(
        microphoneGranted: Bool,
        inputMonitoringGranted: Bool,
        secureInputActive: Bool = false
    ) {
        self.microphoneGranted = microphoneGranted
        self.inputMonitoringGranted = inputMonitoringGranted
        self.secureInputActive = secureInputActive
    }
}

public protocol PermissionsChecking: Sendable {
    func snapshot() -> PermissionSnapshot
    func requestMicrophone() async -> Bool
    func requestInputMonitoring() -> Bool
    func isSecureEventInputEnabled() -> Bool
}

public final class MacPermissionsService: PermissionsChecking, @unchecked Sendable {
    public init() {}

    public func snapshot() -> PermissionSnapshot {
        PermissionSnapshot(
            microphoneGranted: microphoneAuthorized(),
            inputMonitoringGranted: inputMonitoringAuthorized(),
            secureInputActive: isSecureEventInputEnabled()
        )
    }

    public func microphoneAuthorized() -> Bool {
        #if canImport(AVFoundation)
        return AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        #else
        return false
        #endif
    }

    public func requestMicrophone() async -> Bool {
        #if canImport(AVFoundation)
        return await AVCaptureDevice.requestAccess(for: .audio)
        #else
        return false
        #endif
    }

    public func inputMonitoringAuthorized() -> Bool {
        #if canImport(IOKit)
        return IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        #else
        return false
        #endif
    }

    @discardableResult
    public func requestInputMonitoring() -> Bool {
        #if canImport(IOKit)
        return IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        #else
        return false
        #endif
    }

    public func isSecureEventInputEnabled() -> Bool {
        #if canImport(Carbon)
        return IsSecureEventInputEnabled()
        #else
        return false
        #endif
    }

    public static func openMicrophoneSettings() {
        #if canImport(AppKit)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }

    public static func openInputMonitoringSettings() {
        #if canImport(AppKit)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }

    public static func openKeyboardSettings() {
        #if canImport(AppKit)
        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }
}
