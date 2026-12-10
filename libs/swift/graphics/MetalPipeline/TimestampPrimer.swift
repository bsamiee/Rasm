public import Foundation
@unsafe @preconcurrency public import Metal
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

public struct TimestampSample: Equatable, Sendable {
    public let startTicks: UInt64
    public let endTicks: UInt64

    public var elapsedTicks: UInt64 {
        endTicks >= startTicks ? endTicks - startTicks : 0
    }

    public init(startTicks: UInt64, endTicks: UInt64) {
        self.startTicks = startTicks
        self.endTicks = endTicks
    }

    public func duration(timestampFrequency: UInt64) -> Duration? {
        guard timestampFrequency > 0, endTicks >= startTicks else { return nil }
        let delta = endTicks - startTicks
        let (seconds, remainder) = delta.quotientAndRemainder(dividingBy: timestampFrequency)
        let attoseconds = timestampFrequency.dividingFullWidth(remainder.multipliedFullWidth(by: 1_000_000_000_000_000_000)).quotient
        return Duration(secondsComponent: Int64(seconds), attosecondsComponent: Int64(attoseconds))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public struct TimestampPrimer: Sendable {
    // --- [CONSTANTS]

    public static let functionName = "timestamp_primer"

    // --- [STATE]

    public let pipeline: any MTLComputePipelineState

    public init(pipeline: any MTLComputePipelineState) {
        self.pipeline = pipeline
    }

    // --- [OPERATIONS]

    public func prime(_ encoder: any MTL4ComputeCommandEncoder) {
        encoder.setComputePipelineState(pipeline)
        encoder.dispatchThreadgroups(threadgroupsPerGrid: MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: [.device])
    }

    public static func deduplicatedTicks(from resolvedData: Data) -> [UInt64] {
        let entryStride = MemoryLayout<MTL4TimestampHeapEntry>.stride
        let count = resolvedData.count / entryStride
        let raw = resolvedData.bytes
        return (0..<count).reduce(into: []) { result, index in
            let value = raw.load(fromByteOffset: index * entryStride, as: UInt64.self)
            guard value > 0, result.last != value else { return }
            result.append(value)
        }
    }
}

public final class CounterHeapPool: Sendable {
    // --- [CONSTANTS]

    public static let defaultSlotsPerHeap = 64
    public static let maxLiveHeaps = 28

    // --- [STATE]

    private struct State: ~Copyable {
        var available: [any MTL4CounterHeap] = []
        var liveHeapCount = 0
    }

    private let device: any MTLDevice
    private let slotsPerHeap: Int
    private let state = Mutex(State())

    public init(device: any MTLDevice, slotsPerHeap: Int = defaultSlotsPerHeap) {
        self.device = device
        self.slotsPerHeap = max(slotsPerHeap, 2)
    }

    // --- [POOLING]

    public var liveCount: Int {
        state.withLock { held in held.liveHeapCount }
    }

    public func acquire() throws(MetalPipelineError) -> any MTL4CounterHeap {
        let recycled: (any MTL4CounterHeap)? = try state.withLock { held throws(MetalPipelineError) in
            if let existing = held.available.popLast() {
                return existing
            }
            guard held.liveHeapCount < Self.maxLiveHeaps else {
                throw MetalPipelineError(subject: "CounterHeapPool", reason: .resourceCreationFailed("MTL4CounterHeap pool limit (\(Self.maxLiveHeaps)) reached"))
            }
            held.liveHeapCount += 1
            return nil
        }
        if let recycled {
            recycled.invalidateCounterRange(0..<recycled.count)
            return recycled
        }
        let descriptor = MTL4CounterHeapDescriptor()
        descriptor.type = .timestamp
        descriptor.count = slotsPerHeap
        return try Result(catching: { try device.makeCounterHeap(descriptor: descriptor) })
            .mapError { error in
                state.withLock { held in held.liveHeapCount = max(held.liveHeapCount - 1, 0) }
                return MetalPipelineError(subject: "CounterHeapPool", reason: .resourceCreationFailed("MTL4CounterHeap: \(error.localizedDescription)"))
            }
            .get()
    }

    public func release(_ heap: any MTL4CounterHeap) {
        heap.invalidateCounterRange(0..<heap.count)
        state.withLock { held in
            held.available.append(heap)
        }
    }
}
