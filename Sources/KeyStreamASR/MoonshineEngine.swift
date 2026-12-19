import Foundation
import KeyStreamCore
import MoonshineVoice
import os

/// Local on-device Moonshine v2 Small Streaming (123M, MIT) ASR adapter.
/// Downloads verified quantized `.ort` weights into Application Support on explicit user request
/// and runs 100% offline during dictation.
public actor MoonshineEngine: StreamingASREngine {
    private static let logger = Logger(subsystem: "org.postfiat.keystream", category: "MoonshineEngine")

    public nonisolated let engineName: String = "Moonshine v2 Small (Local)"

    private let modelRoot: URL
    private let spec: ModelSpec
    private let downloader: AssetDownloader

    private var transcriber: Transcriber?
    private var activeStream: MoonshineVoice.Stream?
    private var activeListener: ListenerBridge?
    private var activeSessionID: UInt64?
    private var activeRingBuffer: LockedPCMRingBuffer?
    private var transcriptContinuation: AsyncStream<PartialTranscript>.Continuation?

    private var confirmedLineIDs: [UInt64] = []
    private var confirmedLinesByID: [UInt64: String] = [:]
    private var activeLineID: UInt64?
    private var activeVolatileText: String = ""

    public var isLoaded: Bool {
        transcriber != nil
    }

    public var isModelInstalled: Bool {
        get async {
            downloader.isModelPresent(root: modelRoot, spec: spec)
        }
    }

    public init(modelRoot: URL? = nil) {
        self.modelRoot = modelRoot ?? Self.defaultModelRoot()
        self.spec = ModelSpec.stt(
            language: "en",
            modelArch: .smallStreaming,
            includeSpelling: false,
            includeWordTimestamps: false
        )
        self.downloader = AssetDownloader(allowsCellularAccess: true, timeout: 180)
    }

    public static func defaultModelRoot() -> URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport
            .appendingPathComponent("KeyStream", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }

    /// Explicitly downloads the Moonshine v2 Small English streaming model (~136 MB, MIT)
    /// into local Application Support with native catalog verification.
    public func downloadModel(
        onProgress: (@Sendable (ModelDownloadProgress) -> Void)? = nil
    ) async throws {
        try FileManager.default.createDirectory(at: modelRoot, withIntermediateDirectories: true)
        _ = try await downloader.ensureModelPresent(root: modelRoot, spec: spec) { progress in
            onProgress?(ModelDownloadProgress(
                fileName: progress.relativePath,
                fileIndex: progress.fileIndex,
                totalFiles: progress.totalFiles,
                bytesDownloaded: progress.bytesDownloaded,
                bytesTotal: progress.bytesTotal
            ))
        }
    }

    public func removeDownloadedModel() async throws {
        await unload()
        let dir = try ModelCache.directory(for: spec, under: modelRoot)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    public func warmUp() async throws {
        if transcriber != nil { return }
        guard downloader.isModelPresent(root: modelRoot, spec: spec) else {
            throw ASRError.modelNotInstalled
        }
        let modelDir = try ModelCache.directory(for: spec, under: modelRoot)
        let options: [TranscriberOption] = [
            TranscriberOption(name: "decode_incomplete_lines", value: "true")
        ]
        do {
            self.transcriber = try Transcriber(
                modelPath: modelDir.path,
                modelArch: .smallStreaming,
                options: options
            )
            Self.logger.info("Moonshine v2 Small loaded from \(modelDir.lastPathComponent, privacy: .public).")
        } catch {
            throw ASRError.engineFailure("Failed to load Moonshine model: \(error.localizedDescription)")
        }
    }

    public func beginSession(
        id: UInt64,
        ringBuffer: LockedPCMRingBuffer
    ) async throws -> AsyncStream<PartialTranscript> {
        if transcriber == nil {
            try await warmUp()
        }
        guard let transcriber else {
            throw ASRError.modelNotInstalled
        }

        // Clean up any leftover stream before creating a fresh one.
        teardownActiveStream()

        confirmedLineIDs.removeAll(keepingCapacity: true)
        confirmedLinesByID.removeAll(keepingCapacity: true)
        activeLineID = nil
        activeVolatileText = ""
        activeSessionID = id
        activeRingBuffer = ringBuffer

        var cont: AsyncStream<PartialTranscript>.Continuation!
        let outputStream = AsyncStream<PartialTranscript>(bufferingPolicy: .bufferingNewest(32)) { c in
            cont = c
        }
        self.transcriptContinuation = cont

        do {
            let stream = try transcriber.createStream(
                updateInterval: KeyStreamConstants.streamUpdateIntervalSeconds
            )
            // Bridge Moonshine callbacks back into our actor-owned state cleanly.
            let bridge = ListenerBridge { [weak self] event in
                Task { [weak self] in
                    await self?.handleMoonshineEvent(event, sessionID: id)
                }
            }
            stream.addListener(bridge)
            try stream.start()
            self.activeListener = bridge
            self.activeStream = stream
        } catch {
            teardownActiveStream()
            throw ASRError.engineFailure("Failed to start streaming session: \(error.localizedDescription)")
        }

        return outputStream
    }

    public func notifyAudioAvailable(sessionID: UInt64) async {
        guard sessionID == activeSessionID,
              let stream = activeStream,
              let ringBuffer = activeRingBuffer else {
            return
        }

        var chunks: [[Float]] = []
        ringBuffer.drain { slice in
            guard !slice.isEmpty else { return }
            chunks.append(Array(slice))
        }

        for chunk in chunks {
            do {
                try stream.addAudio(chunk, sampleRate: KeyStreamConstants.sampleRateInt32)
            } catch {
                Self.logger.error("Moonshine addAudio failed: \(error.localizedDescription, privacy: .public)")
                return
            }
        }
    }

    public func finishSession(id: UInt64) async throws -> String {
        guard id == activeSessionID, let stream = activeStream else {
            throw ASRError.sessionMismatch
        }

        // Drain any remaining buffered PCM frames before forcing final stream decode.
        await notifyAudioAvailable(sessionID: id)

        do {
            // Stream.stop() invokes stopStream + updateTranscription(flags: flagForceUpdate).
            try stream.stop()
            let finalTranscript = try stream.updateTranscription(
                flags: TranscribeStreamFlags.flagForceUpdate
            )
            for line in finalTranscript.lines {
                let text = TextNormalizer.normalize(line.text)
                if !text.isEmpty {
                    if confirmedLinesByID[line.lineId] == nil {
                        confirmedLineIDs.append(line.lineId)
                    }
                    confirmedLinesByID[line.lineId] = text
                }
            }
        } catch {
            teardownActiveStream()
            throw ASRError.engineFailure("Finalization failed: \(error.localizedDescription)")
        }

        let finalSegments = confirmedLineIDs.compactMap { confirmedLinesByID[$0] }
        let combined: String
        if !finalSegments.isEmpty {
            combined = TextNormalizer.normalize(segments: finalSegments)
        } else {
            combined = TextNormalizer.normalize(activeVolatileText)
        }

        teardownActiveStream()
        return combined
    }

    public func cancelSession(id: UInt64) async {
        guard activeSessionID == nil || activeSessionID == id else { return }
        teardownActiveStream()
    }

    public func unload() async {
        teardownActiveStream()
        if let transcriber {
            transcriber.close()
            self.transcriber = nil
            Self.logger.info("Moonshine v2 Small unloaded from memory.")
        }
    }

    // MARK: - Private Event Handling

    private func handleMoonshineEvent(_ event: BridgedTranscriptEvent, sessionID: UInt64) {
        guard sessionID == activeSessionID else { return }

        switch event {
        case let .started(lineID, text):
            activeLineID = lineID
            activeVolatileText = text
        case let .changed(lineID, text):
            if confirmedLinesByID[lineID] != nil {
                confirmedLinesByID[lineID] = TextNormalizer.normalize(text)
            } else {
                activeLineID = lineID
                activeVolatileText = text
            }
        case let .completed(lineID, text):
            let normalized = TextNormalizer.normalize(text)
            if !normalized.isEmpty {
                if confirmedLinesByID[lineID] == nil {
                    confirmedLineIDs.append(lineID)
                }
                confirmedLinesByID[lineID] = normalized
            }
            if activeLineID == lineID {
                activeLineID = nil
                activeVolatileText = ""
            }
        case let .error(message):
            Self.logger.error("Moonshine stream error: \(message, privacy: .public)")
        }

        let confirmed = TextNormalizer.normalize(
            segments: confirmedLineIDs.compactMap { confirmedLinesByID[$0] }
        )
        let volatile = TextNormalizer.normalize(activeVolatileText)
        transcriptContinuation?.yield(
            PartialTranscript(
                sessionID: sessionID,
                confirmedText: confirmed,
                volatileText: volatile
            )
        )
    }

    private func teardownActiveStream() {
        if let stream = activeStream {
            stream.removeAllListeners()
            stream.close()
            activeStream = nil
        }
        activeListener = nil
        transcriptContinuation?.finish()
        transcriptContinuation = nil
        activeSessionID = nil
        activeRingBuffer = nil
        confirmedLineIDs.removeAll(keepingCapacity: false)
        confirmedLinesByID.removeAll(keepingCapacity: false)
        activeLineID = nil
        activeVolatileText = ""
    }
}

private enum BridgedTranscriptEvent: Sendable {
    case started(lineID: UInt64, text: String)
    case changed(lineID: UInt64, text: String)
    case completed(lineID: UInt64, text: String)
    case error(String)
}

private final class ListenerBridge: TranscriptEventListener, @unchecked Sendable {
    private let onEvent: @Sendable (BridgedTranscriptEvent) -> Void

    init(onEvent: @escaping @Sendable (BridgedTranscriptEvent) -> Void) {
        self.onEvent = onEvent
    }

    func onLineStarted(_ event: LineStarted) {
        onEvent(.started(lineID: event.line.lineId, text: event.line.text))
    }

    func onLineTextChanged(_ event: LineTextChanged) {
        onEvent(.changed(lineID: event.line.lineId, text: event.line.text))
    }

    func onLineCompleted(_ event: LineCompleted) {
        onEvent(.completed(lineID: event.line.lineId, text: event.line.text))
    }

    func onError(_ event: TranscriptError) {
        onEvent(.error(event.error.localizedDescription))
    }
}
