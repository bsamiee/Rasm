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

    private final class Storage: Sendable { let held = Mutex<(queue: (any MTL4CommandQueue)?, revision: UInt64, resources: [ResourceSlot: (key: any Sendable, value: any Sendable)])>((nil, 0, [:])) }

    public convenience init(device: any MTLDevice) { self.init(device: device, storage: Storage(), scope: []) }

    private init(device: any MTLDevice, storage: Storage, scope: [ConcurrencyExtras.AnyHashableSendable]) {
        self.device = device
        self.storage = storage
        self.scope = scope
    }

    /// Creates or rejoins a named simulation scope relative to this session.
    public func instance(_ id: some Hashable & Sendable) -> ComputeEffectSession {
        ComputeEffectSession(device: device, storage: storage, scope: scope + [ConcurrencyExtras.AnyHashableSendable(id)])
    }

    /// Releases the resources for this scope and all its descendants.
    public func reset() {
        storage.held.withLock { held in
            switch scope.isEmpty {
            case false: held.resources = held.resources.filter { slot, _ in !slot.scope.starts(with: scope) }
            case true: held = (nil, 0, [:])
            }
        }
    }

    // --- [RESOURCES]

    internal func resources<each Key: Equatable & Sendable, Value: Sendable>(
        of effect: Any.Type, for key: (repeat each Key), in graph: borrowing PassGraph, make: () throws(MetalPipelineError) -> Value
    ) throws(MetalPipelineError) -> Value {
        let queue = graph.commandQueue
        let revision = graph.historyRevision
        return try storage.held.withLock { held throws(MetalPipelineError) in
            switch held.queue ?? queue {
            case let bound where bound === queue && queue.device === device: break
            default: throw .init(subject: "ComputeEffectSession", reason: .invalidPassUsage("A simulation session must use one Metal command queue"))
            }
            switch held.revision {
            case revision: break
            default:
                held.resources.removeAll(keepingCapacity: true)
                held.revision = revision
            }
            let slot = ResourceSlot(scope: scope, effect: ObjectIdentifier(effect))
            let current = held.resources[slot].flatMap { entry -> Value? in
                switch entry.key {
                case let previous as (repeat each Key):
                    for case false in repeat ((each previous) == (each key)) { return nil }
                    return entry.value as? Value
                default: return nil
                }
            }
            switch current {
            case let current?: return current
            case nil:
                let value = try make()
                held.queue = queue
                held.resources[slot] = (key, value)
                return value
            }
        }
    }

    internal func pyramid(
        of effect: Any.Type, width: Int, height: Int, pixelFormat: MTLPixelFormat, levels: Int, in graph: inout PassGraph
    ) throws(MetalPipelineError) -> (texture: any MTLTexture, levels: [any MTLTexture]) {
        let count = min(max(levels, 1), max(1, Int.bitWidth - max(width, height).leadingZeroBitCount))
        let pyramid = try resources(of: effect, for: (width, height, pixelFormat, count), in: graph) { () throws(MetalPipelineError) in
            let texture = try makeTexture(width: width, height: height, pixelFormat: pixelFormat, label: "Effects.Pyramid", levels: count)
            let levels = try (0..<count).map { level throws(MetalPipelineError) in
                try created(texture.makeTextureView(pixelFormat: pixelFormat, textureType: .type2D, levels: level..<(level + 1), slices: 0..<1), "Level \(level)", label: "Effects.Pyramid.\(level)")
            }
            return (texture: texture, levels: levels)
        }
        graph.residency.retain(pyramid.texture)
        return pyramid
    }

    internal func makeTexture(
        width: Int, height: Int, pixelFormat: MTLPixelFormat, label: String, levels: Int = 1, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    ) throws(MetalPipelineError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.mipmapLevelCount = levels
        descriptor.usage = usage
        descriptor.storageMode = .private
        return try created(min(width, height) > 0 ? device.makeTexture(descriptor: descriptor) : nil, "MTLTexture(\(width)x\(height))", label: label)
    }

    internal func makeBuffer(length: Int, options: MTLResourceOptions, label: String) throws(MetalPipelineError) -> any MTLBuffer {
        try created(1...device.maxBufferLength ~= length ? device.makeBuffer(length: length, options: options) : nil, "MTLBuffer (\(length) bytes)", label: label)
    }

    private func created<Resource: MTLResource>(_ resource: Resource?, _ name: String, label: String) throws(MetalPipelineError) -> Resource {
        resource?.label = label
        return switch resource {
        case let resource?: resource
        case nil: throw MetalPipelineError(subject: label, reason: .resourceCreationFailed(name))
        }
    }
}
