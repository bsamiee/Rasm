@unsafe @preconcurrency internal import Metal

// --- [TYPES] ---------------------------------------------------------------------------

struct FrameBucket<Element: Sendable>: Sendable {
    private var elements: [Element] = []
    private var next = 0
    private(set) var lastUse: UInt64 = 0

    mutating func acquire(in frame: UInt64, _ make: () throws(RenderingError) -> Element) throws(RenderingError) -> (element: Element, isNew: Bool) {
        let index = lastUse == frame ? next : 0
        let isNew = index == elements.endIndex
        elements.append(contentsOf: isNew ? [try make()] : [])
        lastUse = frame
        next = index + 1
        return (elements[index], isNew)
    }

    var all: [Element] { elements }

    func removing(_ isRemoved: (Element) -> Bool) -> Self? {
        var kept = self
        kept.elements.removeAll(where: isRemoved)
        return kept.elements.isEmpty ? nil : kept
    }
}

struct TransientPool: ~Copyable, Sendable {
    private enum Key: Hashable {
        case buffer(length: Int)
        case texture(
            type: MTLTextureType, format: MTLPixelFormat, width: Int, height: Int, depth: Int, mipmaps: Int, samples: Int, layers: Int, usage: UInt, options: UInt,
            compression: MTLTextureCompressionType, optimized: Bool, pageSize: MTLSparsePageSize, red: MTLTextureSwizzle, green: MTLTextureSwizzle, blue: MTLTextureSwizzle, alpha: MTLTextureSwizzle)

        init(_ descriptor: MTLTextureDescriptor) {
            let swizzle = descriptor.swizzle
            self = .texture(
                type: descriptor.textureType, format: descriptor.pixelFormat, width: descriptor.width, height: descriptor.height, depth: descriptor.depth, mipmaps: descriptor.mipmapLevelCount,
                samples: descriptor.sampleCount, layers: descriptor.arrayLength, usage: descriptor.usage.rawValue, options: descriptor.resourceOptions.rawValue,
                compression: descriptor.compressionType, optimized: descriptor.allowGPUOptimizedContents, pageSize: descriptor.placementSparsePageSize, red: swizzle.red, green: swizzle.green,
                blue: swizzle.blue, alpha: swizzle.alpha)
        }
    }

    private let device: any MTLDevice
    private var buckets: [Key: FrameBucket<any MTLResource>] = [:]
    private var unregistered: [any MTLAllocation] = []
    private var frame: UInt64 = 1

    init(device: any MTLDevice) { self.device = device }

    mutating func buffer(length: Int, label: String?) throws(RenderingError) -> any MTLBuffer {
        try RenderingError.require(length > 0 && length <= device.maxBufferLength, .capacity(length, limit: device.maxBufferLength))
        let rounded = min(1 << (Int.bitWidth - (max(length, 256) - 1).leadingZeroBitCount), device.maxBufferLength)
        let resource = try acquire(.buffer(length: rounded), label: label) { [device] () throws(RenderingError) in try device.buffer(of: UInt8.self, count: rounded, label: label) }
        switch resource as? any MTLBuffer {
        case let buffer?: return buffer
        case nil: throw .unavailable(.buffer(bytes: length))
        }
    }

    mutating func texture(_ descriptor: MTLTextureDescriptor, label: String?) throws(RenderingError) -> any MTLTexture {
        let resource = try acquire(Key(descriptor), label: label) { [device] () throws(RenderingError) in try device.texture(descriptor, label: label) }
        switch resource as? any MTLTexture {
        case let texture?: return texture
        case nil: throw .unavailable(.texture(width: descriptor.width, height: descriptor.height))
        }
    }

    private mutating func acquire(_ key: Key, label: String?, _ make: () throws(RenderingError) -> any MTLResource) throws(RenderingError) -> any MTLResource {
        let (resource, isNew) = try buckets[key, default: FrameBucket()].acquire(in: frame, make)
        resource.label = label
        unregistered.append(contentsOf: isNew ? [resource] : [])
        return resource
    }

    mutating func consumeUnregistered() -> [any MTLAllocation] { exchange(&unregistered, with: []) }

    mutating func discardUnregistered() {
        let discarded = Set(consumeUnregistered().map(ObjectIdentifier.init))
        buckets = discarded.isEmpty ? buckets : buckets.compactMapValues { bucket in bucket.removing { resource in discarded.contains(ObjectIdentifier(resource)) } }
    }

    mutating func trimUnused(afterIdleFrames idleFrames: Int) -> [any MTLAllocation] {
        let idle = buckets.filter { frame - $0.value.lastUse >= UInt64(max(idleFrames, 1)) }
        idle.keys.forEach { buckets[$0] = nil }
        return idle.values.flatMap(\.all)
    }

    mutating func reset() { frame += 1 }
}
