import Foundation

public enum TextNormalizer: Sendable {
    /// Joins segments, collapses runs of whitespace/newlines/tabs into single ASCII spaces,
    /// trims leading/trailing whitespace, and preserves model punctuation and capitalization.
    public static func normalize(segments: [String]) -> String {
        let joined = segments
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return normalize(joined)
    }

    public static func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        var result = String()
        result.reserveCapacity(trimmed.count)
        var previousWasSpace = false

        for scalar in trimmed.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !previousWasSpace {
                    result.append(" ")
                    previousWasSpace = true
                }
            } else {
                result.unicodeScalars.append(scalar)
                previousWasSpace = false
            }
        }
        return result
    }

    public static func wordCount(_ normalized: String) -> Int {
        guard !normalized.isEmpty else { return 0 }
        return normalized.split(whereSeparator: { $0.isWhitespace }).count
    }

    public static func copiedPillText(for normalized: String, partial: Bool = false) -> String {
        let count = wordCount(normalized)
        let noun = count == 1 ? "word" : "words"
        if partial {
            return "Copied (\(count) \(noun), partial) · ⌘V"
        }
        return "Copied (\(count) \(noun)) · ⌘V"
    }
}
