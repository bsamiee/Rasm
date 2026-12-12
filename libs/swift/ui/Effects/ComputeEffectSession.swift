internal import Errors
@unsafe @preconcurrency public import Metal
internal import MetalPipeline
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

public final class ComputeEffectSession: Sendable {
    // --- [STATE]

    public let device: any MTLDevice
    private let held = Mutex<(queue: (any MTL4CommandQueue)?, resources: [ObjectIdentifier: (key: any Sendable, value: any Sendable)])>((nil, [:]))

    public init(device: any MTLDevice) { self.device = device }

    public func reset() { held.withLock { held in held = (nil, [:]) } }

    // --- [RESOURCES]

    internal func resources<Key: Sendable, Value: Sendable>(
        of effect: Any.Type, for key: Key, by areEqual: (Key, Key) -> Bool, on queue: any MTL4CommandQueue, next: (Value) -> Value = { value in value },
        make: () throws(DomainError<MetalPipelineReason>) -> Value
    ) throws(DomainError<MetalPipelineReason>) -> Value {
        try held.withLock { held throws(DomainError<MetalPipelineReason>) in
            let slot = ObjectIdentifier(effect)
            let current = held.resources[slot].flatMap { entry in (entry.key as? Key).flatMap { heldKey in areEqual(heldKey, key) ? entry.value as? Value : nil } }
            let value =
                switch (held.queue ?? queue, current) {
                case (let bound, _) where bound !== queue || queue.device !== device:
                    throw DomainError<MetalPipelineReason>(subject: "ComputeEffectSession", reason: .invalidPassUsage("A simulation session must use one Metal command queue"))
                case (_, let current?): current
                case (_, nil): try make()
                }
            held.queue = queue
            held.resources[slot] = (key, next(value))
            return value
        }
    }

    internal func pyramid(
        of effect: Any.Type, width: Int, height: Int, pixelFormat: MTLPixelFormat, levels: Int, in graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) -> (texture: any MTLTexture, levels: [any MTLTexture]) {
        let count = levels.clamped(to: 1...max(1, Int.bitWidth - max(width, height).leadingZeroBitCount))
        let pyramid = try resources(of: effect, for: (width, height, pixelFormat, count), by: ==, on: graph.commandQueue) { () throws(DomainError<MetalPipelineReason>) in
            let texture = try makeTexture(width: width, height: height, pixelFormat: pixelFormat, levels: count, label: "Effects.Pyramid")
            let levels = try (0..<count).map { level throws(DomainError<MetalPipelineReason>) in
                try created(texture.makeTextureView(pixelFormat: pixelFormat, textureType: .type2D, levels: level..<(level + 1), slices: 0..<1), "Level \(level)", label: "Effects.Pyramid.\(level)")
            }
            return (texture: texture, levels: levels)
        }
        graph.residency.retain(pyramid.texture)
        return pyramid
    }

    internal func makeTexture(width: Int, height: Int, pixelFormat: MTLPixelFormat, levels: Int = 1, label: String) throws(DomainError<MetalPipelineReason>) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.mipmapLevelCount = levels
        descriptor.usage = [.shaderRead, .shaderWrite]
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
