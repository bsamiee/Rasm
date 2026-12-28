@unsafe @preconcurrency public import Metal
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class FrameHistory: Sendable {
    private struct State {
        var textures: [AnyHashable: (key: TextureKey, texture: any MTLTexture)] = [:]
        var values: [ObjectIdentifier: any Sendable] = [:]
        var revision = revisions.wrappingAdd(1, ordering: .relaxed).newValue
    }

    private static let revisions = Atomic<UInt64>(0)

    let prepared: PreparedResources
    private let state = Mutex(State())

    init(device: any MTLDevice) { prepared = PreparedResources(device: device) }

    var revision: UInt64 { state.withLock { $0.revision } }

    func texture(_ name: some Hashable & Sendable, _ descriptor: MTLTextureDescriptor, on device: any MTLDevice) throws(RenderingError) -> any MTLTexture {
        let key = TextureKey(descriptor)
        return try state.withLock { state throws(RenderingError) in
            let name = AnyHashable(name)
            switch state.textures[name] {
            case let held? where held.key == key && held.texture.device === device: return held.texture
            default:
                let texture = try device.texture(descriptor)
                state.textures[name] = (key, texture)
                return texture
            }
        }
    }

    func value<Value: Sendable>(_ make: () throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        try state.withLock { state throws(RenderingError) in
            switch state.values[ObjectIdentifier(Value.self)] as? Value {
            case let held?: return held
            case nil:
                let made = try make()
                state.values[ObjectIdentifier(Value.self)] = made
                return made
            }
        }
    }

    func removeAll() {
        prepared.cancel()
        state.withLock { $0 = State() }
    }
}

public struct Frame: Sendable {
    public let target: any MTLTexture
    public let time: Double
    private let history: FrameHistory

    init(target: any MTLTexture, time: Double, history: FrameHistory) {
        self.target = target
        self.time = time
        self.history = history
    }

    public var size: MTLSize { target.wholeSize }

    public func texture(like template: (any MTLTexture)? = nil, size: MTLSize? = nil, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]) throws(RenderingError) -> any MTLTexture {
        let template = template ?? target
        return try template.device.texture(template.descriptor(size: size, usage: usage))
    }

    public func history(
        _ key: some Hashable & Sendable, like template: (any MTLTexture)? = nil, size: MTLSize? = nil, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]
    ) throws(RenderingError) -> any MTLTexture {
        let template = template ?? target
        return try history.texture(key, template.descriptor(size: size, usage: usage), on: template.device)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLTexture {
    fileprivate func descriptor(size: MTLSize?, usage: MTLTextureUsage) -> MTLTextureDescriptor {
        let (descriptor, size) = (MTLTextureDescriptor(), size ?? wholeSize)
        (descriptor.textureType, descriptor.pixelFormat) = (textureType, pixelFormat)
        (descriptor.width, descriptor.height, descriptor.depth) = (size.width, size.height, size.depth)
        (descriptor.mipmapLevelCount, descriptor.sampleCount, descriptor.arrayLength) = (mipmapLevelCount, sampleCount, arrayLength)
        (descriptor.storageMode, descriptor.usage) = (.private, usage)
        return descriptor
    }
}
