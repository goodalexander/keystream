import Foundation

public struct TranscriptHistoryEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let wordCount: Int
    public let createdAt: Date

    public init(id: UUID = UUID(), text: String, createdAt: Date = Date()) {
        self.id = id
        self.text = text
        self.wordCount = TextNormalizer.wordCount(text)
        self.createdAt = createdAt
    }

    public var preview: String {
        let singleLine = TextNormalizer.normalize(text)
        if singleLine.count <= 56 { return singleLine }
        let idx = singleLine.index(singleLine.startIndex, offsetBy: 55)
        return String(singleLine[..<idx]) + "…"
    }
}

/// RAM-only FIFO transcript history (max 10 entries, 16 KB cap per entry). Never persisted to disk.
public actor SessionHistory {
    private let capacity: Int
    private let maxEntryBytes: Int
    private var entries: [TranscriptHistoryEntry] = []

    public init(
        capacity: Int = KeyStreamConstants.sessionHistoryCap,
        maxEntryBytes: Int = KeyStreamConstants.maxHistoryEntryBytes
    ) {
        self.capacity = max(1, capacity)
        self.maxEntryBytes = max(64, maxEntryBytes)
    }

    @discardableResult
    public func append(_ text: String, at date: Date = Date()) -> TranscriptHistoryEntry? {
        let normalized = TextNormalizer.normalize(text)
        guard !normalized.isEmpty else { return nil }

        let bounded: String
        if normalized.utf8.count > maxEntryBytes {
            var endIndex = normalized.startIndex
            var bytes = 0
            for ch in normalized {
                let chBytes = String(ch).utf8.count
                if bytes + chBytes > maxEntryBytes { break }
                bytes += chBytes
                endIndex = normalized.index(after: endIndex)
            }
            bounded = String(normalized[..<endIndex])
        } else {
            bounded = normalized
        }

        let entry = TranscriptHistoryEntry(text: bounded, createdAt: date)
        entries.insert(entry, at: 0)
        if entries.count > capacity {
            entries.removeLast(entries.count - capacity)
        }
        return entry
    }

    public func allEntries() -> [TranscriptHistoryEntry] {
        entries
    }

    public func clear() {
        entries.removeAll(keepingCapacity: false)
    }
}
