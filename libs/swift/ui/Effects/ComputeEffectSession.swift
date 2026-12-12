internal import Encoding
public import Foundation
@unsafe @preconcurrency public import Metal
internal import Rendering
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

public final class ComputeEffectSession: Sendable {
    // --- [STATE]

    public let device: any MTLDevice
    private let storage: Storage
    private let instanceID: UUID?

    private struct ResourceSlot: Hashable {
        let instanceID: UUID?
        let effect: ObjectIdentifier
    }

    private final class Storage: Sendable { let held = Mutex<(queue: (any MTL4CommandQueue)?, resources: [ResourceSlot: (key: any Sendable, value: any Sendable)])>((nil, [:])) }

    public convenience init(device: any MTLDevice) { self.init(device: device, storage: Storage(), instanceID: nil) }

    private init(device: any MTLDevice, storage: Storage, instanceID: UUID?) {
        self.device = device
        self.storage = storage
        self.instanceID = instanceID
    }

    public func instance(_ id: UUID) -> ComputeEffectSession { ComputeEffectSession(device: device, storage: storage, instanceID: id) }

    public func reset() {
        storage.held.withLock { held in
            switch instanceID {
            case let id?: held.resources = held.resources.filter { slot, _ in slot.instanceID != id }
            case nil: held = (nil, [:])
            }
        }
    }

    // --- [RESOURCES]

    internal func resources<each Key: Equatable & Sendable, Value: Sendable>(
        of effect: Any.Type, for key: (repeat each Key), on queue: any MTL4CommandQueue, make: () throws(DomainError<MetalPipelineReason>) -> Value
    ) throws(DomainError<MetalPipelineReason>) -> Value {
        try storage.held.withLock { held throws(DomainError<MetalPipelineReason>) in
            let slot = ResourceSlot(instanceID: instanceID, effect: ObjectIdentifier(effect))
            let current = held.resources[slot].flatMap { entry -> Value? in
                switch entry.key {
                case let previous as (repeat each Key):
                    for case false in repeat ((each previous) == (each key)) { return nil }
                    return entry.value as? Value
                default: return nil
                }
            }
            switch (held.queue ?? queue, current) {
            case (let bound, _) where bound !== queue || queue.device !== device:
                throw DomainError<MetalPipelineReason>(subject: "ComputeEffectSession", reason: .invalidPassUsage("A simulation session must use one Metal command queue"))
            case (_, let current?): return current
            case (_, nil):
                let value = try make()
                held.queue = queue
                held.resources[slot] = (key, value)
                return value
            }
        }
    }

    internal func pyramid(
        of effect: Any.Type, width: Int, height: Int, pixelFormat: MTLPixelFormat, levels: Int, in graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) -> (texture: any MTLTexture, levels: [any MTLTexture]) {
        let count = min(max(levels, 1), max(1, Int.bitWidth - max(width, height).leadingZeroBitCount))
        let pyramid = try resources(of: effect, for: (width, height, pixelFormat, count), on: graph.commandQueue) { () throws(DomainError<MetalPipelineReason>) in
            let texture = try makeTexture(width: width, height: height, pixelFormat: pixelFormat, label: "Effects.Pyramid", levels: count)
            let levels = try (0..<count).map { level throws(DomainError<MetalPipelineReason>) in
                try created(texture.makeTextureView(pixelFormat: pixelFormat, textureType: .type2D, levels: level..<(level + 1), slices: 0..<1), "Level \(level)", label: "Effects.Pyramid.\(level)")
            }
            return (texture: texture, levels: levels)
        }
        graph.residency.retain(pyramid.texture)
        return pyramid
    }

    internal func makeTexture(
        width: Int, height: Int, pixelFormat: MTLPixelFormat, label: String, levels: Int = 1, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    ) throws(DomainError<MetalPipelineReason>) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.mipmapLevelCount = levels
        descriptor.usage = usage
        descriptor.storageMode = .private
        return try created(min(width, height) > 0 ? device.makeTexture(descriptor: descriptor) : nil, "MTLTexture(\(width)x\(height))", label: label)
    }

    internal func makeBuffer(length: Int, options: MTLResourceOptions, label: String) throws(DomainError<MetalPipelineReason>) -> any MTLBuffer {
        try created(1...device.maxBufferLength ~= length ? device.makeBuffer(length: length, options: options) : nil, "MTLBuffer (\(length) bytes)", label: label)
    }

    private func created<Resource: MTLResource>(_ resource: Resource?, _ name: String, label: String) throws(DomainError<MetalPipelineReason>) -> Resource {
        resource?.label = label
        return switch resource {
        case let resource?: resource
        case nil: throw DomainError<MetalPipelineReason>(subject: label, reason: .resourceCreationFailed(name))
        }
    }
}
