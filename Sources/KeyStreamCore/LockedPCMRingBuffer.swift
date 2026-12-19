import Foundation
import os
#if canImport(Darwin)
import Darwin
#endif

/// Thread-safe unmanaged circular PCM ring buffer for 16 kHz mono Float32 samples.
/// Avoids intermediate heap allocations on the audio callback thread and wipes memory via memset_s on terminal exit.
public final class LockedPCMRingBuffer: @unchecked Sendable {
    private struct State {
        let storage: UnsafeMutableBufferPointer<Float>
        let capacity: Int
        var readIndex: Int = 0
        var writeIndex: Int = 0
        var count: Int = 0
        var droppedSamples: Int = 0
    }

    private let lock: OSAllocatedUnfairLock<State>

    public init(capacity: Int = KeyStreamConstants.ringBufferCapacitySamples) {
        let safeCap = max(1_280, capacity)
        let pointer = UnsafeMutablePointer<Float>.allocate(capacity: safeCap)
        pointer.initialize(repeating: 0, count: safeCap)
        let buffer = UnsafeMutableBufferPointer(start: pointer, count: safeCap)
        self.lock = OSAllocatedUnfairLock(initialState: State(storage: buffer, capacity: safeCap))
    }

    deinit {
        wipe()
        lock.withLock { state in
            state.storage.baseAddress?.deallocate()
        }
    }

    public var availableSamples: Int {
        lock.withLock { $0.count }
    }

    public var droppedSampleCount: Int {
        lock.withLock { $0.droppedSamples }
    }

    /// Appends samples from an audio callback buffer. Overwrites oldest samples if full.
    public func write(_ samples: UnsafeBufferPointer<Float>) {
        guard let srcBase = samples.baseAddress, !samples.isEmpty else { return }
        lock.withLock { state in
            guard let dstBase = state.storage.baseAddress else { return }
            let incoming = samples.count

            if incoming >= state.capacity {
                let offset = incoming - state.capacity
                state.droppedSamples += state.count + offset
                dstBase.update(from: srcBase.advanced(by: offset), count: state.capacity)
                state.readIndex = 0
                state.writeIndex = 0
                state.count = state.capacity
                return
            }

            let overflow = max(0, (state.count + incoming) - state.capacity)
            if overflow > 0 {
                state.readIndex = (state.readIndex + overflow) % state.capacity
                state.count -= overflow
                state.droppedSamples += overflow
            }

            let firstChunk = min(incoming, state.capacity - state.writeIndex)
            dstBase.advanced(by: state.writeIndex).update(from: srcBase, count: firstChunk)
            let secondChunk = incoming - firstChunk
            if secondChunk > 0 {
                dstBase.update(from: srcBase.advanced(by: firstChunk), count: secondChunk)
            }
            state.writeIndex = (state.writeIndex + incoming) % state.capacity
            state.count += incoming
        }
    }

    /// Convenience write from a Swift Array (used primarily in unit tests).
    public func write(_ samples: [Float]) {
        samples.withUnsafeBufferPointer { write($0) }
    }

    /// Drains all currently queued samples in FIFO order into the caller's closure via contiguous buffer slices.
    @discardableResult
    public func drain(_ consumer: (UnsafeBufferPointer<Float>) throws -> Void) rethrows -> Int {
        try lock.withLock { state in
            guard state.count > 0, let base = state.storage.baseAddress else { return 0 }
            let total = state.count
            let firstChunk = min(total, state.capacity - state.readIndex)
            try consumer(UnsafeBufferPointer(start: base.advanced(by: state.readIndex), count: firstChunk))
            let secondChunk = total - firstChunk
            if secondChunk > 0 {
                try consumer(UnsafeBufferPointer(start: base, count: secondChunk))
            }
            state.readIndex = 0
            state.writeIndex = 0
            state.count = 0
            return total
        }
    }

    /// Securely wipes the entire unmanaged ring buffer and resets indices.
    public func wipe() {
        lock.withLock { state in
            if let base = state.storage.baseAddress {
                let byteCount = state.capacity * MemoryLayout<Float>.stride
                #if canImport(Darwin)
                _ = memset_s(base, byteCount, 0, byteCount)
                #else
                memset(base, 0, byteCount)
                #endif
            }
            state.readIndex = 0
            state.writeIndex = 0
            state.count = 0
            state.droppedSamples = 0
        }
    }
}
