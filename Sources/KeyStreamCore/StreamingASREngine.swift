import Foundation

public struct PartialTranscript: Sendable, Equatable {
    public let sessionID: UInt64
    public let confirmedText: String
    public let volatileText: String

    public init(sessionID: UInt64, confirmedText: String, volatileText: String) {
        self.sessionID = sessionID
        self.confirmedText = confirmedText
        self.volatileText = volatileText
    }

    public var combinedNormalized: String {
        TextNormalizer.normalize(segments: [confirmedText, volatileText])
    }

    public var hasAnyText: Bool {
        !confirmedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
        !volatileText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

public struct ModelDownloadProgress: Sendable, Equatable {
    public let fileName: String
    public let fileIndex: Int
    public let totalFiles: Int
    public let bytesDownloaded: Int64
    public let bytesTotal: Int64

    public init(
        fileName: String,
        fileIndex: Int,
        totalFiles: Int,
        bytesDownloaded: Int64,
        bytesTotal: Int64
    ) {
        self.fileName = fileName
        self.fileIndex = fileIndex
        self.totalFiles = totalFiles
        self.bytesDownloaded = bytesDownloaded
        self.bytesTotal = bytesTotal
    }

    public var overallFraction: Double {
        guard totalFiles > 0 else { return 0 }
        let fileFrac: Double = bytesTotal > 0 ? min(1.0, Double(bytesDownloaded) / Double(bytesTotal)) : 0
        return min(1.0, (Double(max(0, fileIndex)) + fileFrac) / Double(totalFiles))
    }
}

public enum ASRError: Error, LocalizedError, Sendable {
    case modelNotInstalled
    case sessionMismatch
    case engineFailure(String)
    case flushTimeout

    public var errorDescription: String? {
        switch self {
        case .modelNotInstalled:
            return "Speech model is not installed."
        case .sessionMismatch:
            return "ASR session mismatch."
        case let .engineFailure(message):
            return message
        case .flushTimeout:
            return "Transcription timed out."
        }
    }
}

/// Pluggable local streaming ASR engine contract (v1 implements Moonshine v2 Small).
public protocol StreamingASREngine: Actor {
    var engineName: String { get }
    var isModelInstalled: Bool { get async }
    var isLoaded: Bool { get }

    func warmUp() async throws
    func beginSession(
        id: UInt64,
        ringBuffer: LockedPCMRingBuffer
    ) async throws -> AsyncStream<PartialTranscript>
    func notifyAudioAvailable(sessionID: UInt64) async
    func finishSession(id: UInt64) async throws -> String
    func cancelSession(id: UInt64) async
    func unload() async
}
