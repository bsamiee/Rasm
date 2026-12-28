internal import Containers
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
@unsafe @preconcurrency public import MetalFX
internal import Synchronization
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

final class MetalFXResources: Sendable {
    private struct SpatialKey: Hashable, Sendable {
        let formats: [MTLPixelFormat]
        let input: SIMD2<Int>
        let output: SIMD2<Int>
        let mode: MTLFXSpatialScalerColorProcessingMode
    }

    private let spatialScalers = Mutex(BoundedCache<SpatialKey, any MTL4FXSpatialScaler>(capacity: 8))

    func spatial(source: any MTLTexture, target: any MTLTexture, mode: MTLFXSpatialScalerColorProcessingMode, device: any MTLDevice) throws(RenderingError) -> any MTL4FXSpatialScaler {
        let key = SpatialKey(formats: [source.pixelFormat, target.pixelFormat], input: source.pixelExtent, output: target.pixelExtent, mode: mode)
        try RenderingError.require(MTLFXSpatialScalerDescriptor.supportsMetal4FX(device), .metalFX)
        try RenderingError.require(all(key.input .<= key.output), .parameters)
        return try spatialScalers.value(forKey: key) { () throws(RenderingError) in
            let descriptor = MTLFXSpatialScalerDescriptor()
            (descriptor.colorTextureFormat, descriptor.outputTextureFormat) = (source.pixelFormat, target.pixelFormat)
            (descriptor.inputWidth, descriptor.inputHeight) = (key.input.x, key.input.y)
            (descriptor.outputWidth, descriptor.outputHeight) = (key.output.x, key.output.y)
            descriptor.colorProcessingMode = mode
            return switch descriptor.makeSpatialScaler(device: device, compiler: try device.sharedCompiler()) {
            case let scaler?: scaler
            case nil: throw .unavailable(.spatialScaler)
            }
        }
    }
}

private struct EffectTexture<Effect, Descriptor> {
    let texture: (any MTLTexture)?
    let field: ReferenceWritableKeyPath<Effect, (any MTLTexture)?>
    var format: ReferenceWritableKeyPath<Descriptor, MTLPixelFormat>? = nil
    var isEnabled: ReferenceWritableKeyPath<Descriptor, Bool>? = nil
}

private final class EffectHistory<Configuration: Equatable & Sendable, Effect: Sendable>: Sendable {
    private final class Submission: Sendable {
        let configuration: Configuration
        let formats: [MTLPixelFormat?]
        let revision: UInt64
        let time: Double
        let depthReversed: Bool
        let effect: Effect

        init(_ configuration: Configuration, formats: [MTLPixelFormat?], revision: UInt64, time: Double, depthReversed: Bool, effect: Effect) {
            self.configuration = configuration
            self.formats = formats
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

    func current(in history: FrameHistory, where fits: (Configuration) -> Bool) -> Effect? {
        state.withLock { state in
            let latest = state.recording ?? (state.owner === history ? state.committed : nil)
            return latest.flatMap { submission in fits(submission.configuration) ? submission.effect : nil }
        }
    }

    func encode<Descriptor>(
        _ textures: [EffectTexture<Effect, Descriptor>], _ configuration: Configuration, at time: Double, after previousTime: Double?, depthReversed: Bool, into graph: inout PassGraph,
        make: (any MTL4Compiler) throws(RenderingError) -> Effect, _ encode: (Effect, Bool, inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) {
        let formats = textures.filter { $0.format != nil || $0.isEnabled != nil }.map { $0.texture?.pixelFormat }
        let identity = ObjectIdentifier(self)
        let history = graph.history
        let device = graph.commandQueue.device
        let revision = history.revision
        try RenderingError.require(graph.submittedHistory[identity] == nil, .exclusiveFrame)
        let (submission, previous) = try state.withLock { state throws(RenderingError) -> (Submission, Submission?) in
            switch (state.recording, state.owner) {
            case (.some, _): throw .unmet(.exclusiveFrame)
            case (_, let owner?) where owner !== history: throw .unmet(.sameQueue)
            default: ()
            }
            let previous = state.committed.flatMap { state.owner === history && $0.configuration == configuration && $0.formats == formats && $0.revision == revision ? $0 : nil }
            let effect: Effect =
                switch previous {
                case let previous?: previous.effect
                case nil: try make(device.sharedCompiler())
                }
            let submission = Submission(configuration, formats: formats, revision: revision, time: time, depthReversed: depthReversed, effect: effect)
            state.recording = submission
            return (submission, previous)
        }
        let effect = submission.effect
        textures.forEach { effect[keyPath: $0.field] = $0.texture }
        defer { textures.forEach { effect[keyPath: $0.field] = nil } }
        try encode(effect, previous.map { $0.time != previousTime || $0.depthReversed != depthReversed } ?? true, &graph)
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

    @MemberwiseInit(.public) public struct Frame: Sendable {
        public let color: any MTLTexture
        public let depth: any MTLTexture
        public let motion: any MTLTexture
        @Init(label: "into") public let output: any MTLTexture
        @Init(label: "at") public let time: Double
        public var previousTime: Double? = nil
        public var jitter: SIMD2<Float> = .zero
        public var motionScale: SIMD2<Float> = SIMD2(repeating: 1)
        public var motionIncludesJitter: Bool = false
        public var depthReversed: Bool = false
        public var reactiveMask: (any MTLTexture)? = nil
        public var exposure: Exposure? = nil
        public var preExposure: Float = 1
        public var inputRegion: MTLRegion? = nil
    }

    private struct Configuration: Equatable, Sendable {
        let input: SIMD2<Int>
        let output: SIMD2<Int>
        let automaticExposure: Bool
        let jitteredMotion: Bool
        let outputResolutionMotion: Bool
        let contentScales: ClosedRange<Float>?
    }

    private let history = EffectHistory<Configuration, any MTL4FXTemporalScaler>()

    public init() {}

    public func reset() { history.reset() }

    fileprivate func scaler(from input: SIMD2<Int>, to output: SIMD2<Int>, in frames: FrameHistory) -> (any MTL4FXTemporalScaler)? {
        history.current(in: frames) { configuration in configuration.input == input && configuration.output == output }
    }

    fileprivate func encode(_ frame: Frame, into graph: inout PassGraph) throws(RenderingError) {
        let device = graph.commandQueue.device
        let (input, output) = (frame.color.pixelExtent, frame.output.pixelExtent)
        let content = try frame.inputRegion?.content(in: input) ?? (origin: .zero, extent: input)
        try RenderingError.require(MTLFXTemporalScalerDescriptor.supportsMetal4FX(device), .metalFX)
        try RenderingError.require(all(input .<= output), .matchingExtent)
        try RenderingError.require(
            frame.time.isFinite && frame.previousTime?.isFinite != false && frame.jitter.isFinite && frame.motionScale.isFinite && frame.preExposure.isFinite && frame.preExposure > 0,
            .parameters)
        let contentScales = try frame.inputRegion.map { _ throws(RenderingError) in
            let lower = MTLFXTemporalScalerDescriptor.supportedInputContentMinScale(device: device)
            let upper = MTLFXTemporalScalerDescriptor.supportedInputContentMaxScale(device: device)
            let scale = SIMD2<Float>(output) / SIMD2<Float>(content.extent)
            try RenderingError.require(lower.isFinite && upper.isFinite && all(scale .>= SIMD2(repeating: lower)) && all(scale .<= SIMD2(repeating: upper)), .parameters)
            let cross = Double(output.x) * Double(content.extent.y) - Double(output.y) * Double(content.extent.x)
            try RenderingError.require(abs(cross) < Double(output.max()), .matchingExtent)
            return lower...upper
        }
        let configuration = Configuration(
            input: input, output: output, automaticExposure: frame.exposure.map { $0.texture == nil } ?? false, jitteredMotion: frame.motionIncludesJitter,
            outputResolutionMotion: frame.motion.pixelExtent != input, contentScales: contentScales)
        let textures: [EffectTexture<any MTL4FXTemporalScaler, MTLFXTemporalScalerDescriptor>] = [
            .init(texture: frame.color, field: \.colorTexture, format: \.colorTextureFormat), .init(texture: frame.depth, field: \.depthTexture, format: \.depthTextureFormat),
            .init(texture: frame.motion, field: \.motionTexture, format: \.motionTextureFormat), .init(texture: frame.output, field: \.outputTexture, format: \.outputTextureFormat),
            .init(texture: frame.reactiveMask, field: \.reactiveMaskTexture, format: \.reactiveMaskTextureFormat, isEnabled: \.isReactiveMaskTextureEnabled),
            .init(texture: frame.exposure?.texture, field: \.exposureTexture)
        ]
        try history.encode(
            textures, configuration, at: frame.time, after: frame.previousTime, depthReversed: frame.depthReversed, into: &graph,
            make: { compiler throws(RenderingError) in
                let descriptor = MTLFXTemporalScalerDescriptor()
                textures.describe(descriptor)
                (descriptor.inputWidth, descriptor.inputHeight) = (input.x, input.y)
                (descriptor.outputWidth, descriptor.outputHeight) = (output.x, output.y)
                descriptor.isAutoExposureEnabled = configuration.automaticExposure
                descriptor.isJitteredMotionVectorsEnabled = configuration.jitteredMotion
                descriptor.isOutputResolutionMotionVectorsEnabled = configuration.outputResolutionMotion
                descriptor.isInputContentPropertiesEnabled = contentScales != nil
                descriptor.inputContentMinScale = contentScales?.lowerBound ?? descriptor.inputContentMinScale
                descriptor.inputContentMaxScale = contentScales?.upperBound ?? descriptor.inputContentMaxScale
                return switch descriptor.makeTemporalScaler(device: device, compiler: compiler) {
                case let scaler?: scaler
                case nil: throw .unavailable(.temporalScaler)
                }
            },
            { scaler, resets, graph throws(RenderingError) in
                let origin = content.origin
                scaler.reset = resets
                (scaler.inputContentWidth, scaler.inputContentHeight) = (content.extent.x, content.extent.y)
                (scaler.colorContentOffsetX, scaler.colorContentOffsetY) = (origin.x, origin.y)
                (scaler.depthContentOffsetX, scaler.depthContentOffsetY) = (origin.x, origin.y)
                (scaler.motionContentOffsetX, scaler.motionContentOffsetY) = configuration.outputResolutionMotion ? (0, 0) : (origin.x, origin.y)
                (scaler.reactiveMaskContentOffsetX, scaler.reactiveMaskContentOffsetY) = frame.reactiveMask == nil ? (0, 0) : (origin.x, origin.y)
                (scaler.jitterOffsetX, scaler.jitterOffsetY) = (frame.jitter.x, frame.jitter.y)
                (scaler.motionVectorScaleX, scaler.motionVectorScaleY) = (frame.motionScale.x, frame.motionScale.y)
                scaler.isDepthReversed = frame.depthReversed
                scaler.preExposure = frame.preExposure
                try graph.encode(scaler)
            })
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
    }

    private struct Configuration: Equatable, Sendable {
        let input: SIMD2<Int>
        let output: SIMD2<Int>
        let automaticExposure: Bool
    }

    private let history = EffectHistory<Configuration, any MTL4FXTemporalDenoisedScaler>()

    public init() {}

    public func reset() { history.reset() }

    fileprivate func scaler(from input: SIMD2<Int>, to output: SIMD2<Int>, in frames: FrameHistory) -> (any MTL4FXTemporalDenoisedScaler)? {
        history.current(in: frames) { configuration in configuration.input == input && configuration.output == output }
    }

    fileprivate func encode(_ frame: Frame, into graph: inout PassGraph) throws(RenderingError) {
        let device = graph.commandQueue.device
        let (input, output) = (frame.color.pixelExtent, frame.output.pixelExtent)
        let configuration = Configuration(input: input, output: output, automaticExposure: frame.exposure.map { $0.texture == nil } ?? false)
        try RenderingError.require(MTLFXTemporalDenoisedScalerDescriptor.supportsMetal4FX(device), .metalFX)
        try RenderingError.require(all(input .<= output), .matchingExtent)
        try RenderingError.require(frame.time.isFinite && frame.jitter.isFinite && frame.motionScale.isFinite && frame.preExposure.isFinite && frame.preExposure > 0, .parameters)
        let textures: [EffectTexture<any MTL4FXTemporalDenoisedScaler, MTLFXTemporalDenoisedScalerDescriptor>] = [
            .init(texture: frame.color, field: \.colorTexture, format: \.colorTextureFormat), .init(texture: frame.depth, field: \.depthTexture, format: \.depthTextureFormat),
            .init(texture: frame.motion, field: \.motionTexture, format: \.motionTextureFormat),
            .init(texture: frame.diffuseAlbedo, field: \.diffuseAlbedoTexture, format: \.diffuseAlbedoTextureFormat),
            .init(texture: frame.specularAlbedo, field: \.specularAlbedoTexture, format: \.specularAlbedoTextureFormat),
            .init(texture: frame.normal, field: \.normalTexture, format: \.normalTextureFormat), .init(texture: frame.roughness, field: \.roughnessTexture, format: \.roughnessTextureFormat),
            .init(texture: frame.specularHitDistance, field: \.specularHitDistanceTexture, format: \.specularHitDistanceTextureFormat, isEnabled: \.isSpecularHitDistanceTextureEnabled),
            .init(texture: frame.denoiseStrengthMask, field: \.denoiseStrengthMaskTexture, format: \.denoiseStrengthMaskTextureFormat, isEnabled: \.isDenoiseStrengthMaskTextureEnabled),
            .init(texture: frame.transparencyOverlay, field: \.transparencyOverlayTexture, format: \.transparencyOverlayTextureFormat, isEnabled: \.isTransparencyOverlayTextureEnabled),
            .init(texture: frame.reactiveMask, field: \.reactiveMaskTexture, format: \.reactiveMaskTextureFormat, isEnabled: \.isReactiveMaskTextureEnabled),
            .init(texture: frame.exposure?.texture, field: \.exposureTexture), .init(texture: frame.output, field: \.outputTexture, format: \.outputTextureFormat)
        ]
        try history.encode(
            textures, configuration, at: frame.time, after: frame.previousTime, depthReversed: frame.depthReversed, into: &graph,
            make: { compiler throws(RenderingError) in
                let descriptor = MTLFXTemporalDenoisedScalerDescriptor()
                textures.describe(descriptor)
                (descriptor.inputWidth, descriptor.inputHeight) = (input.x, input.y)
                (descriptor.outputWidth, descriptor.outputHeight) = (output.x, output.y)
                descriptor.isAutoExposureEnabled = configuration.automaticExposure
                return switch descriptor.makeTemporalDenoisedScaler(device: device, compiler: compiler) {
                case let scaler?: scaler
                case nil: throw .unavailable(.denoiser)
                }
            },
            { scaler, resets, graph throws(RenderingError) in
                scaler.shouldResetHistory = resets
                (scaler.jitterOffsetX, scaler.jitterOffsetY) = (frame.jitter.x, frame.jitter.y)
                (scaler.motionVectorScaleX, scaler.motionVectorScaleY) = (frame.motionScale.x, frame.motionScale.y)
                scaler.isDepthReversed = frame.depthReversed
                scaler.preExposure = frame.preExposure
                scaler.worldToViewMatrix = frame.worldToView
                scaler.viewToClipMatrix = frame.viewToClip
                try graph.encode(scaler)
            })
    }
}

public final class FrameInterpolator: Sendable {
    public enum Scaler: Sendable {
        case upscaler(TemporalUpscaler)
        case denoiser(TemporalDenoiser)

        fileprivate func current(from input: SIMD2<Int>, to output: SIMD2<Int>, in frames: FrameHistory) -> (any MTLFXFrameInterpolatableScaler)? {
            switch self {
            case .upscaler(let upscaler): upscaler.scaler(from: input, to: output, in: frames)
            case .denoiser(let denoiser): denoiser.scaler(from: input, to: output, in: frames)
            }
        }
    }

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
        public var inputRegion: MTLRegion? = nil
    }

    private struct Configuration: Equatable, Sendable {
        let color: SIMD2<Int>
        let input: SIMD2<Int>
        let output: SIMD2<Int>
        let scaler: (any MTLFXFrameInterpolatableScaler)?

        static func == (lhs: Self, rhs: Self) -> Bool { (lhs.color, lhs.input, lhs.output) == (rhs.color, rhs.input, rhs.output) && lhs.scaler === rhs.scaler }
    }

    private let scaler: Scaler?
    private let history = EffectHistory<Configuration, any MTL4FXFrameInterpolator>()

    public init(following scaler: Scaler? = nil) { self.scaler = scaler }

    public func reset() { history.reset() }

    fileprivate func encode(_ frame: Frame, into graph: inout PassGraph) throws(RenderingError) {
        let device = graph.commandQueue.device
        let (input, output) = (frame.depth.pixelExtent, frame.output.pixelExtent)
        let content = try frame.inputRegion?.content(in: input) ?? (origin: .zero, extent: input)
        let aspectRatio = frame.aspectRatio ?? Float(output.x) / Float(output.y)
        let interval = Float(frame.time - frame.previousTime)
        let configuration = Configuration(color: frame.color.pixelExtent, input: input, output: output, scaler: scaler?.current(from: input, to: output, in: graph.history))
        try RenderingError.require(MTLFXFrameInterpolatorDescriptor.supportsMetal4FX(device), .metalFX)
        try RenderingError.require(
            frame.jitter.isFinite && frame.motionScale.isFinite && frame.depthRange.upperBound.isFinite && frame.depthRange.lowerBound > 0 && interval.isFinite && interval > 0
                && aspectRatio.isFinite && aspectRatio > 0 && frame.fieldOfView > 0 && frame.fieldOfView < 180, .parameters)
        let textures: [EffectTexture<any MTL4FXFrameInterpolator, MTLFXFrameInterpolatorDescriptor>] = [
            .init(texture: frame.color, field: \.colorTexture, format: \.colorTextureFormat),
            .init(texture: frame.previousColor, field: \.prevColorTexture, isEnabled: \.requiresPrevColorTexture),
            .init(texture: frame.depth, field: \.depthTexture, format: \.depthTextureFormat), .init(texture: frame.motion, field: \.motionTexture, format: \.motionTextureFormat),
            .init(texture: frame.overlay, field: \.uiTexture, format: \.uiTextureFormat),
            .init(texture: frame.distortion, field: \.distortionTexture, isEnabled: \.isDistortionTextureEnabled),
            .init(texture: frame.output, field: \.outputTexture, format: \.outputTextureFormat)
        ]
        try history.encode(
            textures, configuration, at: frame.time, after: frame.previousTime, depthReversed: frame.depthReversed, into: &graph,
            make: { compiler throws(RenderingError) in
                let descriptor = MTLFXFrameInterpolatorDescriptor()
                textures.describe(descriptor)
                descriptor.scaler = configuration.scaler
                (descriptor.inputWidth, descriptor.inputHeight) = (input.x, input.y)
                (descriptor.outputWidth, descriptor.outputHeight) = (output.x, output.y)
                return switch descriptor.makeFrameInterpolator(device: device, compiler: compiler) {
                case let interpolator?: interpolator
                case nil: throw .unavailable(.frameInterpolator)
                }
            },
            { interpolator, resets, graph throws(RenderingError) in
                interpolator.shouldResetHistory = resets
                interpolator.deltaTime = interval
                (interpolator.contentWidth, interpolator.contentHeight) = (content.extent.x, content.extent.y)
                (interpolator.depthContentOffsetX, interpolator.depthContentOffsetY) = (content.origin.x, content.origin.y)
                (interpolator.motionContentOffsetX, interpolator.motionContentOffsetY) = (content.origin.x, content.origin.y)
                (interpolator.distortionWidth, interpolator.distortionHeight) = frame.distortion == nil ? (0, 0) : (output.x, output.y)
                (interpolator.nearPlane, interpolator.farPlane) = (frame.depthRange.lowerBound, frame.depthRange.upperBound)
                (interpolator.fieldOfView, interpolator.aspectRatio) = (frame.fieldOfView, aspectRatio)
                interpolator.worldToViewMatrix = frame.worldToView
                interpolator.viewToClipMatrix = frame.viewToClip
                (interpolator.jitterOffsetX, interpolator.jitterOffsetY) = (frame.jitter.x, frame.jitter.y)
                (interpolator.motionVectorScaleX, interpolator.motionVectorScaleY) = (frame.motionScale.x, frame.motionScale.y)
                interpolator.isDepthReversed = frame.depthReversed
                interpolator.isUITextureComposited = frame.overlayIncludesColor
                try graph.encode(interpolator)
            })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Array {
    fileprivate func describe<Effect, Descriptor>(_ descriptor: Descriptor) where Element == EffectTexture<Effect, Descriptor> {
        lazy.compactMap { entry in entry.format.map { field in (field, entry.texture?.pixelFormat ?? .invalid) } }.forEach { field, format in descriptor[keyPath: field] = format }
        lazy.compactMap { entry in entry.isEnabled.map { field in (field, entry.texture != nil) } }.forEach { field, isEnabled in descriptor[keyPath: field] = isEnabled }
    }
}

extension MTLRegion {
    fileprivate func content(in bounds: SIMD2<Int>) throws(RenderingError) -> (origin: SIMD2<Int>, extent: SIMD2<Int>) {
        let (start, extent) = (SIMD2(origin.x, origin.y), SIMD2(size.width, size.height))
        try RenderingError.require(origin.z == 0 && size.depth == 1 && all(start .>= .zero) && all(extent .> .zero) && all(extent .<= bounds &- start), .region)
        return (start, extent)
    }
}

extension PassGraph {
    public mutating func encode(_ frame: TemporalUpscaler.Frame, using upscaler: TemporalUpscaler) throws(RenderingError) { try upscaler.encode(frame, into: &self) }

    public mutating func encode(_ frame: TemporalDenoiser.Frame, using denoiser: TemporalDenoiser) throws(RenderingError) { try denoiser.encode(frame, into: &self) }

    public mutating func encode(_ frame: FrameInterpolator.Frame, using interpolator: FrameInterpolator) throws(RenderingError) { try interpolator.encode(frame, into: &self) }

    mutating func encode(scaling source: any MTLTexture, to target: any MTLTexture, mode: MTLFXSpatialScalerColorProcessingMode) throws(RenderingError) {
        let scaler = try history.metalFX.spatial(source: source, target: target, mode: mode, device: commandQueue.device)
        (scaler.colorTexture, scaler.outputTexture) = (source, target)
        (scaler.inputContentWidth, scaler.inputContentHeight) = (source.width, source.height)
        defer { (scaler.colorTexture, scaler.outputTexture) = (nil, nil) }
        try encode(scaler)
    }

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
            try RenderingError.require(access.writes.isEmpty || texture.storageMode == .private, .storageMode(.private))
            return Self(resource: texture, access: access)
        case nil: throw .unmet(.requiredInput)
        }
    }
}

extension MTLTexture { fileprivate var pixelExtent: SIMD2<Int> { SIMD2(width, height) } }

extension SIMD where Scalar: FloatingPoint { package var isFinite: Bool { indices.allSatisfy { lane in self[lane].isFinite } } }
