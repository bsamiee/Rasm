internal import ConcurrencyExtras
@unsafe @preconcurrency public import Metal
internal import Rendering
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

public final class ComputeEffectSession: Sendable {
    // --- [STATE]

    public let device: any MTLDevice
    private let storage: Storage
    private let scope: [ConcurrencyExtras.AnyHashableSendable]

    private struct ResourceSlot: Hashable {
        let scope: [ConcurrencyExtras.AnyHashableSendable]
        let effect: ObjectIdentifier
    }

    private final class Storage: Sendable {
        let held = Mutex<(queue: (any MTL4CommandQueue)?, revision: UInt64, resources: [ResourceSlot: (key: [ConcurrencyExtras.AnyHashableSendable], value: any Sendable)])>((nil, 0, [:]))
    }

    public convenience init(device: any MTLDevice) { self.init(device: device, storage: Storage(), scope: []) }

    private init(device: any MTLDevice, storage: Storage, scope: [ConcurrencyExtras.AnyHashableSendable]) {
        self.device = device
        self.storage = storage
        self.scope = scope
    }

    public func instance(_ id: some Hashable & Sendable) -> ComputeEffectSession { ComputeEffectSession(device: device, storage: storage, scope: scope + [ConcurrencyExtras.AnyHashableSendable(id)]) }

    public func reset() {
        storage.held.withLock { held in
            switch scope.first {
            case nil: held = (nil, 0, [:])
            case .some: held.resources = held.resources.filter { entry in !entry.key.scope.starts(with: scope) }
            }
        }
    }

    // --- [RESOURCES]

    internal func resources<each Key: Hashable & Sendable, Value: Sendable>(
        of effect: Any.Type, for key: (repeat each Key), in graph: borrowing PassGraph, make: () throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        var signature = [ConcurrencyExtras.AnyHashableSendable(ObjectIdentifier((repeat each Key).self))]
        repeat signature.append(ConcurrencyExtras.AnyHashableSendable(each key))
        let queue = graph.commandQueue
        let revision = graph.historyRevision
        return try storage.held.withLock { held throws(RenderingError) in
            switch held.queue ?? queue {
            case let bound where bound === queue && queue.device === device: ()
            default: throw .init(.unmet(.sameRing))
            }
            switch held.revision {
            case revision: ()
            default:
                held.resources.removeAll(keepingCapacity: true)
                held.revision = revision
            }
            let slot = ResourceSlot(scope: scope, effect: ObjectIdentifier(effect))
            switch held.resources[slot].flatMap({ entry in entry.key == signature ? entry.value as? Value : nil }) {
            case let value?: return value
            case nil:
                let value = try make()
                held.queue = queue
                held.resources[slot] = (signature, value)
                return value
            }
        }
    }

    internal func pyramid(
        of effect: Any.Type, width: Int, height: Int, pixelFormat: MTLPixelFormat, levels: Int, in graph: inout PassGraph
    ) throws(RenderingError) -> (texture: any MTLTexture, levels: [any MTLTexture]) {
        let count = min(max(levels, 1), max(1, Int.bitWidth - max(width, height).leadingZeroBitCount))
        let pyramid = try resources(of: effect, for: (width, height, pixelFormat, count), in: graph) { () throws(RenderingError) in
            try makePyramid(width: width, height: height, pixelFormat: pixelFormat, levels: count)
        }
        graph.residency.retain(pyramid.texture)
        return pyramid
    }

    internal func makePyramid(width: Int, height: Int, pixelFormat: MTLPixelFormat, levels count: Int) throws(RenderingError) -> (texture: any MTLTexture, levels: [any MTLTexture]) {
        let texture = try makeTexture(width: width, height: height, pixelFormat: pixelFormat, label: "Effects.Pyramid", levels: count)
        let levels = try (0..<count).map { level throws(RenderingError) in
            try created(
                texture.makeTextureView(pixelFormat: pixelFormat, textureType: .type2D, levels: level..<(level + 1), slices: 0..<1),
                .texture(width: max(1, width >> level), height: max(1, height >> level)), label: "Effects.Pyramid.\(level)")
        }
        return (texture: texture, levels: levels)
    }

    internal func makeTexture(
        width: Int, height: Int, pixelFormat: MTLPixelFormat, label: String, depth: Int? = nil, levels: Int = 1, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    ) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.textureType = depth == nil ? .type2D : .type3D
        descriptor.depth = depth ?? 1
        descriptor.mipmapLevelCount = levels
        descriptor.usage = usage
        descriptor.storageMode = .private
        return try created(min(width, height) > 0 ? device.makeTexture(descriptor: descriptor) : nil, .texture(width: width, height: height), label: label)
    }

    internal func makeBuffer(length: Int, options: MTLResourceOptions, label: String) throws(RenderingError) -> any MTLBuffer {
        try created(1...device.maxBufferLength ~= length ? device.makeBuffer(length: length, options: options) : nil, .buffer(bytes: length), label: label)
    }

    internal func seedArguments(_ grids: MTLSize..., label: String) throws(RenderingError) -> any MTLBuffer {
        let records = grids.map { grid in
            MTLDispatchThreadsIndirectArguments(threadsPerGrid: (UInt32(grid.width), UInt32(grid.height), UInt32(grid.depth)), threadsPerThreadgroup: (32, UInt32(min(8, grid.height)), 1))
        }
        let arguments = try makeBuffer(length: records.count * MemoryLayout<MTLDispatchThreadsIndirectArguments>.stride, options: .storageModeShared, label: label)
        unsafe arguments.contents().initializeMemory(as: MTLDispatchThreadsIndirectArguments.self, from: records, count: records.count)
        return arguments
    }

    private func created<Resource: MTLResource>(_ resource: Resource?, _ missing: RenderingError.Resource, label: String) throws(RenderingError) -> Resource {
        resource?.label = label
        return switch resource {
        case let resource?: resource
        case nil: throw RenderingError(.unavailable(missing))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLTexture {
    internal func validateField(inputs: [any MTLTexture], device: any MTLDevice, formats: [MTLPixelFormat]? = nil, matchingSize: Bool = true) throws(RenderingError) {
        let compatible = [self] + inputs
        try RenderingError.require(compatible.allSatisfy { texture in texture.device === device }, .sameDevice)
        switch compatible.first(where: { texture in texture.textureType != .type2D }) {
        case let mismatched?: throw .init(.unmet(.textureType(mismatched.textureType)))
        case nil: ()
        }
        try RenderingError.require(!matchingSize || compatible.allSatisfy { texture in texture.width == width && texture.height == height }, .matchingExtent)
        try RenderingError.require(!inputs.contains { input in StorageIdentity.overlaps(input, self) }, .disjointStorage)
        try RenderingError.require(formats?.contains(pixelFormat) ?? true, .pixelFormat(pixelFormat))
    }
    internal func validateWrite(inputs: [any MTLTexture], device: any MTLDevice, matchingSize: Bool = true) throws(RenderingError) {
        try validateField(inputs: inputs, device: device, matchingSize: matchingSize)
        try RenderingError.require(usage.contains(.shaderWrite), .textureUsage(usage))
        switch inputs.first(where: { image in image.usage != .unknown && !image.usage.contains(.shaderRead) }) {
        case let invalid?: throw .init(.unmet(.textureUsage(invalid.usage)))
        case nil: ()
        }
    }
}
