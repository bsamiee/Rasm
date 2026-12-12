internal import Caching
public import Encoding
internal import Foundation
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency public import MetalFX
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

enum NativeMetalFXEffect: Sendable {
    case spatial(any MTL4FXSpatialScaler)
    case temporal(any MTL4FXTemporalScaler)
    case denoised(any MTL4FXTemporalDenoisedScaler)
    case interpolation(any MTL4FXFrameInterpolator)

    var identity: ObjectIdentifier {
        switch self {
        case .spatial(let scaler): ObjectIdentifier(scaler)
        case .temporal(let scaler): ObjectIdentifier(scaler)
        case .denoised(let scaler): ObjectIdentifier(scaler)
        case .interpolation(let interpolator): ObjectIdentifier(interpolator)
        }
    }

    func encode(commandBuffer: any MTL4CommandBuffer, fence: any MTLFence) {
        switch self {
        case .spatial(let scaler):
            let previous = scaler.fence
            defer { scaler.fence = previous }
            scaler.fence = fence
            scaler.encode(commandBuffer: commandBuffer)
        case .temporal(let scaler):
            let previous = scaler.fence
            defer { scaler.fence = previous }
            scaler.fence = fence
            scaler.encode(commandBuffer: commandBuffer)
        case .denoised(let scaler):
            let previous = scaler.fence
            defer { scaler.fence = previous }
            scaler.fence = fence
            scaler.encode(commandBuffer: commandBuffer)
        case .interpolation(let interpolator):
            let previous = interpolator.fence
            defer { interpolator.fence = previous }
            interpolator.fence = fence
            interpolator.encode(commandBuffer: commandBuffer)
        }
    }
}

private struct ScalingLayout: Hashable, Sendable {
    let inputFormat: MTLPixelFormat
    let outputFormat: MTLPixelFormat
    let input: SIMD2<Int>
    let output: SIMD2<Int>

    init(input: any MTLTexture, output: any MTLTexture) {
        inputFormat = input.pixelFormat
        outputFormat = output.pixelFormat
        self.input = input.pixelExtent
        self.output = output.pixelExtent
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

final class MetalFXResources: Sendable {
    private struct SpatialKey: Hashable, Sendable {
        let layout: ScalingLayout
        let mode: MTLFXSpatialScalerColorProcessingMode
    }

    private let compiler = Mutex<(any MTL4Compiler)?>(nil)
    private let spatialScalers = Mutex(BoundedCache<SpatialKey, any MTL4FXSpatialScaler>(capacity: 8))

    func compiler(for device: any MTLDevice) throws(DomainError<MetalPipelineReason>) -> any MTL4Compiler {
        try compiler.withLock { compiler throws(DomainError<MetalPipelineReason>) in
            switch compiler {
            case let cached?: return cached
            case nil:
                let created = try DomainError<MetalPipelineReason>.catching(subject: "MetalFX", as: { (error: any Error) in .resourceCreationFailed(error.localizedDescription) }) {
                    try device.makeCompiler(descriptor: MTL4CompilerDescriptor())
                }
                compiler = created
                return created
            }
        }
    }

    func spatial(source: any MTLTexture, target: any MTLTexture, mode: MTLFXSpatialScalerColorProcessingMode, device: any MTLDevice) throws(DomainError<MetalPipelineReason>) -> any MTL4FXSpatialScaler
    {
        let layout = ScalingLayout(input: source, output: target)
        switch MTLFXSpatialScalerDescriptor.supportsMetal4FX(device) && source.device === device && target.device === device && source !== target && source.textureType == .type2D
            && target.textureType == .type2D && target.storageMode == .private && layout.input.x <= layout.output.x && layout.input.y <= layout.output.y
        {
        case true: ()
        case false: throw .init(subject: "MetalFX", reason: .invalidPassUsage("Unsupported device or incompatible textures for spatial scaling"))
        }
        let key = SpatialKey(layout: layout, mode: mode)
        return try spatialScalers.withLock { cache throws(DomainError<MetalPipelineReason>) in
            switch cache.touch(key) {
            case let cached?: return cached
            case nil:
                let descriptor = MTLFXSpatialScalerDescriptor()
                descriptor.colorTextureFormat = layout.inputFormat
                descriptor.outputTextureFormat = layout.outputFormat
                descriptor.inputWidth = layout.input.x
                descriptor.inputHeight = layout.input.y
                descriptor.outputWidth = layout.output.x
                descriptor.outputHeight = layout.output.y
                descriptor.colorProcessingMode = mode
                switch descriptor.makeSpatialScaler(device: device, compiler: try compiler(for: device)) {
                case let scaler?:
                    cache.insert(scaler, forKey: key)
                    return scaler
                case nil: throw .init(subject: "MetalFX", reason: .resourceCreationFailed("MTL4FXSpatialScaler"))
                }
            }
        }
    }
}

public final class TemporalUpscaler: Sendable {
    // --- [FRAME]

    public enum Exposure: Sendable {
        case automatic
        case texture(any MTLTexture)
    }

    public struct Frame: Sendable {
        public let color: any MTLTexture
        public let depth: any MTLTexture
        public let motion: any MTLTexture
        public let output: any MTLTexture
        public let time: Double
        public let previousTime: Double?
        public let jitter: SIMD2<Float>
        public let motionScale: SIMD2<Float>
        public let motionIncludesJitter: Bool
        public let depthReversed: Bool
        public let reactiveMask: (any MTLTexture)?
        public let exposure: Exposure?
        public let preExposure: Float

        public init(
            color: any MTLTexture, depth: any MTLTexture, motion: any MTLTexture, into output: any MTLTexture, at time: Double, previousTime: Double? = nil, jitter: SIMD2<Float> = .zero,
            motionScale: SIMD2<Float> = SIMD2(repeating: 1), motionIncludesJitter: Bool = false, depthReversed: Bool = false, reactiveMask: (any MTLTexture)? = nil, exposure: Exposure? = nil,
            preExposure: Float = 1
        ) {
            self.color = color
            self.depth = depth
            self.motion = motion
            self.output = output
            self.time = time
            self.previousTime = previousTime
            self.jitter = jitter
            self.motionScale = motionScale
            self.motionIncludesJitter = motionIncludesJitter
            self.depthReversed = depthReversed
            self.reactiveMask = reactiveMask
            self.exposure = exposure
            self.preExposure = preExposure
        }
    }

    // --- [HISTORY]

    private struct Configuration: Equatable, Sendable {
        let layout: ScalingLayout
        let depth: MTLPixelFormat
        let motion: MTLPixelFormat
        let reactiveMask: MTLPixelFormat?
        let automaticExposure: Bool
        let jitteredMotion: Bool
        let outputResolutionMotion: Bool
    }

    private struct SubmittedFrame: Sendable {
        let configuration: Configuration
        let queueRevision: UInt64
        let time: Double
        let depthReversed: Bool
        let scaler: any MTL4FXTemporalScaler
    }

    private struct State {
        var queue: (any MTL4CommandQueue)?
        var revision: UInt64 = 0
        var frame: SubmittedFrame?
    }

    private let state = Mutex(State())

    public init() {}

    public func reset() {
        state.withLock { state in
            state.frame = nil
            state.revision &+= 1
        }
    }

    // --- [ENCODING]

    fileprivate func encode(_ frame: Frame, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) {
        let identity = ObjectIdentifier(self)
        let queue = graph.commandQueue
        let device = queue.device
        let layout = ScalingLayout(input: frame.color, output: frame.output)
        let motionExtent = frame.motion.pixelExtent
        let (exposureTexture, automaticExposure): ((any MTLTexture)?, Bool) =
            switch frame.exposure {
            case .automatic: (nil, true)
            case .texture(let texture): (texture, false)
            case nil: (nil, false)
            }
        switch graph.submittedHistory[identity] {
        case .some: throw .init(subject: "MetalFX", reason: .invalidPassUsage("One temporal frame is allowed per upscaler in a submission"))
        case nil: ()
        }
        let textures = [frame.color, frame.depth, frame.motion, frame.output, frame.reactiveMask, exposureTexture].compactMap(\.self)
        let resident = textures.allSatisfy { $0.device === device && $0.textureType == .type2D }
        let dimensions =
            frame.depth.pixelExtent == layout.input && (motionExtent == layout.input || motionExtent == layout.output) && layout.input.x <= layout.output.x && layout.input.y <= layout.output.y
            && (frame.reactiveMask?.pixelExtent ?? layout.input) == layout.input
        let exposed = exposureTexture.map { texture in texture.pixelFormat == .r16Float && texture.pixelExtent == SIMD2(repeating: 1) } ?? true
        let validTime = frame.time.isFinite && frame.previousTime?.isFinite != false
        let finite = [frame.preExposure, frame.jitter.x, frame.jitter.y, frame.motionScale.x, frame.motionScale.y].allSatisfy(\.isFinite)
        switch MTLFXTemporalScalerDescriptor.supportsMetal4FX(device) && resident && dimensions && frame.output.storageMode == .private && exposed && validTime && finite && frame.preExposure > 0 {
        case true: ()
        case false: throw .init(subject: "MetalFX", reason: .invalidPassUsage("Unsupported temporal scaling device, input layout, exposure or frame parameters"))
        }
        let configuration = Configuration(
            layout: layout, depth: frame.depth.pixelFormat, motion: frame.motion.pixelFormat, reactiveMask: frame.reactiveMask?.pixelFormat, automaticExposure: automaticExposure,
            jitteredMotion: frame.motionIncludesJitter, outputResolutionMotion: motionExtent != layout.input)
        let queueRevision = graph.history.revision
        let (revision, previous) = try state.withLock { state throws(DomainError<MetalPipelineReason>) -> (UInt64, SubmittedFrame?) in
            switch state.queue {
            case let owner? where owner !== queue: throw .init(subject: "MetalFX", reason: .invalidPassUsage("Temporal history belongs to another Metal queue"))
            default:
                state.queue = queue
                return (state.revision, state.frame.take())
            }
        }
        let retained = previous.flatMap { $0.configuration == configuration && $0.queueRevision == queueRevision ? $0 : nil }
        let scaler: any MTL4FXTemporalScaler =
            switch retained {
            case let previous?: previous.scaler
            case nil: try makeScaler(configuration, device: device, compiler: graph.history.metalFX.compiler(for: device))
            }
        scaler.colorTexture = frame.color
        scaler.depthTexture = frame.depth
        scaler.motionTexture = frame.motion
        scaler.outputTexture = frame.output
        scaler.reactiveMaskTexture = frame.reactiveMask
        scaler.exposureTexture = exposureTexture
        scaler.inputContentWidth = layout.input.x
        scaler.inputContentHeight = layout.input.y
        scaler.jitterOffsetX = frame.jitter.x
        scaler.jitterOffsetY = frame.jitter.y
        scaler.motionVectorScaleX = frame.motionScale.x
        scaler.motionVectorScaleY = frame.motionScale.y
        scaler.isDepthReversed = frame.depthReversed
        scaler.preExposure = frame.preExposure
        scaler.reset = retained.map { $0.time != frame.previousTime || $0.depthReversed != frame.depthReversed } ?? true
        defer {
            scaler.colorTexture = nil
            scaler.depthTexture = nil
            scaler.motionTexture = nil
            scaler.outputTexture = nil
            scaler.reactiveMaskTexture = nil
            scaler.exposureTexture = nil
        }
        try graph.encode(scaler)
        let submitted = SubmittedFrame(configuration: configuration, queueRevision: queueRevision, time: frame.time, depthReversed: frame.depthReversed, scaler: scaler)
        graph.submittedHistory[identity] = { [self] in state.withLock { state in if state.revision == revision { state.frame = submitted } } }
    }

    private func makeScaler(_ configuration: Configuration, device: any MTLDevice, compiler: any MTL4Compiler) throws(DomainError<MetalPipelineReason>) -> any MTL4FXTemporalScaler {
        let descriptor = MTLFXTemporalScalerDescriptor()
        let layout = configuration.layout
        descriptor.colorTextureFormat = layout.inputFormat
        descriptor.depthTextureFormat = configuration.depth
        descriptor.motionTextureFormat = configuration.motion
        descriptor.outputTextureFormat = layout.outputFormat
        descriptor.inputWidth = layout.input.x
        descriptor.inputHeight = layout.input.y
        descriptor.outputWidth = layout.output.x
        descriptor.outputHeight = layout.output.y
        descriptor.isAutoExposureEnabled = configuration.automaticExposure
        descriptor.isJitteredMotionVectorsEnabled = configuration.jitteredMotion
        descriptor.isOutputResolutionMotionVectorsEnabled = configuration.outputResolutionMotion
        switch configuration.reactiveMask {
        case let format?:
            descriptor.isReactiveMaskTextureEnabled = true
            descriptor.reactiveMaskTextureFormat = format
        case nil: ()
        }
        return switch descriptor.makeTemporalScaler(device: device, compiler: compiler) {
        case let scaler?: scaler
        case nil: throw .init(subject: "MetalFX", reason: .resourceCreationFailed("MTL4FXTemporalScaler"))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PassGraph {
    public mutating func encode(_ frame: TemporalUpscaler.Frame, using upscaler: TemporalUpscaler) throws(DomainError<MetalPipelineReason>) { try upscaler.encode(frame, into: &self) }

    public mutating func encode(_ scaler: any MTL4FXSpatialScaler) throws(DomainError<MetalPipelineReason>) {
        try encodeMetalFX(.spatial(scaler), inputs: [(scaler.colorTexture, scaler.colorTextureUsage)], optionalInputs: [], output: (scaler.outputTexture, scaler.outputTextureUsage))
    }

    public mutating func encode(_ scaler: any MTL4FXTemporalScaler) throws(DomainError<MetalPipelineReason>) {
        let inputs = [(scaler.colorTexture, scaler.colorTextureUsage), (scaler.depthTexture, scaler.depthTextureUsage), (scaler.motionTexture, scaler.motionTextureUsage)]
        let optional = [(scaler.exposureTexture, MTLTextureUsage.shaderRead), (scaler.reactiveMaskTexture, scaler.reactiveMaskTextureUsage)]
        try encodeMetalFX(.temporal(scaler), inputs: inputs, optionalInputs: optional, output: (scaler.outputTexture, scaler.outputTextureUsage))
    }

    public mutating func encode(_ scaler: any MTL4FXTemporalDenoisedScaler) throws(DomainError<MetalPipelineReason>) {
        let inputs = [
            (scaler.colorTexture, scaler.colorTextureUsage), (scaler.depthTexture, scaler.depthTextureUsage), (scaler.motionTexture, scaler.motionTextureUsage),
            (scaler.diffuseAlbedoTexture, scaler.diffuseAlbedoTextureUsage), (scaler.specularAlbedoTexture, scaler.specularAlbedoTextureUsage), (scaler.normalTexture, scaler.normalTextureUsage),
            (scaler.roughnessTexture, scaler.roughnessTextureUsage)
        ]
        let optional = [
            (scaler.specularHitDistanceTexture, scaler.specularHitDistanceTextureUsage), (scaler.denoiseStrengthMaskTexture, scaler.denoiseStrengthMaskTextureUsage),
            (scaler.transparencyOverlayTexture, scaler.transparencyOverlayTextureUsage), (scaler.exposureTexture, .shaderRead), (scaler.reactiveMaskTexture, scaler.reactiveMaskTextureUsage)
        ]
        try encodeMetalFX(.denoised(scaler), inputs: inputs, optionalInputs: optional, output: (scaler.outputTexture, scaler.outputTextureUsage))
    }

    public mutating func encode(_ interpolator: any MTL4FXFrameInterpolator) throws(DomainError<MetalPipelineReason>) {
        let inputs = [
            (interpolator.colorTexture, interpolator.colorTextureUsage), (interpolator.depthTexture, interpolator.depthTextureUsage), (interpolator.motionTexture, interpolator.motionTextureUsage)
        ]
        let optional = [(interpolator.prevColorTexture, interpolator.colorTextureUsage), (interpolator.uiTexture, interpolator.uiTextureUsage), (interpolator.distortionTexture, .shaderRead)]
        try encodeMetalFX(.interpolation(interpolator), inputs: inputs, optionalInputs: optional, output: (interpolator.outputTexture, interpolator.outputTextureUsage))
    }

    private mutating func encodeMetalFX(
        _ effect: NativeMetalFXEffect, inputs: [((any MTLTexture)?, MTLTextureUsage)], optionalInputs: [((any MTLTexture)?, MTLTextureUsage)], output: ((any MTLTexture)?, MTLTextureUsage)
    ) throws(DomainError<MetalPipelineReason>) {
        let supplied = inputs + optionalInputs.filter { $0.0 != nil }
        let device = commandQueue.device
        let textures: [any MTLTexture] = try (supplied + [output]).map { source, usage throws(DomainError<MetalPipelineReason>) in
            switch source {
            case let texture?
            where texture.device === device && texture.textureType == .type2D && !texture.isFramebufferOnly && texture.storageMode != .memoryless && texture.usage.isSuperset(of: usage): texture
            default: throw .init(subject: "MetalFX", reason: .invalidPassUsage("A required texture is absent or has incompatible device, type or usage"))
            }
        }
        let target = textures[textures.count - 1]
        let reads = textures.dropLast()
        switch (target.storageMode, reads.contains { StorageIdentity.overlaps($0, target) }) {
        case (.private, false): ()
        case (_, true): throw .init(subject: "MetalFX", reason: .invalidPassUsage("Input and output textures share storage"))
        case (_, false): throw .init(subject: "MetalFX", reason: .invalidPassUsage("The output texture requires private storage"))
        }
        let uses = reads.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) } + [PassResourceUsage(resource: target, access: .write(stages: .dispatch))]
        try metalFXPass(effect, usages: uses)
    }
}

extension MTLTexture { fileprivate var pixelExtent: SIMD2<Int> { SIMD2(width, height) } }
