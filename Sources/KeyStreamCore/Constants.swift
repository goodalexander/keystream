import Foundation

/// Single authoritative source for KeyStream operational constants and timings.
public enum KeyStreamConstants: Sendable {
    public static let sampleRate: Double = 16_000
    public static let sampleRateInt32: Int32 = 16_000
    public static let frameDurationMs: UInt64 = 80
    public static let samplesPerFrame: Int = 1_280 // 80 ms @ 16 kHz
    public static let ringBufferSeconds: Int = 30
    public static let ringBufferCapacitySamples: Int = 16_000 * 30 // ~1.92 MB Float32

    public static let defaultShortcutGuardMs: UInt64 = 80
    public static let minShortcutGuardMs: UInt64 = 60
    public static let maxShortcutGuardMs: UInt64 = 200

    public static let lateShortcutMs: UInt64 = 600
    public static let safetyCapSeconds: UInt64 = 600
    public static let safetyWarningSeconds: UInt64 = 570

    public static let watchdogIntervalMs: UInt64 = 250
    public static let zeroSignalTimeoutSeconds: Double = 2.0

    public static let warmFlushDeadlineMs: UInt64 = 1_500
    public static let coldFlushDeadlineMs: UInt64 = 3_000

    public static let copiedToastMs: UInt64 = 1_800
    public static let emptyToastMs: UInt64 = 1_200
    public static let errorToastMs: UInt64 = 2_500
    public static let permissionToastMs: UInt64 = 2_500

    public static let wakeSettleMs: UInt64 = 1_500
    public static let secureInputPollSeconds: UInt64 = 5

    public static let defaultIdleUnloadSeconds: UInt64 = 300
    public static let sessionHistoryCap: Int = 10
    public static let maxHistoryEntryBytes: Int = 16_384

    public static let streamUpdateIntervalSeconds: TimeInterval = 0.12
    public static let maxHUDWidthPoints: CGFloat = 720
    public static let hudHorizontalMarginPoints: CGFloat = 40
    public static let hudBottomInsetPoints: CGFloat = 20

    public static let escapeKeyCode: UInt16 = 0x35
    public static let rightControlKeyCode: UInt16 = 0x3E // 62
    public static let leftControlKeyCode: UInt16 = 0x3B  // 59
    public static let rightOptionKeyCode: UInt16 = 0x3D  // 61
    public static let leftOptionKeyCode: UInt16 = 0x3A   // 58
    public static let rightCommandKeyCode: UInt16 = 0x36 // 54
    public static let leftCommandKeyCode: UInt16 = 0x37  // 55
    public static let functionKeyCode: UInt16 = 0x3F     // 63

    // Device-dependent CGEventFlags bits (IOKit/hidsystem/IOLLEvent.h)
    public static let nxDeviceLCtrlMask: UInt64 = 0x0000_0001
    public static let nxDeviceRCtrlMask: UInt64 = 0x0000_2000
    public static let nxDeviceLAltMask: UInt64 = 0x0000_0020
    public static let nxDeviceRAltMask: UInt64 = 0x0000_0040
    public static let nxDeviceLCmdMask: UInt64 = 0x0000_0008
    public static let nxDeviceRCmdMask: UInt64 = 0x0000_0010
    public static let nxSecondaryFnMask: UInt64 = 0x0080_0000
}
