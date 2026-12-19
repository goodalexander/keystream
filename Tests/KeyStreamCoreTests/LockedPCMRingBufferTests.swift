import KeyStreamCore
import XCTest

final class LockedPCMRingBufferTests: XCTestCase {
    func testWriteDrainAndWrapAroundOrder() {
        let ring = LockedPCMRingBuffer(capacity: 1_280)
        let first = (0..<800).map { Float($0) }
        let second = (800..<1_600).map { Float($0) }
        ring.write(first)
        ring.write(second)

        XCTAssertEqual(ring.availableSamples, 1_280)
        XCTAssertEqual(ring.droppedSampleCount, 320)

        var drained: [Float] = []
        let count = ring.drain { slice in
            drained.append(contentsOf: slice)
        }
        XCTAssertEqual(count, 1_280)
        XCTAssertEqual(ring.availableSamples, 0)
        XCTAssertEqual(drained.first, 320)
        XCTAssertEqual(drained.last, 1_599)
    }

    func testWipeResetsBufferAndCount() {
        let ring = LockedPCMRingBuffer(capacity: 1_280)
        ring.write([1, 2, 3, 4, 5])
        XCTAssertEqual(ring.availableSamples, 5)
        ring.wipe()
        XCTAssertEqual(ring.availableSamples, 0)
        XCTAssertEqual(ring.droppedSampleCount, 0)
    }
}
