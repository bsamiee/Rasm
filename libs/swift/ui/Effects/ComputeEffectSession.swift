internal import Appearance
@unsafe @preconcurrency public import Metal
internal import MetalPipeline
internal import ShaderLayout
internal import SwiftUI
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

public final class ComputeEffectSession: Sendable {
    // --- [STATE]

    private struct FieldState {
        let texture: any MTLTexture
        let initialized: any MTLBuffer
        let seed: UInt32
        let scale: Float
    }

    private struct ParticleState {
        let current: any MTLBuffer
        let previous: any MTLBuffer
        let effect: ParticleEffect
        let extent: SIMD2<Int>
        let colorScheme: ColorScheme
        let fallback: SIMD4<Float>
    }

    private struct Storage {
        var queue: (any MTL4CommandQueue)?
        var field: FieldState?
        var pyramidLevels: [any MTLTexture] = []
        var particles: ParticleState?
    }

    public let device: any MTLDevice
    private let storage = Mutex(Storage())

    public init(device: any MTLDevice) {
        self.device = device
    }

    // --- [RESOURCES]

    internal func bind(to queue: any MTL4CommandQueue) throws(MetalPipelineError) {
        try storage.withLock { held throws(MetalPipelineError) in
            guard queue.device === device, held.queue == nil || held.queue === queue else {
                throw MetalPipelineError(subject: "ComputeEffectSession", reason: .invalidPassUsage("A simulation session must use one Metal command queue"))
            }
            held.queue = queue
        }
    }

    internal func fieldTexture(
        width: Int,
        height: Int,
        pixelFormat: MTLPixelFormat,
        scale: Float,
        seed: UInt32,
    ) throws(MetalPipelineError) -> (texture: any MTLTexture, initialized: any MTLBuffer) {
        try storage.withLock { held throws(MetalPipelineError) in
            if let field = held.field, field.texture.width == width, field.texture.height == height,
                field.texture.pixelFormat == pixelFormat, field.scale == scale, field.seed == seed
            {
                return (field.texture, field.initialized)
            }
            let texture = try makeTexture(width: width, height: height, pixelFormat: pixelFormat, label: "ComputeEffectSession.Field")
            guard let initialized = device.makeBuffer(length: MemoryLayout<UInt32>.stride, options: .storageModeShared) else {
                throw MetalPipelineError(subject: "ComputeEffectSession.Field", reason: .resourceCreationFailed("Initialization flag"))
            }
            unsafe initialized.contents().storeBytes(of: UInt32(0), as: UInt32.self)
            held.field = FieldState(texture: texture, initialized: initialized, seed: seed, scale: scale)
            return (texture, initialized)
        }
    }

    internal func pyramidTextures(
        width: Int,
        height: Int,
        pixelFormat: MTLPixelFormat,
        levels: Int,
    ) throws(MetalPipelineError) -> [any MTLTexture] {
        guard width > 0, height > 0 else {
            throw MetalPipelineError(subject: "ComputeEffectSession", reason: .resourceCreationFailed("Non-positive pyramid size"))
        }
        let levelCount = min(max(1, levels), max(1, Int.bitWidth - max(width, height).leadingZeroBitCount - 1))
        return try storage.withLock { held throws(MetalPipelineError) in
            let existing = held.pyramidLevels
            if existing.count == levelCount,
                existing.first?.width == max(1, width / 2), existing.first?.height == max(1, height / 2),
                existing.first?.pixelFormat == pixelFormat
            {
                return existing
            }
            let created: [any MTLTexture] = try (1...levelCount).map { level throws(MetalPipelineError) in
                try makeTexture(width: max(1, width >> level), height: max(1, height >> level), pixelFormat: pixelFormat, label: "ComputeEffectSession.Pyramid.\(level)")
            }
            held.pyramidLevels = created
            return created
        }
    }

    internal func particleBuffers(
        count: Int,
        effect: ParticleEffect,
        extent: SIMD2<Int>,
        context: EffectContext,
        initialize: () -> [rasm_particle_state],
    ) throws(MetalPipelineError) -> (current: any MTLBuffer, previous: any MTLBuffer) {
        try storage.withLock { held throws(MetalPipelineError) in
            if let existing = held.particles, existing.effect == effect, existing.extent == extent,
                existing.colorScheme == context.colorScheme, existing.fallback == context.theme.primaryInk
            {
                return (existing.current, existing.previous)
            }
            let states = initialize()
            let byteLength = count * MemoryLayout<rasm_particle_state>.stride
            guard let current = device.makeBuffer(length: byteLength, options: .storageModeShared),
                let previous = device.makeBuffer(length: byteLength, options: .storageModePrivate)
            else {
                throw MetalPipelineError(subject: "ComputeEffectSession.Particles", reason: .resourceCreationFailed("Particle state buffers (\(byteLength) bytes)"))
            }
            current.label = "ComputeEffectSession.Particles.Current"
            previous.label = "ComputeEffectSession.Particles.Previous"
            states.withUnsafeBytes { bytes in
                if let base = bytes.baseAddress { unsafe current.contents().copyMemory(from: base, byteCount: byteLength) }
            }
            held.particles = ParticleState(current: current, previous: previous, effect: effect, extent: extent, colorScheme: context.colorScheme, fallback: context.theme.primaryInk)
            return (current, previous)
        }
    }

    public func reset() {
        storage.withLock { held in held = Storage() }
    }

    internal func makeTexture(
        width: Int,
        height: Int,
        pixelFormat: MTLPixelFormat,
        label: String,
    ) throws(MetalPipelineError) -> any MTLTexture {
        guard width > 0, height > 0 else {
            throw MetalPipelineError(subject: label, reason: .resourceCreationFailed("Non-positive texture size"))
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw MetalPipelineError(subject: label, reason: .resourceCreationFailed("MTLTexture(\(width)x\(height))"))
        }
        texture.label = label
        return texture
    }
}
