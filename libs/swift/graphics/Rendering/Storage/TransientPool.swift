internal import Algorithms
internal import Containers
internal import Encoding
@unsafe @preconcurrency internal import Metal
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

struct TextureKey: Hashable, Sendable {
    let type: MTLTextureType
    let format: MTLPixelFormat
    let extent: SIMD3<Int>
    let counts: SIMD3<Int>
    let usage: UInt
    let options: UInt
    let compression: MTLTextureCompressionType
    let isOptimized: Bool
    let pageSize: MTLSparsePageSize
    let channels: SIMD4<UInt8>

    init(_ descriptor: MTLTextureDescriptor) {
        let swizzle = descriptor.swizzle
        type = descriptor.textureType
        format = descriptor.pixelFormat
        extent = SIMD3(descriptor.width, descriptor.height, descriptor.depth)
        counts = SIMD3(descriptor.mipmapLevelCount, descriptor.sampleCount, descriptor.arrayLength)
        usage = descriptor.usage.rawValue
        options = descriptor.resourceOptions.rawValue
        compression = descriptor.compressionType
        isOptimized = descriptor.allowGPUOptimizedContents
        pageSize = descriptor.placementSparsePageSize
        channels = SIMD4(swizzle.red.rawValue, swizzle.green.rawValue, swizzle.blue.rawValue, swizzle.alpha.rawValue)
    }

    init(_ texture: any MTLTexture) {
        let descriptor = MTLTextureDescriptor()
        (descriptor.textureType, descriptor.pixelFormat, descriptor.swizzle) = (texture.textureType, texture.pixelFormat, texture.swizzle)
        (descriptor.width, descriptor.height, descriptor.depth) = (texture.width, texture.height, texture.depth)
        (descriptor.mipmapLevelCount, descriptor.sampleCount, descriptor.arrayLength) = (texture.mipmapLevelCount, texture.sampleCount, texture.arrayLength)
        self.init(descriptor)
    }

    fileprivate var descriptor: MTLTextureDescriptor {
        let descriptor = MTLTextureDescriptor()
        (descriptor.textureType, descriptor.pixelFormat) = (type, format)
        (descriptor.width, descriptor.height, descriptor.depth) = (extent.x, extent.y, extent.z)
        (descriptor.mipmapLevelCount, descriptor.sampleCount, descriptor.arrayLength) = (counts.x, counts.y, counts.z)
        (descriptor.usage, descriptor.resourceOptions) = (MTLTextureUsage(rawValue: usage), MTLResourceOptions(rawValue: options))
        (descriptor.compressionType, descriptor.allowGPUOptimizedContents, descriptor.placementSparsePageSize) = (compression, isOptimized, pageSize)
        let sides = [channels.x, channels.y, channels.z, channels.w].compactMap(MTLTextureSwizzle.init)
        descriptor.swizzle = MTLTextureSwizzleChannels(red: sides[0], green: sides[1], blue: sides[2], alpha: sides[3])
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
        let channels: SIMD4<UInt8>
        let minLOD: Float
    }

    let device: any MTLDevice
    private var buffers: FramePool<Int, any MTLBuffer>
    private var uploads: FramePool<Int, any MTLBuffer>
    private var textures: FramePool<TextureKey, any MTLTexture>
    private var views: FramePool<ViewKey, any MTLTexture>
    private var heaps: FramePool<Int, any MTLHeap>
    var planStorage = PlanStorage()
    var planIntervals = BoundedCache<UInt64, PlanIntervals>(capacity: 64)

    init(device: any MTLDevice, idleFrames: Int) {
        self.device = device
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

    mutating func buffer(copying bytes: [UInt8]) throws(RenderingError) -> any MTLBuffer {
        let buffer = try uploads.lend(length: max(bytes.count, 1), on: device, options: .storageModeShared)
        unsafe RecordLayout.copy(bytes.span, into: UnsafeMutableRawBufferPointer(start: buffer.contents(), count: bytes.count))
        return buffer
    }

    mutating func texture(_ descriptor: MTLTextureDescriptor, label: String?) throws(RenderingError) -> any MTLTexture { try texture(TextureKey(descriptor), label: label) }

    mutating func texture(_ key: TextureKey, label: String?) throws(RenderingError) -> any MTLTexture {
        let texture = try textures.lend(key) { [device] () throws(RenderingError) in try device.texture(key.descriptor) }
        texture.label = label
        return texture
    }

    mutating func view(of texture: any MTLTexture, level: Int, plane: Int) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(plane == 0 || texture.textureType == .type2DArray, .textureType(.type2DArray))
        let descriptor = MTLTextureViewDescriptor()
        (descriptor.pixelFormat, descriptor.textureType) = (texture.pixelFormat, plane == 0 ? texture.textureType : .type2D)
        descriptor.levelRange = level == 0 ? 0..<texture.mipmapLevelCount : (level - 1)..<level
        descriptor.sliceRange = plane == 0 ? 0..<texture.sliceCount : (plane - 1)..<plane
        return try view(of: texture, descriptor)
    }

    mutating func view(of texture: any MTLTexture, _ descriptor: MTLTextureViewDescriptor) throws(RenderingError) -> any MTLTexture {
        let (levels, slices, swizzle) = (descriptor.levelRange, descriptor.sliceRange, descriptor.swizzle)
        try RenderingError.require(levels.lowerBound >= 0 && levels.upperBound <= texture.mipmapLevelCount && slices.lowerBound >= 0 && slices.upperBound <= texture.sliceCount, .region)
        let key = ViewKey(
            texture: ObjectIdentifier(texture), type: descriptor.textureType, format: descriptor.pixelFormat, levels: levels, slices: slices,
            channels: SIMD4(swizzle.red.rawValue, swizzle.green.rawValue, swizzle.blue.rawValue, swizzle.alpha.rawValue), minLOD: descriptor.minLOD)
        return try views.lend(key, shared: true) { () throws(RenderingError) in
            try RenderingError.require(texture.newTextureView(with: descriptor), or: .unavailable(.texture(width: texture.width, height: texture.height)))
        }
    }

    mutating func giveBack(_ resource: any MTLResource) {
        buffers.giveBack(resource)
        textures.giveBack(resource)
    }

    mutating func intermediates(for pipeline: any MTL4MachineLearningPipelineState) throws(RenderingError) -> any MTLHeap {
        let bytes = max(pipeline.intermediatesHeapSize, 1)
        return try heaps.lend(bytes, shared: true) { [device] () throws(RenderingError) in try device.heap(bytes: bytes) }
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

        private let device: any MTLDevice
        private let idleFrames: Int
        private let state = Mutex(State())

        init(device: any MTLDevice, idleFrames: Int) { (self.device, self.idleFrames) = (device, idleFrames) }

        func lease() -> TransientLease {
            let (entry, retired) = state.withLock { held in
                held.turn += 1
                let expired = held.idle.partitioningIndex { [turn = held.turn] entry in turn - entry.since <= UInt64(idleFrames) }
                let retired = Array(held.idle.prefix(expired))
                held.idle.removeFirst(expired)
                return (held.idle.popLast().map { entry in (lent: entry.lent, frames: held.turn - entry.since) }, retired)
            }
            extendLifetime(retired)
            let lent = entry?.lent ?? Lent(TransientPool(device: device, idleFrames: idleFrames))
            lent.pool.withLock { pool in pool.beginFrame(after: entry?.frames ?? 1) }
            return TransientLease(lent, from: self)
        }

        fileprivate func take(back lent: Lent) { state.withLock { held in held.idle.append((lent, held.turn)) } }

        func removeAll() { extendLifetime(state.withLock { held in exchange(&held.idle, with: []) }) }
    }

    private let lent: Lent
    private let pools: Pools

    fileprivate init(_ lent: Lent, from pools: Pools) {
        self.lent = lent
        self.pools = pools
    }

    deinit { pools.take(back: lent) }

    func place(_ passes: [Pass], changing plans: inout PlanChanges, history: FrameHistory, library: Pass.Library) throws(RenderingError) -> [Pass] {
        try lent.pool.withLock { pool throws(RenderingError) in
            do throws(RenderingError) { return try Pass.placing(passes, in: &pool, changing: &plans, history: history, library: library) } catch {
                pool.discardFrame()
                throw error
            }
        }
    }

    func children(from lend: (inout TransientPool) throws(RenderingError) -> (memory: any MTLResource, passes: Result<[Pass], RenderingError>)) throws(RenderingError) -> [Pass]? {
        try lent.pool.withLock { pool throws(RenderingError) in
            let (memory, passes) = try lend(&pool)
            let waiting = passes.map { passes in passes.contains(where: \.isAsynchronous) ? passes : nil }
            switch waiting {
            case .success(.some): ()
            case .success(nil), .failure: pool.giveBack(memory)
            }
            return try waiting.get()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FramePool where Key == Int, Element == any MTLBuffer {
    fileprivate mutating func lend(length: Int, on device: any MTLDevice, options: MTLResourceOptions) throws(RenderingError) -> Element {
        let limit = device.maxBufferLength
        try RenderingError.require(length > 0 && length <= limit, .capacity(length, limit: limit))
        let rounded = min(max(length, 256).nextPowerOfTwo, limit)
        return try lend(rounded) { () throws(RenderingError) in try device.buffer(of: UInt8.self, count: rounded, options: options) }
    }
}

extension Int { var nextPowerOfTwo: Self { 1 << (Self.bitWidth - (self - 1).leadingZeroBitCount) } }
