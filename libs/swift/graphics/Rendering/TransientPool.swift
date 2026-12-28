@unsafe @preconcurrency internal import Metal
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

struct TransientPool: ~Copyable, Sendable {
    private struct TextureKey: Hashable, Sendable {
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
    }

    private let device: any MTLDevice
    private var buffers: FramePool<Int, any MTLBuffer>
    private var textures: FramePool<TextureKey, any MTLTexture>
    private var heaps: FramePool<Int, any MTLHeap>
    private var placed: [ObjectIdentifier: (transient: Pass.Transient, buffer: any MTLBuffer)] = [:]

    init(device: any MTLDevice, idleFrames: Int) {
        self.device = device
        buffers = FramePool(idleFrames: idleFrames)
        textures = FramePool(idleFrames: idleFrames)
        heaps = FramePool(idleFrames: idleFrames)
    }

    mutating func buffer(length: Int, label: String?) throws(RenderingError) -> any MTLBuffer {
        let limit = device.maxBufferLength
        try RenderingError.require(length > 0 && length <= limit, .capacity(length, limit: limit))
        let rounded = min(max(length, 256).nextPowerOfTwo, limit)
        let buffer = try buffers.lend(rounded) { [device] () throws(RenderingError) in try device.buffer(of: UInt8.self, count: rounded) }
        buffer.label = label
        return buffer
    }

    mutating func buffer(for transient: Pass.Transient) throws(RenderingError) -> any MTLBuffer {
        switch placed[ObjectIdentifier(transient)] {
        case (_, let buffer)?: return buffer
        case nil:
            let buffer = try buffer(length: transient.bytes, label: transient.label)
            placed[ObjectIdentifier(transient)] = (transient, buffer)
            return buffer
        }
    }

    mutating func texture(_ descriptor: MTLTextureDescriptor, label: String?) throws(RenderingError) -> any MTLTexture {
        let texture = try textures.lend(TextureKey(descriptor)) { [device] () throws(RenderingError) in try device.texture(descriptor) }
        texture.label = label
        return texture
    }

    mutating func intermediates(for pipeline: any MTL4MachineLearningPipelineState) throws(RenderingError) -> any MTLHeap {
        let bytes = max(pipeline.intermediatesHeapSize, 1)
        return try heaps.lend(bytes, shared: true) { [device] () throws(RenderingError) in
            let descriptor = MTLHeapDescriptor()
            (descriptor.type, descriptor.storageMode, descriptor.size) = (.placement, .private, bytes)
            return switch device.makeHeap(descriptor: descriptor) {
            case let heap?: heap
            case nil: throw .unavailable(.heap(bytes: bytes))
            }
        }
    }

    mutating func beginFrame() {
        placed = [:]
        buffers.beginFrame()
        textures.beginFrame()
        heaps.beginFrame()
    }

    mutating func discardFrame() {
        buffers.discardFrame()
        textures.discardFrame()
        heaps.discardFrame()
    }

    mutating func removeAll() {
        buffers.removeAll()
        textures.removeAll()
        heaps.removeAll()
    }
}

final class TransientLease: Sendable {
    fileprivate final class Lent: Sendable {
        let pool: Mutex<TransientPool>

        init(_ pool: consuming sending TransientPool) { self.pool = Mutex(pool) }
    }

    final class Pools: Sendable {
        private let device: any MTLDevice
        private let idleFrames: Int
        private let idle = Mutex<[Lent]>([])

        init(device: any MTLDevice, idleFrames: Int) {
            self.device = device
            self.idleFrames = idleFrames
        }

        func lease() -> TransientLease {
            let lent = idle.withLock { idle in
                idle.forEach { held in held.pool.withLock { $0.beginFrame() } }
                return idle.popLast()
            }
            return TransientLease(lent ?? Lent(TransientPool(device: device, idleFrames: idleFrames)), from: self)
        }

        fileprivate func take(back lent: Lent) { idle.withLock { $0.append(lent) } }

        func removeAll() { idle.withLock { $0 = [] } }
    }

    private let lent: Lent
    private let pools: Pools

    fileprivate init(_ lent: Lent, from pools: Pools) {
        self.lent = lent
        self.pools = pools
    }

    deinit { pools.take(back: lent) }

    func buffer(for transient: Pass.Transient) throws(RenderingError) -> any MTLBuffer { try lent.pool.withLock { pool throws(RenderingError) in try pool.buffer(for: transient) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Int { var nextPowerOfTwo: Self { 1 << (Self.bitWidth - (self - 1).leadingZeroBitCount) } }
