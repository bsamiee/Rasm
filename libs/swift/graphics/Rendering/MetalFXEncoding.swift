internal import Containers
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
@unsafe @preconcurrency public import MetalFX
internal import Synchronization
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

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

final class MetalFXResources: Sendable {
    private struct SpatialKey: Hashable, Sendable {
        let layout: ScalingLayout
        let mode: MTLFXSpatialScalerColorProcessingMode
    }

    private static let defaultSpatialCacheCapacity = 8

    private let compiler = Mutex<(any MTL4Compiler)?>(nil)
    private let spatialScalers = Mutex(BoundedCache<SpatialKey, any MTL4FXSpatialScaler>(capacity: defaultSpatialCacheCapacity))

    func compiler(for device: any MTLDevice) throws(RenderingError) -> any MTL4Compiler {
        try compiler.withLock { compiler throws(RenderingError) in
            switch compiler {
            case let cached?: return cached
            case nil:
                let created = try RenderingError.bridging(as: { error in .creationFailed(.compiler, error) }) { try device.makeCompiler(descriptor: MTL4CompilerDescriptor()) }
                compiler = created
                return created
            }
        }
    }

    func spatial(source: any MTLTexture, target: any MTLTexture, mode: MTLFXSpatialScalerColorProcessingMode, device: any MTLDevice) throws(RenderingError) -> any MTL4FXSpatialScaler {
        let layout = ScalingLayout(input: source, output: target)
        try RenderingError.require(MTLFXSpatialScalerDescriptor.supportsMetal4FX(device), .metalFX)
        try RenderingError.require(source.device === device && target.device === device, .sameDevice)
        try RenderingError.require(!StorageIdentity.overlaps(source, target), .disjointStorage)
        try RenderingError.require(source.textureType == .type2D && target.textureType == .type2D, .textureType(.type2D))
        try RenderingError.require(target.storageMode == .private, .storageMode(.private))
        try RenderingError.require(all(layout.input .<= layout.output), .parameters)
        let key = SpatialKey(layout: layout, mode: mode)
        return try spatialScalers.withLock { cache throws(RenderingError) in
            try cache.value(forKey: key) { () throws(RenderingError) in
                let descriptor = MTLFXSpatialScalerDescriptor()
                descriptor.colorTextureFormat = layout.inputFormat
                descriptor.outputTextureFormat = layout.outputFormat
                descriptor.inputWidth = layout.input.x
                descriptor.inputHeight = layout.input.y
                descriptor.outputWidth = layout.output.x
                descriptor.outputHeight = layout.output.y
                descriptor.colorProcessingMode = mode
                return switch descriptor.makeSpatialScaler(device: device, compiler: try compiler(for: device)) {
                case let scaler?: scaler
                case nil: throw .unavailable(.spatialScaler)
                }
            }
        }
    }
}

private final class EffectHistory<Configuration: Equatable & Sendable, Effect: Sendable>: Sendable {
    private final class Submission: Sendable {
        let configuration: Configuration
        let revision: UInt64
        let time: Double
        let depthReversed: Bool
        let effect: Effect

        init(_ configuration: Configuration, revision: UInt64, time: Double, depthReversed: Bool, effect: Effect) {
            self.configuration = configuration
            self.revision = revision
            self.time = time
            self.depthReversed = depthReversed
            self.effect = effect
        }
    }

    private struct State {
        weak var owner: FrameHistory?
        weak var recording: Submission?
        var committed: Submission?
    }

    private let state = Mutex(State())

    func reset() { state.withLock { $0 = State() } }

    func encode(
        _ configuration: Configuration, at time: Double, after previousTime: Double?, depthReversed: Bool, into graph: inout PassGraph,
        make: (any MTL4Compiler) throws(RenderingError) -> Effect, _ encode: (Effect, Bool, inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) {
        let identity = ObjectIdentifier(self)
        let history = graph.history
        let device = graph.commandQueue.device
        let revision = history.revision
        switch graph.submittedHistory[identity] {
        case .some: throw .unmet(.exclusiveFrame)
        case nil: ()
        }
        let (submission, previous) = try state.withLock { state throws(RenderingError) -> (Submission, Submission?) in
            switch (state.recording, state.owner) {
            case (.some, _): throw .unmet(.exclusiveFrame)
            case (_, let owner?) where owner !== history: throw .unmet(.sameQueue)
            default: ()
            }
            let previous = state.committed.flatMap { state.owner === history && $0.configuration == configuration && $0.revision == revision ? $0 : nil }
            let effect: Effect =
                switch previous {
                case let previous?: previous.effect
                case nil: try make(history.metalFX.compiler(for: device))
                }
            let submission = Submission(configuration, revision: revision, time: time, depthReversed: depthReversed, effect: effect)
            state.recording = submission
            return (submission, previous)
        }
        try encode(submission.effect, previous.map { $0.time != previousTime || $0.depthReversed != depthReversed } ?? true, &graph)
        state.withLock { state in
            switch (state.recording, previous) {
            case (let recording?, .some) where recording === submission: state.committed = nil
            default: ()
            }
        }
        graph.submittedHistory[identity] = { [self] in
            state.withLock { state in
                switch state.recording {
                case let recording? where recording === submission:
                    state.owner = history
                    state.committed = submission
                    state.recording = nil
                default: ()
                }
            }
        }
    }
}

public final class TemporalUpscaler: Sendable {
    public enum Exposure: Sendable {
        case automatic
        case texture(any MTLTexture)

        fileprivate var texture: (any MTLTexture)? {
            switch self {
            case .automatic: nil
            case .texture(let texture): texture
            }
        }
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
        public let inputRegion: MTLRegion?

        public init(
            color: any MTLTexture, depth: any MTLTexture, motion: any MTLTexture, into output: any MTLTexture, at time: Double, previousTime: Double? = nil, jitter: SIMD2<Float> = .zero,
            motionScale: SIMD2<Float> = SIMD2(repeating: 1), motionIncludesJitter: Bool = false, depthReversed: Bool = false, reactiveMask: (any MTLTexture)? = nil, exposure: Exposure? = nil,
            preExposure: Float = 1, inputRegion: MTLRegion? = nil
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
            self.inputRegion = inputRegion
        }
    }

    private struct Configuration: Equatable, Sendable {
        let layout: ScalingLayout
        let depth: MTLPixelFormat
        let motion: MTLPixelFormat
        let reactiveMask: MTLPixelFormat?
        let automaticExposure: Bool
        let jitteredMotion: Bool
        let outputResolutionMotion: Bool
        let dynamicScale: ClosedRange<Float>?
    }

    private let history = EffectHistory<Configuration, any MTL4FXTemporalScaler>()

    public init() {}

    public func reset() { history.reset() }

    fileprivate func encode(_ frame: Frame, into graph: inout PassGraph) throws(RenderingError) {
        let device = graph.commandQueue.device
        let layout = ScalingLayout(input: frame.color, output: frame.output)
        let motionExtent = frame.motion.pixelExtent
        let content = frame.inputRegion.map { SIMD2($0.size.width, $0.size.height) } ?? layout.input
        let origin = frame.inputRegion.map { SIMD2($0.origin.x, $0.origin.y) } ?? .zero
        let motionAtOutputResolution = motionExtent != layout.input
        let exposureTexture = frame.exposure?.texture
        let dimensions =
            frame.depth.pixelExtent == layout.input && (motionExtent == layout.input || motionExtent == layout.output) && all(layout.input .<= layout.output)
            && (frame.reactiveMask?.pixelExtent ?? layout.input) == layout.input
        let exposed = exposureTexture.map { texture in texture.pixelFormat == .r16Float && texture.pixelExtent == SIMD2(repeating: 1) } ?? true
        let validTime = frame.time.isFinite && frame.previousTime?.isFinite != false
        let finite = [frame.preExposure, frame.jitter.x, frame.jitter.y, frame.motionScale.x, frame.motionScale.y].allSatisfy(\.isFinite)
        try RenderingError.require(MTLFXTemporalScalerDescriptor.supportsMetal4FX(device), .metalFX)
        try requireTextures([frame.color, frame.depth, frame.motion, frame.reactiveMask, exposureTexture], into: frame.output, on: device)
        try RenderingError.require(dimensions, .matchingExtent)
        try RenderingError.require(exposed, .pixelFormat(.r16Float))
        try RenderingError.require(validTime && finite && frame.preExposure > 0, .parameters)
        let dynamicScale = try frame.inputRegion.map { region throws(RenderingError) in
            try RenderingError.require(
                region.origin.z == 0 && region.size.depth == 1 && all(origin .>= .zero) && all(origin .< layout.input) && all(content .> .zero) && all(content .<= layout.input &- origin), .region)
            let lower = MTLFXTemporalScalerDescriptor.supportedInputContentMinScale(device: device)
            let upper = MTLFXTemporalScalerDescriptor.supportedInputContentMaxScale(device: device)
            let scale = SIMD2<Float>(layout.output) / SIMD2<Float>(content)
            try RenderingError.require(lower.isFinite && upper.isFinite && all(scale .>= SIMD2(repeating: lower)) && all(scale .<= SIMD2(repeating: upper)), .parameters)
            let cross = Double(layout.output.x) * Double(content.y) - Double(layout.output.y) * Double(content.x)
            try RenderingError.require(abs(cross) < Double(max(layout.output.x, layout.output.y)), .matchingExtent)
            return lower...upper
        }
        let configuration = Configuration(
            layout: layout, depth: frame.depth.pixelFormat, motion: frame.motion.pixelFormat, reactiveMask: frame.reactiveMask?.pixelFormat, automaticExposure: frame.exposure.map { $0.texture == nil } ?? false,
            jitteredMotion: frame.motionIncludesJitter, outputResolutionMotion: motionAtOutputResolution, dynamicScale: dynamicScale)
        try history.encode(
            configuration, at: frame.time, after: frame.previousTime, depthReversed: frame.depthReversed, into: &graph,
            make: { compiler throws(RenderingError) in try Self.makeScaler(configuration, device: device, compiler: compiler) }
        ) { scaler, resets, graph throws(RenderingError) in
            Self.bind(frame, to: scaler)
            defer { Self.bind(nil, to: scaler) }
            scaler.reset = resets
            (scaler.inputContentWidth, scaler.inputContentHeight) = (content.x, content.y)
            (scaler.colorContentOffsetX, scaler.colorContentOffsetY) = (origin.x, origin.y)
            (scaler.depthContentOffsetX, scaler.depthContentOffsetY) = (origin.x, origin.y)
            (scaler.motionContentOffsetX, scaler.motionContentOffsetY) = motionAtOutputResolution ? (0, 0) : (origin.x, origin.y)
            (scaler.reactiveMaskContentOffsetX, scaler.reactiveMaskContentOffsetY) = frame.reactiveMask == nil ? (0, 0) : (origin.x, origin.y)
            (scaler.jitterOffsetX, scaler.jitterOffsetY) = (frame.jitter.x, frame.jitter.y)
            (scaler.motionVectorScaleX, scaler.motionVectorScaleY) = (frame.motionScale.x, frame.motionScale.y)
            scaler.isDepthReversed = frame.depthReversed
            scaler.preExposure = frame.preExposure
            try graph.encode(scaler)
        }
    }

    private static func bind(_ frame: Frame?, to scaler: any MTL4FXTemporalScaler) {
        scaler.colorTexture = frame?.color
        scaler.depthTexture = frame?.depth
        scaler.motionTexture = frame?.motion
        scaler.outputTexture = frame?.output
        scaler.reactiveMaskTexture = frame?.reactiveMask
        scaler.exposureTexture = frame?.exposure?.texture
    }

    private static func makeScaler(_ configuration: Configuration, device: any MTLDevice, compiler: any MTL4Compiler) throws(RenderingError) -> any MTL4FXTemporalScaler {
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
        configuration.dynamicScale.map { range in
            descriptor.isInputContentPropertiesEnabled = true
            descriptor.inputContentMinScale = range.lowerBound
            descriptor.inputContentMaxScale = range.upperBound
        }
        switch configuration.reactiveMask {
        case let format?:
            descriptor.isReactiveMaskTextureEnabled = true
            descriptor.reactiveMaskTextureFormat = format
        case nil: ()
        }
        return switch descriptor.makeTemporalScaler(device: device, compiler: compiler) {
        case let scaler?: scaler
        case nil: throw .unavailable(.temporalScaler)
        }
    }
}

public final class TemporalDenoiser: Sendable {
    @MemberwiseInit(.public) public struct Frame: Sendable {
        public let color: any MTLTexture
        public let depth: any MTLTexture
        public let motion: any MTLTexture
        public let diffuseAlbedo: any MTLTexture
        public let specularAlbedo: any MTLTexture
        public let normal: any MTLTexture
        public let roughness: any MTLTexture
        @Init(label: "into") public let output: any MTLTexture
        @Init(label: "at") public let time: Double
        public let worldToView: simd_float4x4
        public let viewToClip: simd_float4x4
        public var previousTime: Double? = nil
        public var jitter: SIMD2<Float> = .zero
        public var motionScale: SIMD2<Float> = SIMD2(repeating: 1)
        public var depthReversed: Bool = false
        public var specularHitDistance: (any MTLTexture)? = nil
        public var denoiseStrengthMask: (any MTLTexture)? = nil
        public var transparencyOverlay: (any MTLTexture)? = nil
        public var reactiveMask: (any MTLTexture)? = nil
        public var exposure: TemporalUpscaler.Exposure? = nil
        public var preExposure: Float = 1

        fileprivate var guides: [(any MTLTexture)?] { [depth, motion, diffuseAlbedo, specularAlbedo, normal, roughness, specularHitDistance, denoiseStrengthMask, transparencyOverlay, reactiveMask] }
    }

    private struct Configuration: Equatable, Sendable {
        let layout: ScalingLayout
        let guides: [MTLPixelFormat?]
        let automaticExposure: Bool
    }

    private let history = EffectHistory<Configuration, any MTL4FXTemporalDenoisedScaler>()

    public init() {}

    public func reset() { history.reset() }

    fileprivate func encode(_ frame: Frame, into graph: inout PassGraph) throws(RenderingError) {
        let device = graph.commandQueue.device
        let configuration = Configuration(
            layout: ScalingLayout(input: frame.color, output: frame.output), guides: frame.guides.map { $0?.pixelFormat }, automaticExposure: frame.exposure.map { $0.texture == nil } ?? false)
        let layout = configuration.layout
        let finite = [frame.preExposure, frame.jitter.x, frame.jitter.y, frame.motionScale.x, frame.motionScale.y].allSatisfy(\.isFinite)
        try RenderingError.require(MTLFXTemporalDenoisedScalerDescriptor.supportsMetal4FX(device), .metalFX)
        try requireTextures([frame.color, frame.exposure?.texture] + frame.guides, into: frame.output, on: device)
        try RenderingError.require(frame.guides.allSatisfy { $0.map { $0.pixelExtent == layout.input } ?? true } && all(layout.input .<= layout.output), .matchingExtent)
        try RenderingError.require(finite && frame.time.isFinite && frame.preExposure > 0, .parameters)
        try history.encode(
            configuration, at: frame.time, after: frame.previousTime, depthReversed: frame.depthReversed, into: &graph,
            make: { compiler throws(RenderingError) in try Self.makeScaler(for: frame, configuration, device: device, compiler: compiler) }
        ) { scaler, resets, graph throws(RenderingError) in
            Self.bind(frame, to: scaler)
            defer { Self.bind(nil, to: scaler) }
            scaler.shouldResetHistory = resets
            (scaler.jitterOffsetX, scaler.jitterOffsetY) = (frame.jitter.x, frame.jitter.y)
            (scaler.motionVectorScaleX, scaler.motionVectorScaleY) = (frame.motionScale.x, frame.motionScale.y)
            scaler.isDepthReversed = frame.depthReversed
            scaler.preExposure = frame.preExposure
            scaler.worldToViewMatrix = frame.worldToView
            scaler.viewToClipMatrix = frame.viewToClip
            try graph.encode(scaler)
        }
    }

    private static func bind(_ frame: Frame?, to scaler: any MTL4FXTemporalDenoisedScaler) {
        scaler.colorTexture = frame?.color
        scaler.depthTexture = frame?.depth
        scaler.motionTexture = frame?.motion
        scaler.diffuseAlbedoTexture = frame?.diffuseAlbedo
        scaler.specularAlbedoTexture = frame?.specularAlbedo
        scaler.normalTexture = frame?.normal
        scaler.roughnessTexture = frame?.roughness
        scaler.specularHitDistanceTexture = frame?.specularHitDistance
        scaler.denoiseStrengthMaskTexture = frame?.denoiseStrengthMask
        scaler.transparencyOverlayTexture = frame?.transparencyOverlay
        scaler.reactiveMaskTexture = frame?.reactiveMask
        scaler.exposureTexture = frame?.exposure?.texture
        scaler.outputTexture = frame?.output
    }

    private static func makeScaler(
        for frame: Frame, _ configuration: Configuration, device: any MTLDevice, compiler: any MTL4Compiler
    ) throws(RenderingError) -> any MTL4FXTemporalDenoisedScaler {
        let descriptor = MTLFXTemporalDenoisedScalerDescriptor()
        let layout = configuration.layout
        descriptor.colorTextureFormat = layout.inputFormat
        descriptor.outputTextureFormat = layout.outputFormat
        (descriptor.inputWidth, descriptor.inputHeight) = (layout.input.x, layout.input.y)
        (descriptor.outputWidth, descriptor.outputHeight) = (layout.output.x, layout.output.y)
        descriptor.depthTextureFormat = frame.depth.pixelFormat
        descriptor.motionTextureFormat = frame.motion.pixelFormat
        descriptor.diffuseAlbedoTextureFormat = frame.diffuseAlbedo.pixelFormat
        descriptor.specularAlbedoTextureFormat = frame.specularAlbedo.pixelFormat
        descriptor.normalTextureFormat = frame.normal.pixelFormat
        descriptor.roughnessTextureFormat = frame.roughness.pixelFormat
        descriptor.isSpecularHitDistanceTextureEnabled = frame.specularHitDistance != nil
        descriptor.specularHitDistanceTextureFormat = frame.specularHitDistance?.pixelFormat ?? .invalid
        descriptor.isDenoiseStrengthMaskTextureEnabled = frame.denoiseStrengthMask != nil
        descriptor.denoiseStrengthMaskTextureFormat = frame.denoiseStrengthMask?.pixelFormat ?? .invalid
        descriptor.isTransparencyOverlayTextureEnabled = frame.transparencyOverlay != nil
        descriptor.transparencyOverlayTextureFormat = frame.transparencyOverlay?.pixelFormat ?? .invalid
        descriptor.isReactiveMaskTextureEnabled = frame.reactiveMask != nil
        descriptor.reactiveMaskTextureFormat = frame.reactiveMask?.pixelFormat ?? .invalid
        descriptor.isAutoExposureEnabled = configuration.automaticExposure
        return switch descriptor.makeTemporalDenoisedScaler(device: device, compiler: compiler) {
        case let scaler?: scaler
        case nil: throw .unavailable(.denoiser)
        }
    }
}

public final class FrameInterpolator: Sendable {
    @MemberwiseInit(.public) public struct Frame: Sendable {
        public let color: any MTLTexture
        public let depth: any MTLTexture
        public let motion: any MTLTexture
        @Init(label: "into") public let output: any MTLTexture
        @Init(label: "between") public let previousTime: Double
        @Init(label: "and") public let time: Double
        public let fieldOfView: Float
        public let depthRange: ClosedRange<Float>
        public let worldToView: simd_float4x4
        public let viewToClip: simd_float4x4
        public var previousColor: (any MTLTexture)? = nil
        public var aspectRatio: Float? = nil
        public var jitter: SIMD2<Float> = .zero
        public var motionScale: SIMD2<Float> = SIMD2(repeating: 1)
        public var depthReversed: Bool = false
        public var overlay: (any MTLTexture)? = nil
        public var overlayIncludesColor: Bool = false
        public var distortion: (any MTLTexture)? = nil
    }

    private struct Configuration: Equatable, Sendable {
        let layout: ScalingLayout
        let input: SIMD2<Int>
        let depth: MTLPixelFormat
        let motion: MTLPixelFormat
        let overlay: MTLPixelFormat?
        let distorts: Bool
        let keepsPreviousColor: Bool
    }

    private let history = EffectHistory<Configuration, any MTL4FXFrameInterpolator>()

    public init() {}

    public func reset() { history.reset() }

    fileprivate func encode(_ frame: Frame, into graph: inout PassGraph) throws(RenderingError) {
        let device = graph.commandQueue.device
        let configuration = Configuration(
            layout: ScalingLayout(input: frame.color, output: frame.output), input: frame.depth.pixelExtent, depth: frame.depth.pixelFormat, motion: frame.motion.pixelFormat,
            overlay: frame.overlay?.pixelFormat, distorts: frame.distortion != nil, keepsPreviousColor: frame.previousColor == nil)
        let output = SIMD2<Float>(configuration.layout.output)
        let aspectRatio = frame.aspectRatio ?? output.x / output.y
        let interval = Float(frame.time - frame.previousTime)
        let finite = [frame.jitter.x, frame.jitter.y, frame.motionScale.x, frame.motionScale.y, frame.depthRange.upperBound, interval, aspectRatio].allSatisfy(\.isFinite)
        try RenderingError.require(MTLFXFrameInterpolatorDescriptor.supportsMetal4FX(device), .metalFX)
        try requireTextures([frame.color, frame.previousColor, frame.depth, frame.motion, frame.overlay, frame.distortion], into: frame.output, on: device)
        try RenderingError.require(frame.motion.pixelExtent == configuration.input, .matchingExtent)
        try RenderingError.require(finite && interval > 0 && aspectRatio > 0 && frame.depthRange.lowerBound > 0 && frame.fieldOfView > 0 && frame.fieldOfView < 180, .parameters)
        try history.encode(
            configuration, at: frame.time, after: frame.previousTime, depthReversed: frame.depthReversed, into: &graph,
            make: { compiler throws(RenderingError) in try Self.makeInterpolator(configuration, device: device, compiler: compiler) }
        ) { interpolator, resets, graph throws(RenderingError) in
            Self.bind(frame, to: interpolator)
            defer { Self.bind(nil, to: interpolator) }
            interpolator.shouldResetHistory = resets
            interpolator.deltaTime = interval
            (interpolator.nearPlane, interpolator.farPlane) = (frame.depthRange.lowerBound, frame.depthRange.upperBound)
            (interpolator.fieldOfView, interpolator.aspectRatio) = (frame.fieldOfView, aspectRatio)
            interpolator.worldToViewMatrix = frame.worldToView
            interpolator.viewToClipMatrix = frame.viewToClip
            (interpolator.jitterOffsetX, interpolator.jitterOffsetY) = (frame.jitter.x, frame.jitter.y)
            (interpolator.motionVectorScaleX, interpolator.motionVectorScaleY) = (frame.motionScale.x, frame.motionScale.y)
            interpolator.isDepthReversed = frame.depthReversed
            interpolator.isUITextureComposited = frame.overlayIncludesColor
            try graph.encode(interpolator)
        }
    }

    private static func bind(_ frame: Frame?, to interpolator: any MTL4FXFrameInterpolator) {
        interpolator.colorTexture = frame?.color
        interpolator.prevColorTexture = frame?.previousColor
        interpolator.depthTexture = frame?.depth
        interpolator.motionTexture = frame?.motion
        interpolator.uiTexture = frame?.overlay
        interpolator.distortionTexture = frame?.distortion
        interpolator.outputTexture = frame?.output
    }

    private static func makeInterpolator(_ configuration: Configuration, device: any MTLDevice, compiler: any MTL4Compiler) throws(RenderingError) -> any MTL4FXFrameInterpolator {
        let descriptor = MTLFXFrameInterpolatorDescriptor()
        let layout = configuration.layout
        descriptor.colorTextureFormat = layout.inputFormat
        descriptor.outputTextureFormat = layout.outputFormat
        descriptor.depthTextureFormat = configuration.depth
        descriptor.motionTextureFormat = configuration.motion
        descriptor.uiTextureFormat = configuration.overlay ?? .invalid
        (descriptor.inputWidth, descriptor.inputHeight) = (configuration.input.x, configuration.input.y)
        (descriptor.outputWidth, descriptor.outputHeight) = (layout.output.x, layout.output.y)
        descriptor.isDistortionTextureEnabled = configuration.distorts
        descriptor.requiresPrevColorTexture = !configuration.keepsPreviousColor
        return switch descriptor.makeFrameInterpolator(device: device, compiler: compiler) {
        case let interpolator?: interpolator
        case nil: throw .unavailable(.frameInterpolator)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func requireTextures(_ inputs: [(any MTLTexture)?], into output: any MTLTexture, on device: any MTLDevice) throws(RenderingError) {
    let inputs = inputs.compactMap(\.self)
    let textures = inputs + [output]
    try RenderingError.require(textures.allSatisfy { $0.device === device }, .sameDevice)
    try RenderingError.require(textures.allSatisfy { $0.textureType == .type2D }, .textureType(.type2D))
    try RenderingError.require(inputs.allSatisfy { !StorageIdentity.overlaps($0, output) }, .disjointStorage)
    try RenderingError.require(output.storageMode == .private, .storageMode(.private))
}

extension PassGraph {
    public mutating func encode(_ frame: TemporalUpscaler.Frame, using upscaler: TemporalUpscaler) throws(RenderingError) { try upscaler.encode(frame, into: &self) }

    public mutating func encode(_ frame: TemporalDenoiser.Frame, using denoiser: TemporalDenoiser) throws(RenderingError) { try denoiser.encode(frame, into: &self) }

    public mutating func encode(_ frame: FrameInterpolator.Frame, using interpolator: FrameInterpolator) throws(RenderingError) { try interpolator.encode(frame, into: &self) }

    public mutating func encode(_ scaler: any MTL4FXSpatialScaler) throws(RenderingError) {
        let input = SIMD2(scaler.inputWidth, scaler.inputHeight)
        let output = SIMD2(scaler.outputWidth, scaler.outputHeight)
        try metalFXPass(
            scaler, fence: \.fence, encode: scaler.encode,
            usages: [
                .metalFX(scaler.colorTexture, scaler.colorTextureUsage, scaler.colorTextureFormat, input, content: SIMD2(scaler.inputContentWidth, scaler.inputContentHeight)),
                .metalFX(scaler.outputTexture, scaler.outputTextureUsage, scaler.outputTextureFormat, output, access: .write(stages: .dispatch))
            ])
    }

    public mutating func encode(_ scaler: any MTL4FXTemporalScaler) throws(RenderingError) {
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

    public mutating func encode(_ scaler: any MTL4FXTemporalDenoisedScaler) throws(RenderingError) {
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

    public mutating func encode(_ interpolator: any MTL4FXFrameInterpolator) throws(RenderingError) {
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
    ) throws(RenderingError) -> Self? {
        switch texture {
        case nil where optional: return nil
        case let texture?:
            try RenderingError.require(texture.textureType == .type2D, .textureType(.type2D))
            try RenderingError.require(!texture.isFramebufferOnly && texture.storageMode != .memoryless, .storageMode(.private))
            try RenderingError.require(texture.usage.isSuperset(of: usage), .textureUsage(usage))
            try RenderingError.require(format.map { $0 == texture.pixelFormat } != false, .pixelFormat(format ?? texture.pixelFormat))
            try RenderingError.require(extent.map { $0 == texture.pixelExtent } != false, .matchingExtent)
            let bounds = texture.pixelExtent
            try RenderingError.require(all(offset .>= .zero) && all(offset .< bounds) && all(content .>= .zero) && all(content .<= bounds &- offset), .region)
            try RenderingError.require(access.writeStages.isEmpty || texture.storageMode == .private, .storageMode(.private))
            return Self(resource: texture, access: access)
        case nil: throw .unmet(.requiredInput)
        }
    }
}

extension MTLTexture { fileprivate var pixelExtent: SIMD2<Int> { SIMD2(width, height) } }
