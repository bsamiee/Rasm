internal import Encoding
@unsafe @preconcurrency public import Metal
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct Frame: Sendable {
    public let target: any MTLTexture
    public let time: Double
    private let history: FrameHistory
    private let revision: UInt64

    init(target: any MTLTexture, time: Double, history: FrameHistory) {
        self.target = target
        self.time = time
        self.history = history
        revision = history.revision
    }

    public var size: MTLSize { target.wholeSize }

    public func texture(like template: (any MTLTexture)? = nil, size: MTLSize? = nil, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]) throws(RenderingError) -> any MTLTexture {
        let template = template ?? target
        try RenderingError.require(template.device === history.device && target.device === history.device, .sameDevice)
        try RenderingError.require(revision == history.revision, .cancelled)
        return try history.device.texture(template.descriptor(size: size, usage: usage))
    }

    public func history(
        _ key: some Hashable & Sendable, like template: (any MTLTexture)? = nil, size: MTLSize? = nil, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget],
        format: MTLPixelFormat? = nil
    ) throws(RenderingError) -> any MTLTexture {
        let template = template ?? target
        try RenderingError.require(template.device === history.device && target.device === history.device, .sameDevice)
        return try history.texture(key, template.descriptor(size: size, usage: usage, format: format), revision: revision)
    }
}

final class FrameHistory: Sendable {
    private struct State {
        var textures: [SubmissionWaits.Lookup: (key: TextureKey, texture: any MTLTexture)] = [:]
        var values: [ObjectIdentifier: any Sendable] = [:]
        var revision = revisions.wrappingAdd(1, ordering: .relaxed).newValue
    }

    private static let revisions = Atomic<UInt64>(0)

    let device: any MTLDevice
    let prepared: PreparedResources
    private let state = Mutex(State())

    init(device: any MTLDevice) {
        self.device = device
        prepared = PreparedResources(device: device)
    }

    var revision: UInt64 { state.withLock(\.revision) }

    func texture(_ name: some Hashable & Sendable, _ descriptor: MTLTextureDescriptor, revision: UInt64) throws(RenderingError) -> any MTLTexture {
        let (name, key) = (SubmissionWaits.Lookup(name, as: (any MTLTexture).self), TextureKey(descriptor))
        let (texture, retired) = try state.withLock { held throws(RenderingError) in
            try RenderingError.require(held.revision == revision, .cancelled)
            let known = held.textures[name]
            let texture = try (known?.key == key ? known?.texture : nil).value(orMaking: { () throws(RenderingError) in try device.texture(descriptor) })
            held.textures[name] = (key, texture)
            return (texture, known?.texture)
        }
        extendLifetime(retired)
        return texture
    }

    func value<Value: Sendable>(revision: UInt64, _ make: () throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        let key = ObjectIdentifier(Value.self)
        func held(_ made: Value? = nil) throws(RenderingError) -> Value? {
            try state.withLock { held throws(RenderingError) in
                try RenderingError.require(held.revision == revision, .cancelled)
                held.values[key] = held.values[key] ?? made
                return held.values[key] as? Value
            }
        }
        let known = try held()
        let made = try known.value(orMaking: make)
        return try held(made) ?? made
    }

    func removeAll() {
        let retired = state.withLock { held in exchange(&held, with: State()) }
        prepared.removePending()
        extendLifetime(retired)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLTexture {
    fileprivate func descriptor(size: MTLSize?, usage: MTLTextureUsage, format: MTLPixelFormat? = nil) -> MTLTextureDescriptor {
        let (descriptor, size) = (MTLTextureDescriptor(), size ?? wholeSize)
        (descriptor.textureType, descriptor.pixelFormat) = (textureType, format ?? pixelFormat)
        (descriptor.width, descriptor.height, descriptor.depth) = (size.width, size.height, size.depth)
        let most = Int.bitWidth - max(size.width, size.height, size.depth).leadingZeroBitCount
        (descriptor.mipmapLevelCount, descriptor.sampleCount, descriptor.arrayLength) = (min(mipmapLevelCount, most), sampleCount, arrayLength)
        (descriptor.storageMode, descriptor.usage) = (.private, usage)
        return descriptor
    }
}
