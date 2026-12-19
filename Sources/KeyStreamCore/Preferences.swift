import Foundation

public enum PTTKeyBinding: String, CaseIterable, Codable, Sendable, Identifiable {
    case rightControl
    case rightOption
    case rightCommand
    case fnGlobe

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .rightControl: return "Right Control (⌃)"
        case .rightOption: return "Right Option (⌥)"
        case .rightCommand: return "Right Command (⌘)"
        case .fnGlobe: return "Fn / Globe (🌐)"
        }
    }

    public var shortSymbol: String {
        switch self {
        case .rightControl: return "Right ⌃"
        case .rightOption: return "Right ⌥"
        case .rightCommand: return "Right ⌘"
        case .fnGlobe: return "Fn/🌐"
        }
    }

    public var keyCode: UInt16 {
        switch self {
        case .rightControl: return KeyStreamConstants.rightControlKeyCode
        case .rightOption: return KeyStreamConstants.rightOptionKeyCode
        case .rightCommand: return KeyStreamConstants.rightCommandKeyCode
        case .fnGlobe: return KeyStreamConstants.functionKeyCode
        }
    }

    /// Device-dependent modifier mask bit uniquely identifying this physical modifier key.
    public var deviceFlagMask: UInt64 {
        switch self {
        case .rightControl: return KeyStreamConstants.nxDeviceRCtrlMask
        case .rightOption: return KeyStreamConstants.nxDeviceRAltMask
        case .rightCommand: return KeyStreamConstants.nxDeviceRCmdMask
        case .fnGlobe: return KeyStreamConstants.nxSecondaryFnMask
        }
    }

    /// Standard device-independent modifier mask corresponding to this key (excluding Fn).
    public var genericModifierMask: UInt64 {
        switch self {
        case .rightControl: return 0x0004_0000 // CGEventFlags.maskControl
        case .rightOption: return 0x0008_0000  // CGEventFlags.maskAlternate
        case .rightCommand: return 0x0010_0000 // CGEventFlags.maskCommand
        case .fnGlobe: return KeyStreamConstants.nxSecondaryFnMask
        }
    }

    /// Maps a physical keyCode pressed during interactive binding to a supported binding.
    public static func from(keyCode: UInt16) -> PTTKeyBinding? {
        switch keyCode {
        case KeyStreamConstants.rightControlKeyCode: return .rightControl
        case KeyStreamConstants.rightOptionKeyCode: return .rightOption
        case KeyStreamConstants.rightCommandKeyCode: return .rightCommand
        case KeyStreamConstants.functionKeyCode: return .fnGlobe
        default: return nil
        }
    }
}

public enum MicPreference: Codable, Equatable, Sendable {
    case builtInWhenBluetoothOutput
    case systemDefault
    case deviceUID(String, name: String)

    public var displayName: String {
        switch self {
        case .builtInWhenBluetoothOutput:
            return "Built-In Mic When Bluetooth Active (Default)"
        case .systemDefault:
            return "System Default"
        case let .deviceUID(_, name):
            return name
        }
    }
}

public enum IdleUnloadOption: UInt64, CaseIterable, Codable, Sendable, Identifiable {
    case twoMinutes = 120
    case fiveMinutes = 300
    case fifteenMinutes = 900
    case never = 0

    public var id: UInt64 { rawValue }

    public var displayName: String {
        switch self {
        case .twoMinutes: return "2 minutes"
        case .fiveMinutes: return "5 minutes (Default)"
        case .fifteenMinutes: return "15 minutes"
        case .never: return "Never"
        }
    }
}

public struct KeyStreamSettings: Codable, Equatable, Sendable {
    public var pttKey: PTTKeyBinding
    public var shortcutGuardMs: UInt64
    public var micPreference: MicPreference
    public var localClipboardOnly: Bool
    public var concealFromClipboardManagers: Bool
    public var idleUnload: IdleUnloadOption
    public var hasCompletedOnboarding: Bool

    public init(
        pttKey: PTTKeyBinding = .rightControl,
        shortcutGuardMs: UInt64 = KeyStreamConstants.defaultShortcutGuardMs,
        micPreference: MicPreference = .builtInWhenBluetoothOutput,
        localClipboardOnly: Bool = true,
        concealFromClipboardManagers: Bool = false,
        idleUnload: IdleUnloadOption = .fiveMinutes,
        hasCompletedOnboarding: Bool = false
    ) {
        self.pttKey = pttKey
        self.shortcutGuardMs = min(
            max(shortcutGuardMs, KeyStreamConstants.minShortcutGuardMs),
            KeyStreamConstants.maxShortcutGuardMs
        )
        self.micPreference = micPreference
        self.localClipboardOnly = localClipboardOnly
        self.concealFromClipboardManagers = concealFromClipboardManagers
        self.idleUnload = idleUnload
        self.hasCompletedOnboarding = hasCompletedOnboarding
    }
}

public final class PreferencesStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private let key = "org.postfiat.keystream.settings.v1"
    private let lock = NSLock()

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> KeyStreamSettings {
        lock.lock()
        defer { lock.unlock() }
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(KeyStreamSettings.self, from: data) else {
            return KeyStreamSettings()
        }
        return decoded
    }

    public func save(_ settings: KeyStreamSettings) {
        lock.lock()
        defer { lock.unlock() }
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: key)
        }
    }
}
