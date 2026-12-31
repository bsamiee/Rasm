@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

public struct ScratchSlice: Equatable, Sendable {
    public let buffer: any MTLBuffer
    public let offset: Int
    public let byteCount: Int

    public var binding: BufferBinding { byteCount == 0 ? .address(0) : .buffer(buffer, offset: offset) }
    public var gpuAddress: MTLGPUAddress { byteCount == 0 ? 0 : buffer.gpuAddress + UInt64(offset) }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.buffer === rhs.buffer && lhs.offset == rhs.offset && lhs.byteCount == rhs.byteCount }
}

public struct ScratchArena: ~Copyable, Sendable {
    public struct Configuration: Equatable, Sendable {
        public static let standard = Self()

        public var initialCapacity: Int
        public var idleFrameRetention: Int

        public init(initialCapacity: Int = 4_096, idleFrameRetention: Int = 60) {
            self.initialCapacity = max(initialCapacity, 1)
            self.idleFrameRetention = max(idleFrameRetention, 1)
        }
    }

    private let device: any MTLDevice
    private let initialCapacity: Int
    private var slabs: FramePool<Int, any MTLBuffer>
    private var active: (slab: any MTLBuffer, end: Int)?

    public init(device: any MTLDevice, configuration: Configuration = .standard) {
        self.device = device
        initialCapacity = configuration.initialCapacity
        slabs = FramePool(idleFrames: configuration.idleFrameRetention)
    }

    public var buffers: [any MTLBuffer] { slabs.elements }

    var touched: [any MTLBuffer] { slabs.lent }

    // --- [ALLOCATION]

    public mutating func allocate<Value: BitwiseCopyable>(_ value: borrowing Value, alignment: Int = MemoryLayout<Value>.alignment) throws(RenderingError) -> ScratchSlice {
        try allocate(Span(ofOne: value), alignment: alignment)
    }

    public mutating func allocate<Element: BitwiseCopyable>(_ values: Span<Element>, alignment: Int = MemoryLayout<Element>.alignment) throws(RenderingError) -> ScratchSlice {
        try RenderingError.require(alignment > 0 && alignment.nonzeroBitCount == 1, .parameters)
        let limit = device.maxBufferLength / MemoryLayout<Element>.stride
        try RenderingError.require(values.count <= limit, .capacity(values.count, limit: limit))
        let slice = try reserve(values.count * MemoryLayout<Element>.stride, alignment: max(alignment, MemoryLayout<Element>.alignment))
        unsafe RecordLayout.copy(values, into: UnsafeMutableRawBufferPointer(start: slice.buffer.contents().advanced(by: slice.offset), count: slice.byteCount))
        return slice
    }

    private mutating func reserve(_ byteCount: Int, alignment: Int) throws(RenderingError) -> ScratchSlice {
        let bytes = max(byteCount, 1)
        let limit = device.maxBufferLength
        let alignment = max(alignment, MemoryLayout<SIMD4<UInt32>>.alignment)
        try RenderingError.require(bytes <= limit - (alignment - 1), .capacity(max(bytes, alignment), limit: limit))
        func offset(in buffer: any MTLBuffer, after end: Int) -> Int { end + Int((0 &- (buffer.gpuAddress &+ UInt64(end))) & UInt64(alignment - 1)) }
        switch active.map({ ($0.slab, offset(in: $0.slab, after: $0.end)) }) {
        case (let slab, let start)? where bytes <= slab.length - start:
            active = (slab, start + bytes)
            return ScratchSlice(buffer: slab, offset: start, byteCount: byteCount)
        default:
            let next = active.map { active in active.slab.length + min(active.slab.length, limit - active.slab.length) } ?? min(initialCapacity, limit)
            let needed = bytes + (alignment - 1)
            let length = needed > next ? min(needed.nextPowerOfTwo, limit) : next
            let slab = try slabs.lend(length) { [device] () throws(RenderingError) in try device.buffer(of: UInt8.self, count: length, options: .storageModeShared, label: "Scratch") }
            let start = offset(in: slab, after: 0)
            active = needed > next ? active : (slab, start + bytes)
            return ScratchSlice(buffer: slab, offset: start, byteCount: byteCount)
        }
    }

    // --- [FRAMES]

    public mutating func reset() {
        active = nil
        slabs.beginFrame()
    }

    mutating func discardFrame() {
        active = nil
        slabs.discardFrame()
    }

    mutating func removeAll() {
        active = nil
        slabs.removeAll()
    }
}
