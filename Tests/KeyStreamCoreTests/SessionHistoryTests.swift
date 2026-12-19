import KeyStreamCore
import XCTest

final class SessionHistoryTests: XCTestCase {
    func testHistoryEnforcesFIFOCapAndNewestFirst() async {
        let history = SessionHistory(capacity: 3, maxEntryBytes: 1024)
        for i in 1...5 {
            await history.append("Entry \(i)")
        }
        let entries = await history.allEntries()
        XCTAssertEqual(entries.map(\.text), ["Entry 5", "Entry 4", "Entry 3"])
    }

    func testHistoryIgnoresBlankEntriesAndCapsBytes() async {
        let history = SessionHistory(capacity: 10, maxEntryBytes: 64)
        let blank = await history.append("   \n ")
        XCTAssertNil(blank)

        let huge = String(repeating: "a", count: 200)
        let stored = await history.append(huge)
        XCTAssertNotNil(stored)
        XCTAssertLessThanOrEqual(stored!.text.utf8.count, 64)

        await history.clear()
        let afterClear = await history.allEntries()
        XCTAssertTrue(afterClear.isEmpty)
    }
}
