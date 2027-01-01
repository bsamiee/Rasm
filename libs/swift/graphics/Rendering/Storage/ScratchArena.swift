internal import Encoding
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
    private var empty: (any MTLBuffer)?

    public init(device: any MTLDevice, configuration: Configuration = .standard) {
        self.device = device
        initialCapacity = min(max(configuration.initialCapacity, 1), device.maxBufferLength)
        slabs = FramePool(idleFrames: configuration.idleFrameRetention)
    }

    public var buffers: [any MTLBuffer] { slabs.elements }

    var touched: [any MTLBuffer] { slabs.lent }

    // --- [ALLOCATION]

    public mutating func allocate<Value: BitwiseCopyable>(_ value: borrowing Value, alignment: Int = MemoryLayout<Value>.alignment) throws(RenderingError) -> ScratchSlice {
        try allocate(Span(ofOne: value), alignment: alignment)
    }

    public mutating func allocate(_ bytes: RawSpan, alignment: Int = MemoryLayout<UInt8>.alignment) throws(RenderingError) -> ScratchSlice {
        try allocate(Span<UInt8>(viewing: bytes), alignment: alignment)
    }

    public mutating func allocate<Element: BitwiseCopyable>(_ values: Span<Element>, alignment: Int = MemoryLayout<Element>.alignment) throws(RenderingError) -> ScratchSlice {
        try RenderingError.require(alignment > 0, .parameters)
        let limit = device.maxBufferLength / MemoryLayout<Element>.stride
        try RenderingError.require(values.count <= limit, .capacity(values.count, limit: limit))
        let alignment = max(alignment, MemoryLayout<Element>.alignment, RecordArena.alignment).nextPowerOfTwo
        try RenderingError.require(alignment.nonzeroBitCount == 1 && alignment <= device.maxBufferLength, .capacity(alignment, limit: device.maxBufferLength))
        switch values.count {
        case 0:
            let slab = try (active?.slab ?? empty).value(orMaking: { () throws(RenderingError) in
                let buffer = try device.buffer(of: UInt8.self, count: 1, options: .storageModeShared)
                empty = buffer
                return buffer
            })
            return ScratchSlice(buffer: slab, offset: 0, byteCount: 0)
        default:
            let slice = try reserve(values.count * MemoryLayout<Element>.stride, alignment: alignment)
            unsafe RecordLayout.copy(values, into: UnsafeMutableRawBufferPointer(start: slice.buffer.contents().advanced(by: slice.offset), count: slice.byteCount))
            return slice
        }
    }

    private mutating func reserve(_ bytes: Int, alignment: Int) throws(RenderingError) -> ScratchSlice {
        let limit = device.maxBufferLength
        func offset(in buffer: any MTLBuffer, after end: Int) -> Int? {
            let room = buffer.length - end
            let padding = Int((0 &- (buffer.gpuAddress &+ UInt64(end))) & UInt64(alignment - 1))
            return bytes <= room && padding <= room - bytes && UInt64(buffer.length) <= MTLGPUAddress.max - buffer.gpuAddress ? end + padding : nil
        }
        let available = active.flatMap { place in offset(in: place.slab, after: place.end).map { (place.slab, $0) } }
        switch available {
        case (let slab, let start)?:
            active = (slab, start + bytes)
            return ScratchSlice(buffer: slab, offset: start, byteCount: bytes)
        case nil:
            let next = active.map { active in active.slab.length + min(active.slab.length, limit - active.slab.length) } ?? initialCapacity
            let needed = bytes + min(alignment - 1, limit - bytes)
            let length = needed > next ? min(needed.nextPowerOfTwo, limit) : next
            let slab = try slabs.lend(length) { [device] () throws(RenderingError) in try device.buffer(of: UInt8.self, count: length, options: .storageModeShared, label: "Scratch") }
            let start = try RenderingError.require(offset(in: slab, after: 0), or: .unmet(.capacity(bytes, limit: limit)))
            active = needed > next ? active : (slab, start + bytes)
            return ScratchSlice(buffer: slab, offset: start, byteCount: bytes)
        }
    }

    // --- [FRAMES]

    public mutating func reset() {
        active = nil
        slabs.beginFrame()
    }

    mutating func discardFrame() {
        (active, empty) = (nil, nil)
        slabs.discardFrame()
    }

    mutating func removeAll() {
        (active, empty) = (nil, nil)
        slabs.removeAll()
    }
}
