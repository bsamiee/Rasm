internal import Algorithms
@unsafe @preconcurrency public import Metal

// --- [MODELS] --------------------------------------------------------------------------

public struct ScratchSlice: Equatable, Sendable {
    public let buffer: any MTLBuffer
    public let offset: Int
    public let byteCount: Int

    public var binding: BufferBinding { byteCount == 0 ? .address(0) : .buffer(buffer, offset: offset) }

    public var gpuAddress: MTLGPUAddress { byteCount == 0 ? 0 : buffer.gpuAddress + UInt64(offset) }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.buffer === rhs.buffer && lhs.offset == rhs.offset && lhs.byteCount == rhs.byteCount }
}

private struct ScratchSlab: Sendable {
    let buffer: any MTLBuffer
    let length: Int
    let gpuAddress: MTLGPUAddress
    var lastUsedFrame: UInt64

    init(device: any MTLDevice, length: Int, index: Int, frame: UInt64) throws(RenderingError) {
        let buffer =
            switch device.makeBuffer(length: length, options: .storageModeShared) {
            case let allocated?: allocated
            case nil: throw .init(.unavailable(.buffer(bytes: length)))
            }
        buffer.label = "\(String(reflecting: Self.self)).\(index)"
        self.buffer = buffer
        self.length = buffer.length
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

    public struct Configuration: Equatable, Sendable {
        public var initialCapacity: Int
        public var idleFrameRetention: Int

        public static let standard = Self()

        public init(initialCapacity: Int = 4_096, idleFrameRetention: Int = 60) {
            self.initialCapacity = max(initialCapacity, 1)
            self.idleFrameRetention = max(idleFrameRetention, 1)
        }
    }

    private static let minimumConstantBufferAlignment = MemoryLayout<UInt32>.alignment

    // --- [STATE]

    private let device: any MTLDevice
    private let initialCapacity: Int
    private let maximumCapacity: Int
    private var slabs: [ScratchSlab] = []
    private var registeredSlabCount = 0
    private var frameSequence: UInt64 = 0
    private var activeIndex = 0
    private var activeOffset = 0
    private var modelHeap: (any MTLHeap)?

    public init(device: any MTLDevice, configuration: Configuration) { self.init(device: device, initialCapacity: configuration.initialCapacity) }

    public init(device: any MTLDevice, initialCapacity: Int = Configuration.standard.initialCapacity) {
        self.device = device
        let maximumCapacity = device.maxBufferLength
        self.maximumCapacity = maximumCapacity
        self.initialCapacity = min(max(initialCapacity, 1), maximumCapacity)
    }

    // --- [ALLOCATION]

    public var buffers: [any MTLBuffer] { slabs.map(\.buffer) }

    mutating func intermediatesHeap(for pipeline: any MTL4MachineLearningPipelineState) throws(RenderingError) -> any MTLHeap {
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
            case nil: throw .init(.unavailable(.heap(bytes: requested)))
            }
        }
    }

    public mutating func consumeUnregisteredBuffers() -> ArraySlice<any MTLBuffer> {
        let registered = exchange(&registeredSlabCount, with: slabs.count)
        return slabs[registered...].map(\.buffer)[...]
    }

    public mutating func allocate<T: BitwiseCopyable>(_ value: borrowing T, alignment: Int = MemoryLayout<T>.alignment) throws(RenderingError) -> ScratchSlice {
        let slice = try reserve(byteCount: MemoryLayout<T>.stride, alignment: max(alignment, MemoryLayout<T>.alignment))
        withUnsafeBytes(of: value) { source in unsafe copySharedBytes(source, into: slice.buffer, at: slice.offset) }
        return slice
    }

    public mutating func allocate<T: BitwiseCopyable>(_ values: Span<T>, alignment: Int = MemoryLayout<T>.alignment) throws(RenderingError) -> ScratchSlice {
        try allocate(bytes: unsafe values.bytes, alignment: max(alignment, MemoryLayout<T>.alignment))
    }

    package mutating func allocate(bytes: RawSpan, alignment: Int) throws(RenderingError) -> ScratchSlice {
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
        switch expired.ranges.count {
        case 0: return []
        default:
            let evicted = slabs[expired].map(\.buffer)
            let (registered, beforeActive) = expired.ranges.reduce((0, 0)) { counts, range in
                (counts.0 + max(0, min(range.upperBound, registeredSlabCount) - range.lowerBound), counts.1 + max(0, min(range.upperBound, activeIndex) - range.lowerBound))
            }
            registeredSlabCount -= registered
            activeIndex -= beforeActive
            slabs.removeSubranges(expired)
            return evicted
        }
    }

    private mutating func reserve(byteCount: Int, alignment: Int) throws(RenderingError) -> ScratchSlice {
        let alignedSize = max(byteCount, 1)
        let effectiveAlignment =
            switch nextPowerOfTwo(max(alignment, Self.minimumConstantBufferAlignment)) {
            case let rounded? where max(alignedSize, rounded) <= maximumCapacity: rounded
            default: throw .init(.unmet(.capacity(max(alignedSize, alignment), limit: maximumCapacity)))
            }
        let available = slabs.indices.dropFirst(activeIndex).firstNonNil { index -> (Int, Int)? in
            let start = index == activeIndex ? activeOffset : 0
            return slabs[index].offset(forByteCount: alignedSize, alignment: effectiveAlignment, startingAt: start).map { (index, $0) }
        }
        let (index, offset): (Int, Int)
        switch available {
        case let location?: (index, offset) = location
        case nil:
            let requiredCapacity = alignedSize + min(effectiveAlignment - 1, maximumCapacity - alignedSize)
            let nextCapacity =
                slabs.last.map { slab in
                    let length = slab.length
                    return length > maximumCapacity / 2 ? maximumCapacity : length * 2
                } ?? initialCapacity
            let capacity = max(nextCapacity, requiredCapacity)
            index = slabs.count
            let slab = try ScratchSlab(device: device, length: capacity, index: index, frame: frameSequence)
            offset =
                switch slab.offset(forByteCount: alignedSize, alignment: effectiveAlignment, startingAt: 0) {
                case let start?: start
                case nil: throw .init(.unmet(.capacity(alignedSize, limit: slab.length)))
                }
            slabs.append(slab)
        }
        slabs[index].lastUsedFrame = frameSequence
        activeIndex = index
        activeOffset = offset + alignedSize
        return ScratchSlice(buffer: slabs[index].buffer, offset: offset, byteCount: byteCount)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@unsafe internal func copySharedBytes(_ source: UnsafeRawBufferPointer, into buffer: any MTLBuffer, at offset: Int = 0) {
    let destination = unsafe UnsafeMutableRawBufferPointer(start: buffer.contents().advanced(by: offset), count: source.count)
    unsafe destination.copyMemory(from: source)
}

private func nextPowerOfTwo(_ value: Int) -> Int? {
    let shift = Int.bitWidth - (value - 1).leadingZeroBitCount
    return shift < Int.bitWidth - 1 ? 1 << shift : nil
}
