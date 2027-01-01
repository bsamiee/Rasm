internal import Algorithms
internal import Containers
internal import Encoding
@unsafe @preconcurrency internal import Metal
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

struct TextureKey: Hashable, Sendable {
    fileprivate struct Swizzle: Hashable, Sendable {
        let red: MTLTextureSwizzle
        let green: MTLTextureSwizzle
        let blue: MTLTextureSwizzle
        let alpha: MTLTextureSwizzle

        init(_ channels: MTLTextureSwizzleChannels) { (red, green, blue, alpha) = (channels.red, channels.green, channels.blue, channels.alpha) }

        var channels: MTLTextureSwizzleChannels { MTLTextureSwizzleChannels(red: red, green: green, blue: blue, alpha: alpha) }
    }

    let type: MTLTextureType
    let format: MTLPixelFormat
    let extent: SIMD3<Int>
    let counts: SIMD3<Int>
    let usage: UInt
    let options: UInt
    let compression: MTLTextureCompressionType
    let isOptimized: Bool
    let pageSize: MTLSparsePageSize
    private let swizzle: Swizzle

    init(_ descriptor: MTLTextureDescriptor) {
        type = descriptor.textureType
        format = descriptor.pixelFormat
        extent = SIMD3(descriptor.width, descriptor.height, descriptor.depth)
        counts = SIMD3(descriptor.mipmapLevelCount, descriptor.sampleCount, descriptor.arrayLength)
        usage = descriptor.usage.rawValue
        options = descriptor.resourceOptions.rawValue
        compression = descriptor.compressionType
        isOptimized = descriptor.allowGPUOptimizedContents
        pageSize = descriptor.placementSparsePageSize
        swizzle = Swizzle(descriptor.swizzle)
    }

    init(_ texture: any MTLTexture) {
        let descriptor = MTLTextureDescriptor()
        (descriptor.textureType, descriptor.pixelFormat, descriptor.swizzle) = (texture.textureType, texture.pixelFormat, texture.swizzle)
        (descriptor.width, descriptor.height, descriptor.depth) = (texture.width, texture.height, texture.depth)
        (descriptor.mipmapLevelCount, descriptor.sampleCount, descriptor.arrayLength) = (texture.mipmapLevelCount, texture.sampleCount, texture.arrayLength)
        (descriptor.resourceOptions, descriptor.usage) = (texture.resourceOptions, texture.usage)
        (descriptor.compressionType, descriptor.allowGPUOptimizedContents) = (texture.compressionType, texture.allowGPUOptimizedContents)
        self.init(descriptor)
    }

    fileprivate var descriptor: MTLTextureDescriptor {
        let descriptor = MTLTextureDescriptor()
        (descriptor.textureType, descriptor.pixelFormat) = (type, format)
        (descriptor.width, descriptor.height, descriptor.depth) = (extent.x, extent.y, extent.z)
        (descriptor.mipmapLevelCount, descriptor.sampleCount, descriptor.arrayLength) = (counts.x, counts.y, counts.z)
        (descriptor.usage, descriptor.resourceOptions) = (MTLTextureUsage(rawValue: usage), MTLResourceOptions(rawValue: options))
        (descriptor.compressionType, descriptor.allowGPUOptimizedContents, descriptor.placementSparsePageSize) = (compression, isOptimized, pageSize)
        descriptor.swizzle = swizzle.channels
        return descriptor
    }
}

struct TransientPool: ~Copyable, Sendable {
    private struct ViewKey: Hashable, Sendable {
        let texture: ObjectIdentifier
        let type: MTLTextureType
        let format: MTLPixelFormat
        let levels: Range<Int>
        let slices: Range<Int>
        let swizzle: TextureKey.Swizzle
        let minLOD: Float
    }

    let device: any MTLDevice
    private var buffers: FramePool<Int, any MTLBuffer>
    private var uploads: FramePool<Int, any MTLBuffer>
    private var textures: FramePool<TextureKey, any MTLTexture>
    private var views: FramePool<ViewKey, any MTLTexture>
    private var heaps: FramePool<Int, any MTLHeap>
    var planStorage = PlanStorage()
    var planIntervals: BoundedCache<UInt64, PlanIntervals>

    init(from pools: TransientLease.Pools) {
        device = pools.device
        let idleFrames = pools.idleFrames
        planIntervals = BoundedCache(capacity: pools.planIntervals)
        buffers = FramePool(idleFrames: idleFrames)
        uploads = FramePool(idleFrames: idleFrames)
        textures = FramePool(idleFrames: idleFrames)
        views = FramePool(idleFrames: idleFrames)
        heaps = FramePool(idleFrames: idleFrames)
    }

    mutating func buffer(length: Int, label: String?) throws(RenderingError) -> any MTLBuffer {
        let buffer = try buffers.lend(length: length, on: device, options: .storageModePrivate)
        buffer.label = label
        return buffer
    }

    mutating func buffer(copying bytes: [UInt8]) throws(RenderingError) -> any MTLBuffer { try buffer(copying: bytes.span.bytes) }

    mutating func buffer(copying bytes: RawSpan) throws(RenderingError) -> any MTLBuffer {
        let buffer = try uploads.lend(length: max(bytes.byteCount, 1), on: device, options: .storageModeShared)
        try unsafe buffer.withMutableBytes(length: bytes.byteCount) { destination in destination.updateAll(copying: bytes) }
        return buffer
    }

    mutating func texture(_ descriptor: MTLTextureDescriptor, label: String?) throws(RenderingError) -> any MTLTexture { try texture(TextureKey(descriptor), label: label) }

    mutating func texture(_ key: TextureKey, label: String?) throws(RenderingError) -> any MTLTexture {
        let texture = try textures.lend(key) { [device] () throws(RenderingError) in try device.texture(key.descriptor) }
        texture.label = label
        return texture
    }

    mutating func view(of texture: any MTLTexture, level: Int, plane: Int) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(0...texture.mipmapLevelCount ~= level && 0...texture.sliceCount ~= plane, .region)
        try RenderingError.require(plane == 0 || texture.textureType == .type2DArray, .textureType(.type2DArray))
        let descriptor = MTLTextureViewDescriptor()
        (descriptor.pixelFormat, descriptor.textureType) = (texture.pixelFormat, plane == 0 ? texture.textureType : .type2D)
        descriptor.levelRange = level == 0 ? 0..<texture.mipmapLevelCount : (level - 1)..<level
        descriptor.sliceRange = plane == 0 ? 0..<texture.sliceCount : (plane - 1)..<plane
        return try view(of: texture, descriptor)
    }

    mutating func view(of texture: any MTLTexture, _ descriptor: MTLTextureViewDescriptor) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(texture.device === device, .sameDevice)
        let (levels, slices) = (descriptor.levelRange, descriptor.sliceRange)
        try RenderingError.require(!levels.isEmpty && levels.lowerBound >= 0 && levels.upperBound <= texture.mipmapLevelCount, .region)
        try RenderingError.require(!slices.isEmpty && slices.lowerBound >= 0 && slices.upperBound <= texture.sliceCount, .region)
        try RenderingError.require(descriptor.minLOD.isFinite, .parameters)
        try RenderingError.require(descriptor.pixelFormat.layout.supports(descriptor.textureType, usage: texture.usage), .pixelFormat(descriptor.pixelFormat))
        let key = ViewKey(
            texture: ObjectIdentifier(texture), type: descriptor.textureType, format: descriptor.pixelFormat, levels: levels, slices: slices, swizzle: TextureKey.Swizzle(descriptor.swizzle),
            minLOD: descriptor.minLOD)
        return try views.lend(key, shared: true) { () throws(RenderingError) in
            try RenderingError.require(texture.newTextureView(with: descriptor), or: .unavailable(.texture(width: texture.width, height: texture.height)))
        }
    }

    mutating func intermediates(for pipeline: any MTL4MachineLearningPipelineState) throws(RenderingError) -> any MTLHeap {
        try RenderingError.require(pipeline.device === device, .sameDevice)
        let bytes = heaps.sharedCapacity(for: max(pipeline.intermediatesHeapSize, 1))
        return try heaps.lend(bytes, shared: true) { [device] () throws(RenderingError) in try device.heap(bytes: bytes) }
    }

    mutating func giveBack(_ resource: any MTLResource) {
        buffers.giveBack(resource)
        textures.giveBack(resource)
    }

    fileprivate mutating func children(of passes: [Pass]) throws(RenderingError) -> [Pass] {
        let earlier = (buffers, uploads, textures)
        do throws(RenderingError) { return try Pass.expanding(passes, in: &self) { plan, _ in [.plan(plan)] } } catch {
            (buffers, uploads, textures) = earlier
            throw error
        }
    }

    mutating func beginFrame(after frames: UInt64 = 1) {
        buffers.beginFrame(after: frames)
        uploads.beginFrame(after: frames)
        textures.beginFrame(after: frames)
        views.beginFrame(after: frames)
        heaps.beginFrame(after: frames)
    }

    mutating func discardFrame() {
        buffers.discardFrame()
        uploads.discardFrame()
        textures.discardFrame()
        views.discardFrame()
        heaps.discardFrame()
    }

    mutating func removeAll() {
        buffers.removeAll()
        uploads.removeAll()
        textures.removeAll()
        views.removeAll()
        heaps.removeAll()
        planStorage = PlanStorage()
        planIntervals.removeAll()
    }
}

final class TransientLease: Sendable {
    fileprivate final class Lent: Sendable {
        let pool: Mutex<TransientPool>

        init(_ pool: consuming sending TransientPool) { self.pool = Mutex(pool) }
    }

    final class Pools: Sendable {
        private struct State {
            var turn: UInt64 = 0
            var idle: [(lent: Lent, since: UInt64)] = []
        }

        let device: any MTLDevice
        let idleFrames: Int
        fileprivate let planIntervals: Int
        private let state = Mutex(State())

        init(device: any MTLDevice, idleFrames: Int, planIntervals: Int) { (self.device, self.idleFrames, self.planIntervals) = (device, max(1, idleFrames), planIntervals) }

        func lease() -> TransientLease {
            let entry = state.withLock { held in held.idle.popLast().map { entry in (lent: entry.lent, frames: (held.turn &- entry.since) + 1) } }
            let lent = entry?.lent ?? Lent(TransientPool(from: self))
            lent.pool.withLock { pool in pool.beginFrame(after: entry?.frames ?? 1) }
            return TransientLease(lent, from: self)
        }

        func submitted() {
            let retired = state.withLock { held in
                held.turn &+= 1
                let expired = held.idle.partitioningIndex { [turn = held.turn] entry in turn &- entry.since < UInt64(idleFrames) }
                let retired = Array(held.idle.prefix(expired))
                held.idle.removeFirst(expired)
                return retired
            }
            extendLifetime(retired)
        }

        fileprivate func take(back lent: Lent) { state.withLock { held in held.idle.append((lent, held.turn)) } }

        func removeAll() { extendLifetime(state.withLock { held in exchange(&held.idle, with: []) }) }
    }

    private let lent: Lent
    private let pools: Pools
    private let accepted = Atomic(false)

    fileprivate init(_ lent: Lent, from pools: Pools) {
        self.lent = lent
        self.pools = pools
    }

    deinit {
        let abandoned = accepted.load(ordering: .acquiring) ? nil : lent
        abandoned?.pool.withLock { pool in pool.discardFrame() }
        pools.take(back: lent)
    }

    func submitted() { accepted.store(true, ordering: .releasing) }

    func place(_ passes: [Pass], changing plans: inout PlanChanges, history: FrameHistory, library: Pass.Library) throws(RenderingError) -> [Pass] {
        try lent.pool.withLock { pool throws(RenderingError) in try Pass.placing(passes, in: &pool, changing: &plans, history: history, library: library) }
    }

    func children(of passes: [Pass]) throws(RenderingError) -> [Pass] { try lent.pool.withLock { pool throws(RenderingError) in try pool.children(of: passes) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FramePool where Key == Int, Element == any MTLBuffer {
    fileprivate mutating func lend(length: Int, on device: any MTLDevice, options: MTLResourceOptions) throws(RenderingError) -> Element {
        let bytes = try device.bufferLength(of: UInt8.self, count: length)
        let rounded = min(bytes.nextPowerOfTwo, device.maxBufferLength)
        return try lend(rounded) { () throws(RenderingError) in try device.buffer(of: UInt8.self, count: rounded, options: options) }
    }
}

extension Int { var nextPowerOfTwo: Self { Int(clamping: UInt(1) << (Self.bitWidth - (Swift.max(self, 1) - 1).leadingZeroBitCount)) } }
