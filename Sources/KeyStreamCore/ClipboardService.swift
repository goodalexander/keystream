import Foundation
#if canImport(AppKit)
import AppKit
#endif

public struct ClipboardWriteOptions: Equatable, Sendable {
    public let localOnly: Bool
    public let concealed: Bool

    public init(localOnly: Bool = true, concealed: Bool = false) {
        self.localOnly = localOnly
        self.concealed = concealed
    }
}

public protocol ClipboardWriting: Sendable {
    func write(_ text: String, options: ClipboardWriteOptions)
}

/// Writes finalized transcripts strictly to the local macOS pasteboard.
/// Uses `.currentHostOnly` by default to prevent iCloud Universal Clipboard sync.
public final class MacClipboardService: ClipboardWriting, @unchecked Sendable {
    private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    public init() {}

    public func write(_ text: String, options: ClipboardWriteOptions) {
        #if canImport(AppKit)
        let pasteboard = NSPasteboard.general
        if options.localOnly {
            pasteboard.prepareForNewContents(with: .currentHostOnly)
        } else {
            pasteboard.clearContents()
        }
        pasteboard.setString(text, forType: .string)
        if options.concealed {
            pasteboard.setData(Data(), forType: Self.concealedType)
        }
        #endif
    }
}
