import KeyStreamCore
import XCTest

final class HotkeyClassifierTests: XCTestCase {
    func testRightControlDiscriminatesFromLeftControl() {
        let rightCtrlFlags: UInt64 = 0x0004_0000 | KeyStreamConstants.nxDeviceRCtrlMask
        let leftCtrlFlags: UInt64 = 0x0004_0000 | KeyStreamConstants.nxDeviceLCtrlMask

        // Pressing Left Control while Right Control is bound must NOT trigger pttDown.
        let leftRes = HotkeyClassifier.classifyFlagsChanged(
            keyCode: KeyStreamConstants.leftControlKeyCode,
            flagsRawValue: leftCtrlFlags,
            binding: .rightControl,
            wasPTTDown: false
        )
        XCTAssertNil(leftRes.event)
        XCTAssertFalse(leftRes.isPTTDown)

        // Pressing physical Right Control triggers pttDown.
        let rightDown = HotkeyClassifier.classifyFlagsChanged(
            keyCode: KeyStreamConstants.rightControlKeyCode,
            flagsRawValue: rightCtrlFlags,
            binding: .rightControl,
            wasPTTDown: false
        )
        XCTAssertEqual(rightDown.event, .pttDown)
        XCTAssertTrue(rightDown.isPTTDown)

        // Adding Shift while holding Right Control triggers otherModifierDown.
        let withShift = HotkeyClassifier.classifyFlagsChanged(
            keyCode: 0x38,
            flagsRawValue: rightCtrlFlags | 0x0002_0000,
            binding: .rightControl,
            wasPTTDown: true
        )
        XCTAssertEqual(withShift.event, .otherModifierDown)

        // Releasing Right Control triggers pttUp.
        let rightUp = HotkeyClassifier.classifyFlagsChanged(
            keyCode: KeyStreamConstants.rightControlKeyCode,
            flagsRawValue: 0,
            binding: .rightControl,
            wasPTTDown: true
        )
        XCTAssertEqual(rightUp.event, .pttUp)
        XCTAssertFalse(rightUp.isPTTDown)
    }

    func testEscapeVsOtherKeyClassification() {
        XCTAssertEqual(HotkeyClassifier.classifyKeyDown(keyCode: KeyStreamConstants.escapeKeyCode), .escDown)
        XCTAssertEqual(HotkeyClassifier.classifyKeyDown(keyCode: 0x08), .otherKeyDown) // 'C'
    }

    func testAllFourBindingsMapFromKeyCode() {
        XCTAssertEqual(PTTKeyBinding.from(keyCode: KeyStreamConstants.rightControlKeyCode), .rightControl)
        XCTAssertEqual(PTTKeyBinding.from(keyCode: KeyStreamConstants.rightOptionKeyCode), .rightOption)
        XCTAssertEqual(PTTKeyBinding.from(keyCode: KeyStreamConstants.rightCommandKeyCode), .rightCommand)
        XCTAssertEqual(PTTKeyBinding.from(keyCode: KeyStreamConstants.functionKeyCode), .fnGlobe)
        XCTAssertNil(PTTKeyBinding.from(keyCode: KeyStreamConstants.leftControlKeyCode))
    }
}
