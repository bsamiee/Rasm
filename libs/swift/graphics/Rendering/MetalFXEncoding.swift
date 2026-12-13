internal import Caching
internal import Encoding
internal import Foundation
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency public import MetalFX
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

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

    func compiler(for device: any MTLDevice) throws(MetalPipelineError) -> any MTL4Compiler {
        try compiler.withLock { compiler throws(MetalPipelineError) in
            switch compiler {
            case let cached?: return cached
            case nil:
                let created = try MetalPipelineError.catching(subject: "MetalFX", as: { (error: any Error) in .resourceCreationFailed(nil, cause: error as NSError) }) {
                    try device.makeCompiler(descriptor: MTL4CompilerDescriptor())
                }
                compiler = created
                return created
            }
        }
    }

    func spatial(source: any MTLTexture, target: any MTLTexture, mode: MTLFXSpatialScalerColorProcessingMode, device: any MTLDevice) throws(MetalPipelineError) -> any MTL4FXSpatialScaler {
        let layout = ScalingLayout(input: source, output: target)
        try PassGraph.require(
            MTLFXSpatialScalerDescriptor.supportsMetal4FX(device) && source.device === device && target.device === device && source !== target && source.textureType == .type2D
                && target.textureType == .type2D && target.storageMode == .private && all(layout.input .<= layout.output), subject: "MetalFX",
            message: "Unsupported device or incompatible textures for spatial scaling")
        let key = SpatialKey(layout: layout, mode: mode)
        return try spatialScalers.withLock { cache throws(MetalPipelineError) in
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

    private final class Submission: Sendable {
        let configuration: Configuration
        let queueRevision: UInt64
        let time: Double
        let depthReversed: Bool
        let scaler: any MTL4FXTemporalScaler

        init(_ frame: Frame, configuration: Configuration, queueRevision: UInt64, scaler: any MTL4FXTemporalScaler) {
            self.configuration = configuration
            self.queueRevision = queueRevision
            time = frame.time
            depthReversed = frame.depthReversed
            self.scaler = scaler
        }
    }

    private struct State {
        weak var owner: FrameHistory?
        weak var recording: Submission?
        var committed: Submission?
    }

    private let state = Mutex(State())

    public init() {}

    /// Discard the current history and permit the next frame to use a different queue.
    public func reset() { state.withLock { $0 = State() } }

    // --- [ENCODING]

    /// Graph owns each pending submission, and abandoning one releases its claim without publishing history
    fileprivate func encode(_ frame: Frame, into graph: inout PassGraph) throws(MetalPipelineError) {
        let identity = ObjectIdentifier(self)
        let history = graph.history
        let device = graph.commandQueue.device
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
            frame.depth.pixelExtent == layout.input && (motionExtent == layout.input || motionExtent == layout.output) && all(layout.input .<= layout.output)
            && (frame.reactiveMask?.pixelExtent ?? layout.input) == layout.input
        let exposed = exposureTexture.map { texture in texture.pixelFormat == .r16Float && texture.pixelExtent == SIMD2(repeating: 1) } ?? true
        let validTime = frame.time.isFinite && frame.previousTime?.isFinite != false
        let finite = [frame.preExposure, frame.jitter.x, frame.jitter.y, frame.motionScale.x, frame.motionScale.y].allSatisfy(\.isFinite)
        switch frame.output.storageMode {
        case .private where MTLFXTemporalScalerDescriptor.supportsMetal4FX(device) && resident && dimensions && exposed && validTime && finite && frame.preExposure > 0: ()
        default: throw .init(subject: "MetalFX", reason: .invalidPassUsage("Unsupported temporal scaling device, input layout, exposure or frame parameters"))
        }
        let configuration = Configuration(
            layout: layout, depth: frame.depth.pixelFormat, motion: frame.motion.pixelFormat, reactiveMask: frame.reactiveMask?.pixelFormat, automaticExposure: automaticExposure,
            jitteredMotion: frame.motionIncludesJitter, outputResolutionMotion: motionExtent != layout.input)
        let queueRevision = history.revision
        let submitted = try state.withLock { state throws(MetalPipelineError) -> Submission in
            switch (state.recording, state.owner) {
            case (.some, _): throw .init(subject: "MetalFX", reason: .invalidPassUsage("A temporal frame is already being recorded"))
            case (_, let owner?) where owner !== history: throw .init(subject: "MetalFX", reason: .invalidPassUsage("Temporal history belongs to another Metal queue"))
            default: ()
            }
            let previous = state.committed.flatMap { state.owner === history && $0.configuration == configuration && $0.queueRevision == queueRevision ? $0 : nil }
            let scaler: any MTL4FXTemporalScaler =
                switch previous {
                case let previous?: previous.scaler
                case nil: try makeScaler(configuration, device: device, compiler: history.metalFX.compiler(for: device))
                }
            scaler.reset = previous.map { $0.time != frame.previousTime || $0.depthReversed != frame.depthReversed } ?? true
            let submission = Submission(frame, configuration: configuration, queueRevision: queueRevision, scaler: scaler)
            state.recording = submission
            return submission
        }
        let scaler = submitted.scaler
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
        defer {
            scaler.colorTexture = nil
            scaler.depthTexture = nil
            scaler.motionTexture = nil
            scaler.outputTexture = nil
            scaler.reactiveMaskTexture = nil
            scaler.exposureTexture = nil
        }
        try graph.encode(scaler)
        state.withLock { state in
            switch (state.recording, state.committed) {
            case (let recording?, let previous?) where recording === submitted && previous.scaler === scaler: state.committed = nil
            default: ()
            }
        }
        graph.submittedHistory[identity] = { [self] in
            state.withLock { state in
                switch state.recording {
                case let recording? where recording === submitted:
                    state.owner = history
                    state.committed = submitted
                    state.recording = nil
                default: ()
                }
            }
        }
    }

    private func makeScaler(_ configuration: Configuration, device: any MTLDevice, compiler: any MTL4Compiler) throws(MetalPipelineError) -> any MTL4FXTemporalScaler {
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
    public mutating func encode(_ frame: TemporalUpscaler.Frame, using upscaler: TemporalUpscaler) throws(MetalPipelineError) { try upscaler.encode(frame, into: &self) }

    public mutating func encode(_ scaler: any MTL4FXSpatialScaler) throws(MetalPipelineError) {
        let input = SIMD2(scaler.inputWidth, scaler.inputHeight)
        let output = SIMD2(scaler.outputWidth, scaler.outputHeight)
        try metalFXPass(
            scaler, fence: \.fence, encode: scaler.encode,
            usages: [
                .metalFX(scaler.colorTexture, scaler.colorTextureUsage, scaler.colorTextureFormat, input, content: SIMD2(scaler.inputContentWidth, scaler.inputContentHeight)),
                .metalFX(scaler.outputTexture, scaler.outputTextureUsage, scaler.outputTextureFormat, output, access: .write(stages: .dispatch))
            ])
    }

    /// Match motion resolution and reactive mask usage to the creation descriptor. Leave exposure unbound for automatic exposure.
    public mutating func encode(_ scaler: any MTL4FXTemporalScaler) throws(MetalPipelineError) {
        let input = SIMD2(scaler.inputWidth, scaler.inputHeight)
        let output = SIMD2(scaler.outputWidth, scaler.outputHeight)
        let content = SIMD2(scaler.inputContentWidth, scaler.inputContentHeight)
        let motion = scaler.motionTexture
        try metalFXPass(
            scaler, fence: \.fence, encode: scaler.encode,
            usages: [
                .metalFX(scaler.colorTexture, scaler.colorTextureUsage, scaler.colorTextureFormat, input, offset: SIMD2(scaler.colorContentOffsetX, scaler.colorContentOffsetY), content: content),
                .metalFX(scaler.depthTexture, scaler.depthTextureUsage, scaler.depthTextureFormat, input, offset: SIMD2(scaler.depthContentOffsetX, scaler.depthContentOffsetY), content: content),
                .metalFX(
                    motion, scaler.motionTextureUsage, scaler.motionTextureFormat, motion?.pixelExtent == output ? output : input,
                    offset: SIMD2(scaler.motionContentOffsetX, scaler.motionContentOffsetY), content: content),
                .metalFX(scaler.exposureTexture, .shaderRead, .r16Float, SIMD2(repeating: 1), optional: true),
                .metalFX(
                    scaler.reactiveMaskTexture, scaler.reactiveMaskTextureUsage, scaler.reactiveMaskTextureFormat, input,
                    offset: SIMD2(scaler.reactiveMaskContentOffsetX, scaler.reactiveMaskContentOffsetY), content: content, optional: true),
                .metalFX(
                    scaler.outputTexture, scaler.outputTextureUsage, scaler.outputTextureFormat, output, offset: SIMD2(scaler.outputOffsetX, scaler.outputOffsetY), access: .write(stages: .dispatch))
            ])
    }

    /// Bind the optional inputs enabled on the denoiser descriptor. Leave exposure unbound for automatic exposure.
    public mutating func encode(_ scaler: any MTL4FXTemporalDenoisedScaler) throws(MetalPipelineError) {
        let input = SIMD2(scaler.inputWidth, scaler.inputHeight)
        let output = SIMD2(scaler.outputWidth, scaler.outputHeight)
        try metalFXPass(
            scaler, fence: \.fence, encode: scaler.encode,
            usages: [
                .metalFX(scaler.colorTexture, scaler.colorTextureUsage, scaler.colorTextureFormat, input), .metalFX(scaler.depthTexture, scaler.depthTextureUsage, scaler.depthTextureFormat, input),
                .metalFX(scaler.motionTexture, scaler.motionTextureUsage, scaler.motionTextureFormat, input),
                .metalFX(scaler.diffuseAlbedoTexture, scaler.diffuseAlbedoTextureUsage, scaler.diffuseAlbedoTextureFormat, input),
                .metalFX(scaler.specularAlbedoTexture, scaler.specularAlbedoTextureUsage, scaler.specularAlbedoTextureFormat, input),
                .metalFX(scaler.normalTexture, scaler.normalTextureUsage, scaler.normalTextureFormat, input),
                .metalFX(scaler.roughnessTexture, scaler.roughnessTextureUsage, scaler.roughnessTextureFormat, input),
                .metalFX(scaler.specularHitDistanceTexture, scaler.specularHitDistanceTextureUsage, scaler.specularHitDistanceTextureFormat, input, optional: true),
                .metalFX(scaler.denoiseStrengthMaskTexture, scaler.denoiseStrengthMaskTextureUsage, scaler.denoiseStrengthMaskTextureFormat, input, optional: true),
                .metalFX(scaler.transparencyOverlayTexture, scaler.transparencyOverlayTextureUsage, scaler.transparencyOverlayTextureFormat, input, optional: true),
                .metalFX(scaler.exposureTexture, .shaderRead, .r16Float, SIMD2(repeating: 1), optional: true),
                .metalFX(scaler.reactiveMaskTexture, scaler.reactiveMaskTextureUsage, scaler.reactiveMaskTextureFormat, input, optional: true),
                .metalFX(scaler.outputTexture, scaler.outputTextureUsage, scaler.outputTextureFormat, output, access: .write(stages: .dispatch))
            ])
    }

    /// Supply the previous color unless the descriptor manages history or this frame resets it.
    public mutating func encode(_ interpolator: any MTL4FXFrameInterpolator) throws(MetalPipelineError) {
        let input = SIMD2(interpolator.inputWidth, interpolator.inputHeight)
        let content = SIMD2(interpolator.contentWidth, interpolator.contentHeight)
        let output = SIMD2(interpolator.outputWidth, interpolator.outputHeight)
        try metalFXPass(
            interpolator, fence: \.fence, encode: interpolator.encode,
            usages: [
                .metalFX(interpolator.colorTexture, interpolator.colorTextureUsage, interpolator.colorTextureFormat),
                .metalFX(interpolator.prevColorTexture, interpolator.colorTextureUsage, interpolator.colorTextureFormat, optional: true),
                .metalFX(
                    interpolator.depthTexture, interpolator.depthTextureUsage, interpolator.depthTextureFormat, input,
                    offset: SIMD2(interpolator.depthContentOffsetX, interpolator.depthContentOffsetY), content: content),
                .metalFX(
                    interpolator.motionTexture, interpolator.motionTextureUsage, interpolator.motionTextureFormat, input,
                    offset: SIMD2(interpolator.motionContentOffsetX, interpolator.motionContentOffsetY), content: content),
                .metalFX(interpolator.uiTexture, interpolator.uiTextureUsage, interpolator.uiTextureFormat, optional: true),
                .metalFX(
                    interpolator.distortionTexture, .shaderRead, nil, output, offset: SIMD2(interpolator.distortionOffsetX, interpolator.distortionOffsetY),
                    content: SIMD2(interpolator.distortionWidth, interpolator.distortionHeight), optional: true),
                .metalFX(
                    interpolator.outputTexture, interpolator.outputTextureUsage, interpolator.outputTextureFormat, output, offset: SIMD2(interpolator.outputOffsetX, interpolator.outputOffsetY),
                    access: .write(stages: .dispatch))
            ])
    }
}

extension PassResourceUsage {
    fileprivate static func metalFX(
        _ texture: (any MTLTexture)?, _ usage: MTLTextureUsage, _ format: MTLPixelFormat?, _ extent: SIMD2<Int>? = nil, offset: SIMD2<Int> = .zero, content: SIMD2<Int> = .zero, optional: Bool = false,
        access: ResourceAccess = .read(stages: .dispatch)
    ) throws(MetalPipelineError) -> Self? {
        switch texture {
        case nil where optional: return nil
        case let texture?:
            try PassGraph.require(
                texture.textureType == .type2D && !texture.isFramebufferOnly && texture.storageMode != .memoryless && texture.usage.isSuperset(of: usage), subject: "MetalFX",
                message: "Incompatible texture type, storage or usage")
            try PassGraph.require(
                format.map { $0 == texture.pixelFormat } != false && extent.map { $0 == texture.pixelExtent } != false, subject: "MetalFX",
                message: "The texture format or dimensions do not match the effect")
            let bounds = texture.pixelExtent
            try PassGraph.require(
                all(offset .>= .zero) && all(offset .< bounds) && all(content .>= .zero) && all(content .<= bounds &- offset), subject: "MetalFX",
                message: "The content region lies outside its texture")
            try PassGraph.require(access.writeStages.isEmpty || texture.storageMode == .private, subject: "MetalFX", message: "The output texture requires private storage")
            return Self(resource: texture, access: access)
        case nil: throw .init(subject: "MetalFX", reason: .invalidPassUsage("A required texture is absent"))
        }
    }
}

extension MTLTexture { fileprivate var pixelExtent: SIMD2<Int> { SIMD2(width, height) } }
