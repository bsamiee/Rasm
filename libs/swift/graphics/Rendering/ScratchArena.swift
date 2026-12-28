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
        public var initialCapacity: Int
        public var idleFrameRetention: Int

        public static let standard = Self()

        public init(initialCapacity: Int = 4_096, idleFrameRetention: Int = 60) {
            self.initialCapacity = max(initialCapacity, 1)
            self.idleFrameRetention = max(idleFrameRetention, 1)
        }
    }

    private struct Slab: Sendable {
        let buffer: any MTLBuffer
        let length: Int
        let address: MTLGPUAddress

        init(_ buffer: any MTLBuffer) {
            self.buffer = buffer
            length = buffer.length
            address = buffer.gpuAddress
        }

        func start(after end: Int, bytes: Int, alignment: Int) -> Int? {
            let start = end + Int((0 &- (address &+ UInt64(end))) & UInt64(alignment - 1))
            return bytes <= length - start ? start : nil
        }
    }

    private let device: any MTLDevice
    private let initialCapacity: Int
    private var slabs: FramePool<Int, Slab>
    private var active: (slab: Slab, end: Int)?

    public init(device: any MTLDevice, configuration: Configuration = .standard) {
        self.device = device
        initialCapacity = configuration.initialCapacity
        slabs = FramePool(idleFrames: configuration.idleFrameRetention)
    }

    public var buffers: [any MTLBuffer] { slabs.elements.map(\.buffer) }

    // --- [ALLOCATION]

    public mutating func allocate<Value: BitwiseCopyable>(_ value: borrowing Value, alignment: Int = MemoryLayout<Value>.alignment) throws(RenderingError) -> ScratchSlice {
        let slice = try reserve(MemoryLayout<Value>.stride, alignment: max(alignment, MemoryLayout<Value>.alignment))
        withUnsafeBytes(of: value) { source in unsafe slice.copy(source) }
        return slice
    }

    public mutating func allocate<Element: BitwiseCopyable>(_ values: Span<Element>, alignment: Int = MemoryLayout<Element>.alignment) throws(RenderingError) -> ScratchSlice {
        try allocate(bytes: unsafe values.bytes, alignment: max(alignment, MemoryLayout<Element>.alignment))
    }

    package mutating func allocate(bytes: RawSpan, alignment: Int) throws(RenderingError) -> ScratchSlice {
        let slice = try reserve(bytes.byteCount, alignment: alignment)
        bytes.withUnsafeBytes { source in unsafe slice.copy(source) }
        return slice
    }

    private mutating func reserve(_ byteCount: Int, alignment: Int) throws(RenderingError) -> ScratchSlice {
        let bytes = max(byteCount, 1)
        let limit = device.maxBufferLength
        let alignment = min(max(alignment, MemoryLayout<SIMD4<UInt32>>.alignment), limit).nextPowerOfTwo
        try RenderingError.require(bytes <= limit - alignment, .capacity(max(bytes, alignment), limit: limit))
        switch active.flatMap({ active in active.slab.start(after: active.end, bytes: bytes, alignment: alignment).map { (active.slab, $0) } }) {
        case (let slab, let start)?:
            active = (slab, start + bytes)
            return ScratchSlice(buffer: slab.buffer, offset: start, byteCount: byteCount)
        case nil:
            let next = min(active.map { active in 2 * active.slab.length } ?? initialCapacity, limit)
            let needed = bytes + alignment - 1
            let length = needed > next ? min(needed.nextPowerOfTwo, limit) : next
            let slab = try slabs.lend(length) { [device] () throws(RenderingError) in Slab(try device.buffer(of: UInt8.self, count: length, options: .storageModeShared, label: "Scratch")) }
            let start = slab.start(after: 0, bytes: bytes, alignment: alignment) ?? 0
            active = needed > next ? active : (slab, start + bytes)
            return ScratchSlice(buffer: slab.buffer, offset: start, byteCount: byteCount)
        }
    }

    // --- [FRAMES]

    public mutating func reset() {
        active = nil
        slabs.beginFrame()
    }

    mutating func discardFrame() { slabs.discardFrame() }

    mutating func removeAll() {
        active = nil
        slabs.removeAll()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ScratchSlice {
    @unsafe fileprivate func copy(_ source: UnsafeRawBufferPointer) {
        let destination = unsafe UnsafeMutableRawBufferPointer(start: buffer.contents().advanced(by: offset), count: source.count)
        unsafe destination.copyMemory(from: source)
    }
}
