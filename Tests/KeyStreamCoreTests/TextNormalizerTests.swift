import KeyStreamCore
import XCTest

final class TextNormalizerTests: XCTestCase {
    func testNormalizeCollapsesWhitespaceAndPreservesPunctuation() {
        let raw = "   Hello,\n\t  world!   This   is   KeyStream.  "
        XCTAssertEqual(TextNormalizer.normalize(raw), "Hello, world! This is KeyStream.")
    }

    func testNormalizeSegmentsSkipsEmpty() {
        let result = TextNormalizer.normalize(segments: ["", "  First sentence. ", "\n", "Second sentence."])
        XCTAssertEqual(result, "First sentence. Second sentence.")
    }

    func testEmptyWhitespaceNormalizesToEmpty() {
        XCTAssertEqual(TextNormalizer.normalize("   \n\t  "), "")
        XCTAssertEqual(TextNormalizer.wordCount(""), 0)
    }

    func testCopiedPillSingularAndPlural() {
        XCTAssertEqual(TextNormalizer.copiedPillText(for: "Hello"), "Copied (1 word) · ⌘V")
        XCTAssertEqual(TextNormalizer.copiedPillText(for: "Hello world"), "Copied (2 words) · ⌘V")
        XCTAssertEqual(
            TextNormalizer.copiedPillText(for: "Hello world", partial: true),
            "Copied (2 words, partial) · ⌘V"
        )
    }
}
