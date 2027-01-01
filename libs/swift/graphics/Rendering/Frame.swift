internal import Encoding
@unsafe @preconcurrency public import Metal
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct Frame: Sendable {
    public let target: any MTLTexture
    public let time: Double
    private let history: FrameHistory
    private let revision: UInt64

    init(target: any MTLTexture, time: Double, history: FrameHistory) { (self.target, self.time, self.history, revision) = (target, time, history, history.revision) }

    public var size: MTLSize { target.wholeSize }

    public func texture(
        like template: (any MTLTexture)? = nil, size: MTLSize? = nil, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget], format: MTLPixelFormat? = nil
    ) throws(RenderingError) -> any MTLTexture {
        let texture = try history.device.texture(descriptor(like: template, size: size, usage: usage, format: format))
        try RenderingError.require(revision == history.revision, .cancelled)
        return texture
    }

    public func history(
        _ key: some Hashable & Sendable, like template: (any MTLTexture)? = nil, size: MTLSize? = nil, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget],
        format: MTLPixelFormat? = nil
    ) throws(RenderingError) -> any MTLTexture { try history.texture(key, descriptor(like: template, size: size, usage: usage, format: format), revision: revision) }

    private func descriptor(like template: (any MTLTexture)?, size: MTLSize?, usage: MTLTextureUsage, format: MTLPixelFormat?) throws(RenderingError) -> MTLTextureDescriptor {
        let template = template ?? target
        try RenderingError.require(template.device === history.device && target.device === history.device, .sameDevice)
        try RenderingError.require(revision == history.revision, .cancelled)
        let (descriptor, size) = (MTLTextureDescriptor(), size ?? template.wholeSize)
        (descriptor.textureType, descriptor.pixelFormat) = (template.textureType, format ?? template.pixelFormat)
        (descriptor.width, descriptor.height, descriptor.depth) = (size.width, size.height, size.depth)
        let most = Int.bitWidth - max(size.width, size.height, size.depth).leadingZeroBitCount
        (descriptor.mipmapLevelCount, descriptor.sampleCount, descriptor.arrayLength) = (min(template.mipmapLevelCount, most), template.sampleCount, template.arrayLength)
        (descriptor.storageMode, descriptor.usage) = (.private, usage)
        return descriptor
    }
}

final class FrameHistory: Sendable {
    private struct Texture: Sendable {
        let key: TextureKey
        let resource: any MTLTexture
    }

    private struct State: Sendable {
        var textures: [SubmissionWaits.Lookup: Texture] = [:]
        var values: [ObjectIdentifier: any Sendable] = [:]
        let revision = revisions.wrappingAdd(1, ordering: .relaxed).newValue
    }

    private static let revisions = Atomic<UInt64>(0)

    let device: any MTLDevice
    let prepared: PreparedResources
    private let state = Mutex(State())

    init(device: any MTLDevice) { (self.device, prepared) = (device, PreparedResources(device: device)) }

    var revision: UInt64 { state.withLock(\.revision) }

    func texture(_ name: some Hashable & Sendable, _ descriptor: MTLTextureDescriptor, revision: UInt64) throws(RenderingError) -> any MTLTexture {
        let (name, key) = (SubmissionWaits.Lookup(name, as: Texture.self), TextureKey(descriptor))
        return try resolve(
            at: revision, read: { state in state.textures[name].flatMap { entry in entry.key == key ? entry : nil } }, write: { state, texture in state.textures.updateValue(texture, forKey: name) },
            make: { () throws(RenderingError) in Texture(key: key, resource: try device.texture(descriptor)) }
        ).resource
    }

    func value<Value: Sendable>(revision: UInt64, _ make: () throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        let key = ObjectIdentifier(Value.self)
        return try resolve(at: revision, read: { state in state.values[key].flatMap { $0 as? Value } }, write: { state, value in state.values.updateValue(value, forKey: key) }, make: make)
    }

    private func resolve<Value: Sendable>(
        at revision: UInt64, read: (inout State) -> Value?, write: (inout State, Value) -> (any Sendable)?, make: () throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        func access<Output: Sendable>(_ body: (inout State) -> Output) throws(RenderingError) -> Output {
            try state.withLock { held throws(RenderingError) in
                try RenderingError.require(held.revision == revision, .cancelled)
                return body(&held)
            }
        }
        return try access(read).value { () throws(RenderingError) in
            let made = try make()
            defer { extendLifetime(made) }
            let (value, retired) = try access { held -> (Value, (any Sendable)?) in read(&held).map { ($0, nil) } ?? (made, write(&held, made)) }
            extendLifetime(retired)
            return value
        }
    }

    func removeAll() {
        let retired = state.withLock { held in exchange(&held, with: State()) }
        prepared.removePending()
        extendLifetime(retired)
    }
}
