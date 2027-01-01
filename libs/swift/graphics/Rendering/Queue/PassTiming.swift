internal import Algorithms
internal import Containers
internal import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct TimestampSample: Equatable, Sendable {
    public let startTicks: UInt64
    public let endTicks: UInt64

    public var elapsedTicks: UInt64 { endTicks >= startTicks ? endTicks - startTicks : 0 }

    public func duration(timestampFrequency: UInt64) -> Duration? {
        timestampFrequency > 0 && endTicks >= startTicks ? Duration(attoseconds: Int128(elapsedTicks) * Duration.seconds(1).attoseconds / Int128(timestampFrequency)) : nil
    }
}

@MemberwiseInit(.public) public struct PassTiming: Equatable, Sendable {
    public let label: String
    public let sample: TimestampSample
    public let timestampFrequency: UInt64

    public var duration: Duration? { sample.duration(timestampFrequency: timestampFrequency) }
}

public final class CounterHeapPool: Sendable {
    public struct Configuration: Equatable, Sendable {
        public static let standard = Self()

        public var slotsPerHeap: Int
        public var maxLiveHeaps: Int

        public init(slotsPerHeap: Int = 64, maxLiveHeaps: Int = 28) {
            self.slotsPerHeap = max(slotsPerHeap, 2)
            self.maxLiveHeaps = max(maxLiveHeaps, 1)
        }
    }

    private struct Loan { weak let heap: (any MTL4CounterHeap)? }

    private struct State {
        var available: [any MTL4CounterHeap] = []
        var lent: [ObjectIdentifier: Loan] = [:]
        var allocating = 0

        var liveCount: Int { available.count + lent.count + allocating }

        mutating func reclaim() { lent = lent.filter { $0.value.heap != nil } }
    }

    private static let pools = Mutex(BoundedCache<ObjectIdentifier, CounterHeapPool>())

    let device: any MTLDevice
    private let configuration: Configuration
    private let state = Mutex(State())

    public init(device: any MTLDevice, configuration: Configuration = .standard) {
        self.device = device
        self.configuration = Configuration(slotsPerHeap: configuration.slotsPerHeap, maxLiveHeaps: configuration.maxLiveHeaps)
    }

    public var liveCount: Int {
        state.withLock { held in
            held.reclaim()
            return held.liveCount
        }
    }

    public static func shared(for device: any MTLDevice) -> CounterHeapPool { pools.value(forKey: ObjectIdentifier(device)) { CounterHeapPool(device: device) } }

    public func acquire(slots: Int = 0) throws(RenderingError) -> any MTL4CounterHeap {
        let limit = configuration.maxLiveHeaps
        let count = max(slots, configuration.slotsPerHeap)
        let maximum = Int.max / MemoryLayout<MTL4TimestampHeapEntry>.stride
        try RenderingError.require(count <= maximum, .capacity(count, limit: maximum))
        var discarded: (any MTL4CounterHeap)?
        let recycled = try state.withLock { held throws(RenderingError) -> (any MTL4CounterHeap)? in
            let index = held.available.partitioningIndex { $0.count >= slots }
            switch index {
            case held.available.endIndex:
                held.reclaim()
                let busy = held.lent.count + held.allocating
                try RenderingError.require(busy < limit, .capacity(busy + 1, limit: limit))
                discarded = held.liveCount == limit ? held.available.removeFirst() : nil
                held.allocating += 1
                return nil
            default:
                let heap = held.available.remove(at: index)
                held.lent[ObjectIdentifier(heap)] = Loan(heap: heap)
                return heap
            }
        }
        extendLifetime(discarded.take())
        switch recycled {
        case let heap?:
            heap.invalidateCounterRange(0..<heap.count)
            return heap
        case nil:
            let descriptor = MTL4CounterHeapDescriptor()
            (descriptor.type, descriptor.count) = (.timestamp, count)
            let made = Result { () throws(RenderingError) in try RenderingError.bridging(as: { error in .creationFailed(.counterHeap, error) }) { try device.makeCounterHeap(descriptor: descriptor) } }
            return try state.withLock { held throws(RenderingError) in
                held.allocating -= 1
                let heap = try made.get()
                held.lent[ObjectIdentifier(heap)] = Loan(heap: heap)
                return heap
            }
        }
    }

    public func release(_ heap: any MTL4CounterHeap) {
        state.withLock { held in
            switch held.lent.removeValue(forKey: ObjectIdentifier(heap))?.heap {
            case let heap?:
                let index = held.available.partitioningIndex { $0.count >= heap.count }
                held.available.insert(heap, at: index)
            case nil: ()
            }
        }
    }

    public func releaseIdleMemory() { extendLifetime(state.withLock { held in exchange(&held.available, with: []) }) }

    static func releaseIdleMemory(on device: any MTLDevice) { pools.withLock { pools in pools.peek(ObjectIdentifier(device)) }?.releaseIdleMemory() }
}

final class PassMeasurements: Sendable {
    let heap: any MTL4CounterHeap
    private let labels: [String]
    private let pool: CounterHeapPool

    init(labels: [String], device: any MTLDevice) throws(RenderingError) {
        pool = .shared(for: device)
        heap = try pool.acquire(slots: labels.count + 1)
        self.labels = labels
    }

    deinit { pool.release(heap) }

    func resolve() -> [PassTiming] {
        let stride = MemoryLayout<MTL4TimestampHeapEntry>.stride
        let frequency = pool.device.queryTimestampFrequency()
        switch try? heap.resolveCounterRange(0..<(labels.count + 1)) {
        case nil: return []
        case let data?:
            let bytes = data.bytes
            let boundaries = 0..<(bytes.byteCount / stride)
            return zip(labels, boundaries.adjacentPairs()).compactMap { label, pair in
                let start = bytes.load(fromByteOffset: pair.0 * stride, as: UInt64.self)
                let end = bytes.load(fromByteOffset: pair.1 * stride, as: UInt64.self)
                return start > 0 && end >= start ? PassTiming(label: label, sample: TimestampSample(startTicks: start, endTicks: end), timestampFrequency: frequency) : nil
            }
        }
    }
}
