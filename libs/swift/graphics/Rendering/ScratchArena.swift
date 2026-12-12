internal import Algorithms
public import Encoding
@unsafe @preconcurrency public import Metal

// --- [MODELS] --------------------------------------------------------------------------

public struct ScratchSlice: Equatable, Sendable {
    public let buffer: any MTLBuffer
    public let offset: Int
    public let byteCount: Int

    public var binding: BufferBinding { .buffer(buffer, offset: offset) }

    public var gpuAddress: MTLGPUAddress { byteCount == 0 ? 0 : buffer.gpuAddress + UInt64(offset) }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.buffer === rhs.buffer && lhs.offset == rhs.offset && lhs.byteCount == rhs.byteCount }
}

private struct ScratchSlab: Sendable {
    let buffer: any MTLBuffer
    let length: Int
    let gpuAddress: MTLGPUAddress
    var lastUsedFrame: UInt64

    init(device: any MTLDevice, length: Int, index: Int, frame: UInt64) throws(DomainError<MetalPipelineReason>) {
        let buffer =
            switch device.makeBuffer(length: length, options: .storageModeShared) {
            case let allocated?: allocated
            case nil: throw .init(subject: "ScratchSlab", reason: .resourceCreationFailed("MTLBuffer (\(length) bytes)"))
            }
        buffer.label = "\(String(reflecting: Self.self)).\(index)"
        self.buffer = buffer
        self.length = length
        self.gpuAddress = buffer.gpuAddress
        self.lastUsedFrame = frame
    }

    func offset(forByteCount byteCount: Int, alignment: Int, startingAt start: Int) -> Int? {
        let padding = Int((0 &- gpuAddress &- UInt64(start)) & UInt64(alignment - 1))
        return byteCount <= length - start - padding ? start + padding : nil
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public struct ScratchArena: ~Copyable, Sendable {
    // --- [CONSTANTS]

    private static let minimumAlignment = 16
    private static let defaultInitialCapacity = 4_096

    // --- [STATE]

    private let device: any MTLDevice
    private let initialCapacity: Int
    private let maximumCapacity: Int
    private var slabs: [ScratchSlab] = []
    private var slabBuffers: [any MTLBuffer] = []
    private var registeredSlabCount = 0
    private var frameSequence: UInt64 = 0
    private var activeIndex = 0
    private var activeOffset = 0
    private var highWaterCapacity: Int
    private var modelHeap: (any MTLHeap)?

    public init(device: any MTLDevice, initialCapacity: Int = 4_096) {
        self.device = device
        let maximumCapacity = device.maxBufferLength
        self.maximumCapacity = maximumCapacity
        let capacity = min(max(initialCapacity, Self.defaultInitialCapacity), maximumCapacity)
        self.initialCapacity = capacity
        self.highWaterCapacity = capacity
    }

    // --- [ALLOCATION]

    public var buffers: [any MTLBuffer] { slabBuffers }

    mutating func intermediatesHeap(for pipeline: any MTL4MachineLearningPipelineState) throws(DomainError<MetalPipelineReason>) -> any MTLHeap {
        let requested = max(pipeline.intermediatesHeapSize, 1)
        switch modelHeap {
        case let heap? where heap.size >= requested: return heap
        default:
            let descriptor = MTLHeapDescriptor()
            descriptor.type = .placement
            descriptor.storageMode = .private
            descriptor.size = requested
            switch device.makeHeap(descriptor: descriptor) {
            case let heap?:
                modelHeap = heap
                return heap
            case nil: throw .init(subject: pipeline.label ?? "Model", reason: .resourceCreationFailed("Model intermediates heap"))
            }
        }
    }

    public mutating func consumeUnregisteredBuffers() -> ArraySlice<any MTLBuffer> {
        let registered = exchange(&registeredSlabCount, with: slabBuffers.count)
        return registered == slabBuffers.count ? [] : slabBuffers[registered...]
    }

    public mutating func allocate<T: BitwiseCopyable>(_ value: borrowing T, alignment: Int = MemoryLayout<T>.alignment) throws(DomainError<MetalPipelineReason>) -> ScratchSlice {
        let slice = try reserve(byteCount: MemoryLayout<T>.stride, alignment: alignment)
        withUnsafeBytes(of: value) { source in unsafe copySharedBytes(source, into: slice.buffer, at: slice.offset) }
        return slice
    }

    public mutating func allocate<T: BitwiseCopyable>(_ values: Span<T>, alignment: Int = MemoryLayout<T>.alignment) throws(DomainError<MetalPipelineReason>) -> ScratchSlice {
        let (byteCount, overflow) = values.count.multipliedReportingOverflow(by: MemoryLayout<T>.stride)
        guard !overflow else { throw .init(subject: "ScratchArena", reason: .resourceCreationFailed("Scratch span byte count overflow")) }
        let slice = try reserve(byteCount: byteCount, alignment: alignment)
        values.withUnsafeBytes { source in unsafe copySharedBytes(source, into: slice.buffer, at: slice.offset) }
        return slice
    }

    package mutating func allocate(bytes: RawSpan, alignment: Int) throws(DomainError<MetalPipelineReason>) -> ScratchSlice {
        let slice = try reserve(byteCount: bytes.byteCount, alignment: alignment)
        bytes.withUnsafeBytes { source in unsafe copySharedBytes(source, into: slice.buffer, at: slice.offset) }
        return slice
    }

    public mutating func reset() {
        activeIndex = 0
        activeOffset = 0
        frameSequence &+= 1
    }

    public mutating func trimUnusedSlabs(afterIdleFrames idleFrames: Int) -> [any MTLBuffer] {
        let threshold = UInt64(max(idleFrames, 1))
        let expired = slabs.indices { slab in frameSequence &- slab.lastUsedFrame >= threshold }
        guard !expired.isEmpty else { return [] }
        let evicted = Array(slabBuffers[expired])
        let evictedRegisteredCount = expired.ranges.reduce(0) { count, range in count + max(0, min(range.upperBound, registeredSlabCount) - range.lowerBound) }
        let evictedBeforeActive = expired.ranges.reduce(0) { count, range in count + max(0, min(range.upperBound, activeIndex) - range.lowerBound) }
        registeredSlabCount -= evictedRegisteredCount
        activeIndex -= evictedBeforeActive
        slabs.removeSubranges(expired)
        slabBuffers.removeSubranges(expired)
        highWaterCapacity = slabs.last.map { slab in grownCapacity(after: slab.length) } ?? initialCapacity
        return evicted
    }

    private func grownCapacity(after capacity: Int) -> Int {
        let (doubled, overflow) = capacity.multipliedReportingOverflow(by: 2)
        return overflow ? maximumCapacity : min(doubled, maximumCapacity)
    }

    private mutating func reserve(byteCount: Int, alignment: Int) throws(DomainError<MetalPipelineReason>) -> ScratchSlice {
        let alignedSize = max(byteCount, 1)
        guard alignedSize <= maximumCapacity, let effectiveAlignment = nextPowerOfTwo(max(alignment, Self.minimumAlignment)), effectiveAlignment <= maximumCapacity else {
            throw .init(subject: "ScratchArena", reason: .resourceCreationFailed("Scratch allocation exceeds supported buffer size or alignment"))
        }
        let available = slabs.indices.dropFirst(activeIndex).firstNonNil { index -> (Int, Int)? in
            let start = index == activeIndex ? activeOffset : 0
            return slabs[index].offset(forByteCount: alignedSize, alignment: effectiveAlignment, startingAt: start).map { (index, $0) }
        }
        let (index, offset): (Int, Int)
        switch available {
        case let location?: (index, offset) = location
        case nil:
            let (requiredCapacity, overflow) = alignedSize.addingReportingOverflow(effectiveAlignment - 1)
            let capacity = overflow ? maximumCapacity : min(max(highWaterCapacity, requiredCapacity), maximumCapacity)
            index = slabs.count
            let slab = try ScratchSlab(device: device, length: capacity, index: index, frame: frameSequence)
            guard let start = slab.offset(forByteCount: alignedSize, alignment: effectiveAlignment, startingAt: 0) else {
                throw .init(subject: "ScratchArena", reason: .resourceCreationFailed("Scratch allocation cannot fit an aligned buffer"))
            }
            offset = start
            highWaterCapacity = grownCapacity(after: capacity)
            slabs.append(slab)
            slabBuffers.append(slab.buffer)
        }
        slabs[index].lastUsedFrame = frameSequence
        activeIndex = index
        activeOffset = offset + alignedSize
        return ScratchSlice(buffer: slabs[index].buffer, offset: offset, byteCount: byteCount)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@unsafe internal func copySharedBytes(_ source: UnsafeRawBufferPointer, into buffer: any MTLBuffer, at offset: Int = 0) {
    if let base = source.baseAddress, unsafe !source.isEmpty { unsafe buffer.contents().advanced(by: offset).copyMemory(from: base, byteCount: source.count) }
}

private func nextPowerOfTwo(_ value: Int) -> Int? {
    let shift = Int.bitWidth - (value - 1).leadingZeroBitCount
    return shift < Int.bitWidth - 1 ? 1 << shift : nil
}
