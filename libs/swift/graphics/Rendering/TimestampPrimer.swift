internal import Algorithms
internal import Encoding
public import Foundation
@unsafe @preconcurrency public import Metal
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

public struct TimestampSample: Equatable, Sendable {
    public let startTicks: UInt64
    public let endTicks: UInt64

    public var elapsedTicks: UInt64 { endTicks >= startTicks ? endTicks - startTicks : 0 }

    public init(startTicks: UInt64, endTicks: UInt64) {
        self.startTicks = startTicks
        self.endTicks = endTicks
    }

    public func duration(timestampFrequency: UInt64) -> Duration? {
        switch (timestampFrequency, endTicks) {
        case (1..., startTicks...):
            let (seconds, remainder) = elapsedTicks.quotientAndRemainder(dividingBy: timestampFrequency)
            return Int64(exactly: seconds).map { seconds in
                let attoseconds = timestampFrequency.dividingFullWidth(remainder.multipliedFullWidth(by: 1_000_000_000_000_000_000)).quotient
                return Duration(secondsComponent: seconds, attosecondsComponent: Int64(attoseconds))
            }
        default: return nil
        }
    }
}

public struct PassTiming: Equatable, Sendable {
    public let label: String
    public let sample: TimestampSample
    public let timestampFrequency: UInt64

    public var duration: Duration? { sample.duration(timestampFrequency: timestampFrequency) }
}

struct PassMeasurements: Sendable {
    let labels: [String]
    let heap: any MTL4CounterHeap
    let frequency: UInt64

    init(labels: [String], device: any MTLDevice) throws(RenderingError) {
        let descriptor = MTL4CounterHeapDescriptor()
        descriptor.type = .timestamp
        descriptor.count = labels.count * 2
        self.labels = labels
        let mapError: (NSError) -> RenderingError.Reason = { error in .creationFailed(.counterHeap, error) }
        self.heap = try RenderingError.bridging(as: mapError) { try device.makeCounterHeap(descriptor: descriptor) }
        self.frequency = device.queryTimestampFrequency()
    }

    func resolve() -> [PassTiming] {
        let stride = MemoryLayout<MTL4TimestampHeapEntry>.stride
        let range = 0..<(labels.count * 2)
        return switch Result(catching: { try heap.resolveCounterRange(range) }) {
        case .success(let data?) where data.count >= range.count * stride:
            {
                let bytes = data.bytes
                return labels.enumerated().compactMap { index, label in
                    let start = unsafe bytes.unsafeLoadUnaligned(fromByteOffset: index * 2 * stride, as: MTL4TimestampHeapEntry.self).timestamp
                    let end = unsafe bytes.unsafeLoadUnaligned(fromByteOffset: (index * 2 + 1) * stride, as: MTL4TimestampHeapEntry.self).timestamp
                    return start > 0 && end >= start ? PassTiming(label: label, sample: TimestampSample(startTicks: start, endTicks: end), timestampFrequency: frequency) : nil
                }
            }()
        default: []
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public struct TimestampPrimer: Sendable {
    // --- [CONSTANTS]

    public static let functionName = "timestamp_primer"

    // --- [STATE]

    public let pipeline: any MTLComputePipelineState

    public init(pipeline: any MTLComputePipelineState) { self.pipeline = pipeline }

    // --- [OPERATIONS]

    public func prime(_ encoder: any MTL4ComputeCommandEncoder) {
        let singleThread = MTLSize(width: 1, height: 1, depth: 1)
        encoder.setComputePipelineState(pipeline)
        encoder.dispatchThreadgroups(threadgroupsPerGrid: singleThread, threadsPerThreadgroup: singleThread)
        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: [.device])
    }

    public static func deduplicatedTicks(from resolvedData: Data) -> [UInt64] {
        let entryStride = MemoryLayout<MTL4TimestampHeapEntry>.stride
        return unsafe resolvedData.withUnsafeBytes { bytes in
            let ticks = (0..<(bytes.count / entryStride)).lazy.compactMap { index in
                let tick = unsafe bytes.loadUnaligned(fromByteOffset: index * entryStride, as: MTL4TimestampHeapEntry.self).timestamp
                return tick == 0 ? nil : tick
            }
            let iterator = chain(CollectionOfOne(UInt64.zero), ticks).makeIterator()
            return IteratorSequence(iterator).adjacentPairs().compactMap { previous, current in previous == current ? nil : current }
        }
    }
}

public final class CounterHeapPool: Sendable {
    // --- [CONSTANTS]

    public struct Configuration: Equatable, Sendable {
        public var slotsPerHeap: Int
        public var maxLiveHeaps: Int

        public static let standard = Self()

        public init(slotsPerHeap: Int = 64, maxLiveHeaps: Int = 28) {
            self.slotsPerHeap = max(slotsPerHeap, 2)
            self.maxLiveHeaps = max(maxLiveHeaps, 1)
        }
    }

    public static let defaultSlotsPerHeap = Configuration.standard.slotsPerHeap
    public static let maxLiveHeaps = Configuration.standard.maxLiveHeaps

    // --- [STATE]

    private struct State: ~Copyable {
        var available: [any MTL4CounterHeap] = []
        var checkedOut: [ObjectIdentifier: any MTL4CounterHeap] = [:]
        var allocating = 0

        var liveCount: Int { available.count + checkedOut.count + allocating }
    }

    private let device: any MTLDevice
    private let slotsPerHeap: Int
    private let liveHeapLimit: Int
    private let state = Mutex(State())

    public convenience init(device: any MTLDevice, slotsPerHeap: Int = defaultSlotsPerHeap) { self.init(device: device, configuration: Configuration(slotsPerHeap: slotsPerHeap)) }

    public init(device: any MTLDevice, configuration: Configuration) {
        self.device = device
        self.slotsPerHeap = configuration.slotsPerHeap
        self.liveHeapLimit = configuration.maxLiveHeaps
    }

    // --- [POOLING]

    public var liveCount: Int { state.withLock { $0.liveCount } }

    public func acquire() throws(RenderingError) -> any MTL4CounterHeap {
        let recycled: (any MTL4CounterHeap)? = try state.withLock { held throws(RenderingError) in
            switch held.available.popLast() {
            case let existing?:
                held.checkedOut[ObjectIdentifier(existing)] = existing
                return existing
            case nil:
                switch held.liveCount {
                case ..<liveHeapLimit:
                    held.allocating += 1
                    return nil
                case let live: throw .init(.unmet(.capacity(live + 1, limit: liveHeapLimit)))
                }
            }
        }
        switch recycled {
        case let heap?: return heap
        case nil:
            let descriptor = MTL4CounterHeapDescriptor()
            descriptor.type = .timestamp
            descriptor.count = slotsPerHeap
            let result = Result { try device.makeCounterHeap(descriptor: descriptor) }
            return try state.withLock { held throws(RenderingError) in
                held.allocating -= 1
                switch result {
                case .success(let heap):
                    held.checkedOut[ObjectIdentifier(heap)] = heap
                    return heap
                case .failure(let error): throw .init(.creationFailed(.counterHeap, error as NSError))
                }
            }
        }
    }

    public func release(_ heap: any MTL4CounterHeap) {
        state.withLock { held in
            switch held.checkedOut.removeValue(forKey: ObjectIdentifier(heap)) {
            case let checkedOut?:
                checkedOut.invalidateCounterRange(0..<checkedOut.count)
                held.available.append(checkedOut)
            case nil: ()
            }
        }
    }
}
