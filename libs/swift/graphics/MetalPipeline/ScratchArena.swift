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
    var lastUsedFrame: UInt64

    init(device: any MTLDevice, length: Int, index: Int, frame: UInt64) throws(MetalPipelineError) {
        guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else {
            throw MetalPipelineError(subject: "ScratchSlab", reason: .resourceCreationFailed("MTLBuffer (\(length) bytes)"))
        }
        buffer.label = "Rasm.ScratchArena.Slab.\(index)"
        self.buffer = buffer
        self.length = length
        self.gpuAddress = buffer.gpuAddress
        self.lastUsedFrame = frame
    }

    func offset(forByteCount byteCount: Int, alignment: Int, startingAt start: Int) -> Int? {
        let padding = Int((0 &- gpuAddress &- UInt64(start)) & UInt64(alignment - 1))
        guard padding <= length - start, byteCount <= length - start - padding else { return nil }
        return start + padding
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
    private let initialCapacity: Int
    private let maximumCapacity: Int
    private var slabs: [ScratchSlab] = []
    private var slabBuffers: [any MTLBuffer] = []
    private var registeredSlabCount = 0
    private var frameSequence: UInt64 = 0
    private var activeIndex = 0
    private var activeOffset = 0
    private var highWaterCapacity: Int

    public init(device: any MTLDevice, initialCapacity: Int = 4_096) {
        self.device = device
        let maximumCapacity = device.maxBufferLength
        self.maximumCapacity = maximumCapacity
        let capacity = min(max(initialCapacity, Self.defaultInitialCapacity), maximumCapacity)
        self.initialCapacity = capacity
        self.highWaterCapacity = capacity
    }

    // --- [ALLOCATION]

    public var buffers: [any MTLBuffer] {
        slabBuffers
    }

    public mutating func consumeUnregisteredBuffers() -> ArraySlice<any MTLBuffer> {
        guard registeredSlabCount < slabBuffers.count else { return [] }
        let unregistered = slabBuffers[registeredSlabCount...]
        registeredSlabCount = slabBuffers.count
        return unregistered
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
        let (byteCount, overflow) = values.count.multipliedReportingOverflow(by: MemoryLayout<T>.stride)
        guard !overflow else {
            throw MetalPipelineError(subject: "ScratchArena", reason: .resourceCreationFailed("Scratch span byte count overflow"))
        }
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
        frameSequence &+= 1
    }

    public mutating func trimUnusedSlabs(afterIdleFrames idleFrames: Int) -> [any MTLBuffer] {
        let threshold = UInt64(max(idleFrames, 1))
        let expired = slabs.indices { slab in frameSequence &- slab.lastUsedFrame >= threshold }
        guard !expired.isEmpty else { return [] }
        let evicted = Array(slabBuffers[expired])
        let evictedRegisteredCount = expired.ranges.reduce(0) { count, range in
            count + max(0, min(range.upperBound, registeredSlabCount) - range.lowerBound)
        }
        let evictedBeforeActive = expired.ranges.reduce(0) { count, range in
            count + max(0, min(range.upperBound, activeIndex) - range.lowerBound)
        }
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

    private mutating func reserve(byteCount: Int, alignment: Int) throws(MetalPipelineError) -> (slabIndex: Int, offset: Int) {
        let alignedSize = max(byteCount, 1)
        guard alignedSize <= maximumCapacity,
            let effectiveAlignment = nextPowerOfTwo(max(alignment, Self.minimumAlignment)),
            effectiveAlignment <= maximumCapacity
        else {
            throw MetalPipelineError(subject: "ScratchArena", reason: .resourceCreationFailed("Scratch allocation exceeds supported buffer size or alignment"))
        }
        for index in slabs.indices.dropFirst(activeIndex) {
            let start = index == activeIndex ? activeOffset : 0
            guard let offset = slabs[index].offset(forByteCount: alignedSize, alignment: effectiveAlignment, startingAt: start) else { continue }
            slabs[index].lastUsedFrame = frameSequence
            activeIndex = index
            activeOffset = offset + alignedSize
            return (index, offset)
        }
        let (requiredCapacity, overflow) = alignedSize.addingReportingOverflow(effectiveAlignment - 1)
        let nextCapacity = overflow ? maximumCapacity : min(max(highWaterCapacity, requiredCapacity), maximumCapacity)
        let index = slabs.count
        let newSlab = try ScratchSlab(device: device, length: nextCapacity, index: index, frame: frameSequence)
        guard let offset = newSlab.offset(forByteCount: alignedSize, alignment: effectiveAlignment, startingAt: 0) else {
            throw MetalPipelineError(subject: "ScratchArena", reason: .resourceCreationFailed("Scratch allocation cannot fit an aligned buffer"))
        }
        highWaterCapacity = grownCapacity(after: nextCapacity)
        slabs.append(newSlab)
        slabBuffers.append(newSlab.buffer)
        activeIndex = index
        activeOffset = offset + alignedSize
        return (index, offset)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@unsafe
internal func copySharedBytes(_ source: UnsafeRawBufferPointer, into buffer: any MTLBuffer, at offset: Int = 0) {
    if let base = source.baseAddress, unsafe !source.isEmpty {
        unsafe buffer.contents().advanced(by: offset).copyMemory(from: base, byteCount: source.count)
    }
}

private func nextPowerOfTwo(_ value: Int) -> Int? {
    guard value > 1 else { return 1 }
    let shift = Int.bitWidth - (value - 1).leadingZeroBitCount
    return shift < Int.bitWidth - 1 ? 1 << shift : nil
}
