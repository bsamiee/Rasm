internal import Algorithms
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
        timestampFrequency > 0 && endTicks >= startTicks ? Duration(attoseconds: Int128(elapsedTicks) * 1_000_000_000_000_000_000 / Int128(timestampFrequency)) : nil
    }
}

public struct PassTiming: Equatable, Sendable {
    public let label: String
    public let sample: TimestampSample
    public let timestampFrequency: UInt64

    public var duration: Duration? { sample.duration(timestampFrequency: timestampFrequency) }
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
        let ticks = (try? heap.resolveCounterRange(0..<(labels.count + 1))).map { data in
            unsafe data.withUnsafeBytes { bytes in (0..<(bytes.count / stride)).map { index in unsafe bytes.loadUnaligned(fromByteOffset: index * stride, as: MTL4TimestampHeapEntry.self).timestamp } }
        }
        return zip(labels, (ticks ?? []).adjacentPairs()).compactMap { label, pair in
            pair.0 > 0 && pair.1 >= pair.0 ? PassTiming(label: label, sample: TimestampSample(startTicks: pair.0, endTicks: pair.1), timestampFrequency: frequency) : nil
        }
    }
}

public final class CounterHeapPool: Sendable {
    public struct Configuration: Equatable, Sendable {
        public var slotsPerHeap: Int
        public var maxLiveHeaps: Int

        public static let standard = Self()

        public init(slotsPerHeap: Int = 64, maxLiveHeaps: Int = 28) {
            self.slotsPerHeap = max(slotsPerHeap, 2)
            self.maxLiveHeaps = max(maxLiveHeaps, 1)
        }
    }

    private struct State {
        var available: [any MTL4CounterHeap] = []
        var lent: Set<ObjectIdentifier> = []
    }

    private static let pools = Mutex<[ObjectIdentifier: CounterHeapPool]>([:])

    let device: any MTLDevice
    private let configuration: Configuration
    private let state = Mutex(State())

    public init(device: any MTLDevice, configuration: Configuration = .standard) {
        self.device = device
        self.configuration = configuration
    }

    public static func shared(for device: any MTLDevice) -> CounterHeapPool {
        pools.withLock { pools in
            let pool = pools[ObjectIdentifier(device)] ?? CounterHeapPool(device: device)
            pools[ObjectIdentifier(device)] = pool
            return pool
        }
    }

    public var liveCount: Int { state.withLock { held in held.available.count + held.lent.count } }

    public func acquire(slots: Int = 0) throws(RenderingError) -> any MTL4CounterHeap {
        try state.withLock { held throws(RenderingError) in
            let heap: any MTL4CounterHeap
            switch held.available.firstIndex(where: { $0.count >= slots }) {
            case let index?: heap = held.available.remove(at: index)
            case nil:
                held.available.removeFirst(min(held.available.count, max(0, held.available.count + held.lent.count + 1 - configuration.maxLiveHeaps)))
                try RenderingError.require(held.available.count + held.lent.count < configuration.maxLiveHeaps, .capacity(held.lent.count + 1, limit: configuration.maxLiveHeaps))
                heap = try RenderingError.bridging(as: { error in .creationFailed(.counterHeap, error) }) {
                    let descriptor = MTL4CounterHeapDescriptor()
                    (descriptor.type, descriptor.count) = (.timestamp, max(slots, configuration.slotsPerHeap))
                    return try device.makeCounterHeap(descriptor: descriptor)
                }
            }
            held.lent.insert(ObjectIdentifier(heap))
            return heap
        }
    }

    public func release(_ heap: any MTL4CounterHeap) {
        state.withLock { held in
            switch held.lent.remove(ObjectIdentifier(heap)) {
            case .some:
                heap.invalidateCounterRange(0..<heap.count)
                held.available.append(heap)
            case nil: ()
            }
        }
    }
}
