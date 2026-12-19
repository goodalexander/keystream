import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Thread-safe unmanaged circular PCM ring buffer for 16 kHz mono Float32 samples.
/// Avoids intermediate heap allocations on the audio callback thread and wipes memory via memset_s on terminal exit.
public final class LockedPCMRingBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let storage: UnsafeMutableBufferPointer<Float>
    private let capacity: Int
    private var readIndex: Int = 0
    private var writeIndex: Int = 0
    private var count: Int = 0
    private var droppedSamples: Int = 0

    public init(capacity: Int = KeyStreamConstants.ringBufferCapacitySamples) {
        let safeCap = max(1_280, capacity)
        let pointer = UnsafeMutablePointer<Float>.allocate(capacity: safeCap)
        pointer.initialize(repeating: 0, count: safeCap)
        self.storage = UnsafeMutableBufferPointer(start: pointer, count: safeCap)
        self.capacity = safeCap
    }

    deinit {
        wipe()
        storage.baseAddress?.deallocate()
    }

    public var availableSamples: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    public var droppedSampleCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return droppedSamples
    }

    /// Appends samples from an audio callback buffer. Overwrites oldest samples if full.
    public func write(_ samples: UnsafeBufferPointer<Float>) {
        guard let srcBase = samples.baseAddress, !samples.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }

        guard let dstBase = storage.baseAddress else { return }
        let incoming = samples.count

        if incoming >= capacity {
            let offset = incoming - capacity
            droppedSamples += count + offset
            dstBase.update(from: srcBase.advanced(by: offset), count: capacity)
            readIndex = 0
            writeIndex = 0
            count = capacity
            return
        }

        let overflow = max(0, (count + incoming) - capacity)
        if overflow > 0 {
            readIndex = (readIndex + overflow) % capacity
            count -= overflow
            droppedSamples += overflow
        }

        let firstChunk = min(incoming, capacity - writeIndex)
        dstBase.advanced(by: writeIndex).update(from: srcBase, count: firstChunk)
        let secondChunk = incoming - firstChunk
        if secondChunk > 0 {
            dstBase.update(from: srcBase.advanced(by: firstChunk), count: secondChunk)
        }
        writeIndex = (writeIndex + incoming) % capacity
        count += incoming
    }

    /// Convenience write from a Swift Array (used primarily in unit tests).
    public func write(_ samples: [Float]) {
        samples.withUnsafeBufferPointer { write($0) }
    }

    /// Drains all currently queued samples in FIFO order into the caller's closure via contiguous buffer slices.
    @discardableResult
    public func drain(_ consumer: (UnsafeBufferPointer<Float>) throws -> Void) rethrows -> Int {
        lock.lock()
        defer { lock.unlock() }

        guard count > 0, let base = storage.baseAddress else { return 0 }
        let total = count
        let firstChunk = min(total, capacity - readIndex)
        try consumer(UnsafeBufferPointer(start: base.advanced(by: readIndex), count: firstChunk))
        let secondChunk = total - firstChunk
        if secondChunk > 0 {
            try consumer(UnsafeBufferPointer(start: base, count: secondChunk))
        }
        readIndex = 0
        writeIndex = 0
        count = 0
        return total
    }

    /// Securely wipes the entire unmanaged ring buffer and resets indices.
    public func wipe() {
        lock.lock()
        defer { lock.unlock() }

        if let base = storage.baseAddress {
            let byteCount = capacity * MemoryLayout<Float>.stride
            #if canImport(Darwin)
            _ = memset_s(base, byteCount, 0, byteCount)
            #else
            memset(base, 0, byteCount)
            #endif
        }
        readIndex = 0
        writeIndex = 0
        count = 0
        droppedSamples = 0
    }
}
