@unsafe @preconcurrency public import Metal

// --- [MODELS] --------------------------------------------------------------------------

public struct ScratchSlice: Equatable, Sendable {
    public let gpuAddress: MTLGPUAddress
    public let byteCount: Int

    public init(gpuAddress: MTLGPUAddress, byteCount: Int) {
        self.gpuAddress = gpuAddress
        self.byteCount = byteCount
    }
}

private struct ScratchSlab: Sendable {
    let buffer: any MTLBuffer
    let length: Int
    let gpuAddress: MTLGPUAddress

    init(device: any MTLDevice, length: Int) throws(MetalPipelineError) {
        guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else {
            throw MetalPipelineError(subject: "ScratchSlab", reason: .resourceCreationFailed("MTLBuffer (\(length) bytes)"))
        }
        self.buffer = buffer
        self.length = length
        self.gpuAddress = buffer.gpuAddress
    }

    @unsafe
    func write<T: BitwiseCopyable>(_ value: borrowing T, at offset: Int) {
        withUnsafeBytes(of: value) { source in
            unsafe copySharedBytes(source, into: buffer, at: offset)
        }
    }

    @unsafe
    func write<T: BitwiseCopyable>(_ values: Span<T>, at offset: Int) {
        values.withUnsafeBytes { source in
            unsafe copySharedBytes(source, into: buffer, at: offset)
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public struct ScratchArena: ~Copyable, Sendable {
    // --- [CONSTANTS]

    private static let minimumAlignment = 16
    private static let defaultInitialCapacity = 4_096

    // --- [STATE]

    private let device: any MTLDevice
    private var slabs: [ScratchSlab] = []
    private var activeIndex = 0
    private var activeOffset = 0
    private var highWaterCapacity: Int

    public init(device: any MTLDevice, initialCapacity: Int = 4_096) {
        self.device = device
        self.highWaterCapacity = max(initialCapacity, Self.defaultInitialCapacity)
    }

    // --- [ALLOCATION]

    public var buffers: [any MTLBuffer] {
        slabs.map(\.buffer)
    }

    public mutating func allocate<T: BitwiseCopyable>(
        _ value: borrowing T,
        alignment: Int = MemoryLayout<T>.alignment,
    ) throws(MetalPipelineError) -> ScratchSlice {
        let byteCount = MemoryLayout<T>.stride
        let (slabIndex, offset) = try reserve(byteCount: byteCount, alignment: alignment)
        unsafe slabs[slabIndex].write(value, at: offset)
        return ScratchSlice(gpuAddress: slabs[slabIndex].gpuAddress + UInt64(offset), byteCount: byteCount)
    }

    public mutating func allocate<T: BitwiseCopyable>(
        _ values: Span<T>,
        alignment: Int = MemoryLayout<T>.alignment,
    ) throws(MetalPipelineError) -> ScratchSlice {
        let byteCount = values.count * MemoryLayout<T>.stride
        guard byteCount > 0 else {
            return ScratchSlice(gpuAddress: 0, byteCount: 0)
        }
        let (slabIndex, offset) = try reserve(byteCount: byteCount, alignment: alignment)
        unsafe slabs[slabIndex].write(values, at: offset)
        return ScratchSlice(gpuAddress: slabs[slabIndex].gpuAddress + UInt64(offset), byteCount: byteCount)
    }

    public mutating func reset() {
        activeIndex = 0
        activeOffset = 0
    }

    private mutating func reserve(byteCount: Int, alignment: Int) throws(MetalPipelineError) -> (slabIndex: Int, offset: Int) {
        let effectiveAlignment = nextPowerOfTwo(max(alignment, Self.minimumAlignment))
        let alignedSize = max(byteCount, 1)
        if activeIndex < slabs.count {
            let aligned = alignUp(activeOffset, to: effectiveAlignment)
            if aligned + alignedSize <= slabs[activeIndex].length {
                activeOffset = aligned + alignedSize
                return (activeIndex, aligned)
            }
            if let candidateIndex = slabs[(activeIndex + 1)...].firstIndex(where: { slab in slab.length >= alignedSize }) {
                activeIndex = candidateIndex
                activeOffset = alignedSize
                return (candidateIndex, 0)
            }
        }
        let nextCapacity = max(highWaterCapacity, alignedSize)
        highWaterCapacity = nextCapacity * 2
        let newSlab = try ScratchSlab(device: device, length: nextCapacity)
        slabs.append(newSlab)
        let index = slabs.count - 1
        activeIndex = index
        activeOffset = alignedSize
        return (index, 0)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@unsafe
internal func copySharedBytes(_ source: UnsafeRawBufferPointer, into buffer: any MTLBuffer, at offset: Int = 0) {
    if let base = source.baseAddress, unsafe !source.isEmpty {
        unsafe buffer.contents().advanced(by: offset).copyMemory(from: base, byteCount: source.count)
    }
}

private func nextPowerOfTwo(_ value: Int) -> Int {
    guard value > 1 else { return 1 }
    let shift = Int.bitWidth - (value - 1).leadingZeroBitCount
    return 1 << min(shift, Int.bitWidth - 2)
}

private func alignUp(_ value: Int, to alignment: Int) -> Int {
    (value + alignment - 1) & ~(alignment - 1)
}
