internal import CoreGraphics
internal import Desktop
internal import Effects
internal import Foundation
internal import Interface
@unsafe @preconcurrency internal import Metal
internal import Observation
internal import OverlayLayout
internal import QuartzCore
internal import Rendering
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum ZoneAppearance: String, CaseIterable, Codable, Sendable {
    case system
    case glass
    case custom

    var shaderValue: ShaderZoneAppearance {
        switch self {
        case .system: .system
        case .glass: .glass
        case .custom: .custom
        }
    }
}

public enum FocusBorderStyle: String, CaseIterable, Codable, Sendable {
    case solid
    case rotatingGradient
    case aurora
    case sheen
    case ring
    case glow
    case dashed
    case breathingGlow
    case cornerBrackets
    case neonPulse
    case liquidShimmer
    case chromaticRim
    case magneticSnap

    var defaultCyclesPerSecond: Float {
        switch self {
        case .rotatingGradient, .neonPulse, .magneticSnap: 1
        case .aurora: 0.25
        case .sheen, .breathingGlow: 0.5
        case .liquidShimmer: 0.4
        case .solid, .ring, .glow, .dashed, .cornerBrackets, .chromaticRim: 0
        }
    }

    var shaderValue: ShaderBorderStyle {
        switch self {
        case .solid: .solid
        case .rotatingGradient: .rotatingGradient
        case .aurora: .aurora
        case .sheen: .sheen
        case .ring: .ring
        case .glow: .glow
        case .dashed: .dashed
        case .breathingGlow: .breathingGlow
        case .cornerBrackets: .cornerBrackets
        case .neonPulse: .neonPulse
        case .liquidShimmer: .liquidShimmer
        case .chromaticRim: .chromaticRim
        case .magneticSnap: .magneticSnap
        }
    }
}

public enum FocusBorderAlignment: String, CaseIterable, Codable, Sendable {
    case inside
    case center
    case outside

    var shaderValue: ShaderBorderAlignment {
        switch self {
        case .inside: .inside
        case .center: .center
        case .outside: .outside
        }
    }
}

public enum WindowProxyMode: String, CaseIterable, Codable, Sendable {
    case card
    case genie
    case dissolve
    case burn
    case wipe
    case pixelate
    case circle
    case edgePeek

    var shaderValue: ShaderWindowProxyMode {
        switch self {
        case .card: .card
        case .genie: .genie
        case .dissolve: .dissolve
        case .burn: .burn
        case .wipe: .wipe
        case .pixelate: .pixelate
        case .circle: .circle
        case .edgePeek: .edgePeek
        }
    }
}

enum HUDShaderPass: Hashable, Sendable {
    case radialMenu
    case zoneQuad(appearance: ZoneAppearance?)
    case zoneField(appearance: ZoneAppearance?)
    case tilingGuide(kind: GuideKind?)
    case focusBorder(style: FocusBorderStyle?, glowEnabled: Bool?)
    case windowProxy(mode: WindowProxyMode?)

    var entryPoints: (vertex: String, fragment: String) {
        switch self {
        case .radialMenu: ("window_control_radial_menu_vertex", "window_control_radial_menu_fragment")
        case .zoneQuad: ("window_control_zone_quad_vertex", "window_control_zone_overlay_fragment")
        case .zoneField: ("window_control_zone_field_vertex", "window_control_zone_field_fragment")
        case .tilingGuide: ("window_control_tiling_guide_vertex", "window_control_tiling_guide_fragment")
        case .focusBorder: ("window_control_focus_border_vertex", "window_control_focus_border_fragment")
        case .windowProxy: ("window_control_window_proxy_vertex", "window_control_window_proxy_fragment")
        }
    }

    var functionConstants: FunctionConstants {
        let values: [Int: FunctionConstantValue?] =
            switch self {
            case .radialMenu: [:]
            case .zoneQuad(let appearance), .zoneField(let appearance): [0: appearance.map { value in .uint32(value.shaderValue.rawValue) }]
            case .tilingGuide(let kind): [1: kind.map { value in .uint32(value.rawValue) }]
            case .focusBorder(let style, let glowEnabled): [0: style.map { value in .uint32(value.shaderValue.rawValue) }, 1: glowEnabled.map(FunctionConstantValue.bool)]
            case .windowProxy(let mode): [0: mode.map { value in .uint32(value.shaderValue.rawValue) }]
            }
        return FunctionConstants(values.compactMapValues(\.self))
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct OverlayLighting: Codable, Equatable, Sendable {
    public var angleDegrees: Float
    public var ambient: Float?

    public init(angleDegrees: Float = 45, ambient: Float? = nil) { (self.angleDegrees, self.ambient) = (angleDegrees, ambient) }

    func abi(ambient defaultAmbient: Float) -> OverlayLightingUniforms {
        let angle = (angleDegrees.isFinite ? angleDegrees : Self().angleDegrees).truncatingRemainder(dividingBy: 360) * (.pi / 180)
        let level = ambient.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil } ?? defaultAmbient
        return OverlayLightingUniforms(directionX: cos(angle), directionY: sin(angle), ambient: level)
    }
}

public struct WindowProxyStyle: Codable, Equatable, Sendable {
    public struct GenieTiming: Codable, Equatable, Sendable {
        public var near: ClosedRange<Float>
        public var far: ClosedRange<Float>
        public var fadeStart: Float

        public init(near: ClosedRange<Float> = 0...0.55, far: ClosedRange<Float> = 0.35...1, fadeStart: Float = 0.85) { (self.near, self.far, self.fadeStart) = (near, far, fadeStart) }
    }

    public struct RevealPattern: Codable, Equatable, Sendable {
        public var grainSize: Float
        public var burnDirectionalShare: Float

        public init(grainSize: Float = 0, burnDirectionalShare: Float = 0.35) { (self.grainSize, self.burnDirectionalShare) = (grainSize, burnDirectionalShare) }
    }

    public static let standard = Self()

    public var rimColor = SIMD4<Float>(1, 1, 1, 0.35)
    public var shadowColor = SIMD4<Float>(0, 0, 0, 0.28)
    public var burnColor = SIMD4<Float>(1, 0.48, 0.14, 0.92)
    public var shadowFeather: Float = 8
    public var rimWidth: Float = 1.5
    public var hdrBoost: Float = 0.15
    public var burnEmberWidth: Float = 1.5
    public var shadowOffset = SIMD2<Float>(0, 2)
    public var pixelBlockSize: Float = 6
    public var edgePeekExtent: Float = 12
    public var feather: Float = 0.18
    public var shadowPad: Float = 12
    public var genieTiming: GenieTiming?
    public var revealPattern: RevealPattern?
    public var pixelBlockGrowth: Float?

    public init() {}

    mutating func clamp() {
        (shadowFeather, rimWidth, hdrBoost, burnEmberWidth, edgePeekExtent, feather, shadowPad) = clampedHUDMetrics(
            shadowFeather, rimWidth, hdrBoost, burnEmberWidth, edgePeekExtent, feather, shadowPad)
        pixelBlockSize = clampedHUDMetric(pixelBlockSize, minimum: 1)
    }
}

struct HUDOverlayViewport {
    let size: CGSize
    let pixelScale: Float

    var abi: OverlayViewport { OverlayViewport(invSize: SIMD2(1 / Float(max(size.width, 1)), 1 / Float(max(size.height, 1))), pixelScale: pixelScale, invPixelScale: 1 / pixelScale) }
}

extension ZoneInstance {
    init(
        bounds: CGRect, fillColor: SIMD4<Float>, accentColor: SIMD4<Float>, borderColor: SIMD4<Float>, cornerRadii: BezelRadii = .uniform(BezelRadii.standardWindowCorner), borderWidth: Float = 1,
        glowRadius: Float = 8, sensitivityHalo: Float = 0, haloWidth: Float = 1, progress: Float = 1, flags: ZoneFlags = .continuousCorners, shadowOffset: SIMD2<Float> = .zero
    ) {
        self.init(
            bounds: bounds.overlayBounds, cornerRadii: cornerRadii.overlayRadii, fillColor: fillColor, accentColor: accentColor, borderColor: borderColor, borderWidth: borderWidth,
            glowRadius: glowRadius, sensitivityHalo: sensitivityHalo, haloWidth: haloWidth, progress: progress, stateFlags: flags, shadowOffset: shadowOffset)
    }
}

struct ZonePassInput {
    var glowColor: SIMD4<Float>
    var shadowColor: SIMD4<Float>
    var instances: [ZoneInstance]
    var configuration = ZonePreviewConfiguration()
    var zoneOffset: UInt32 = 0
    var zoneCount: UInt32 = .max
    var flags = ZoneFlags.continuousCorners

    var indices: Range<Int> { instances.indices.dropFirst(Int(zoneOffset)).prefix(Int(zoneCount)) }

    func abi(in viewport: HUDOverlayViewport) -> ZonePassUniforms {
        ZonePassUniforms(
            viewport: viewport.abi, glowColor: glowColor, shadowColor: shadowColor, morphK: configuration.morphK, shadowFeather: configuration.shadowFeather, hdrBoost: configuration.hdrBoost,
            glassRimIntensity: configuration.glassRimIntensity, zoneOffset: UInt32(indices.lowerBound), zoneCount: UInt32(indices.count), appearance: configuration.appearance.shaderValue,
            flags: flags, lighting: (configuration.lighting ?? .init()).abi(ambient: 0.35))
    }
}

struct FocusBorderPassInput {
    var instances: [FocusBorderInstance]
    var time: Float = 0
    var configuration = FocusBorderConfiguration()
    var flags: BorderFlags = []
    var ramp: [SIMD4<Float>] = []

    func abi(in viewport: HUDOverlayViewport) -> FocusBorderUniforms {
        let phase = configuration.phaseInTurns ?? 0
        return FocusBorderUniforms(
            viewport: viewport.abi, time: time * configuration.cycleRate, hdrBoost: configuration.hdrBoost, railWidth: configuration.railWidth, sheenWidth: configuration.sheenWidth,
            style: configuration.style.shaderValue, flags: flags, phase: phase.isFinite ? phase.truncatingRemainder(dividingBy: 1) : 0, rampCount: UInt32(ramp.count),
            dash: (configuration.dashPattern ?? .init()).resolved)
    }

    fileprivate func bindings(in viewport: HUDOverlayViewport, scratch: inout ScratchArena) throws(RenderingError) -> [BufferBinding] {
        let buffers = try scratch.bind(abi(in: viewport), instances)
        let colors = ramp.isEmpty ? [SIMD4<Float>.zero] : ramp
        let samples = try scratch.allocate(colors.span)
        return buffers + [samples.binding]
    }
}

struct WindowProxyInstanceInput: Equatable {
    var bounds: CGRect
    var targetBounds: CGRect
    var progress: Float
    var uvBounds = CGRect(x: 0, y: 0, width: 1, height: 1)
    var cornerRadii = BezelRadii.uniform(BezelRadii.standardWindowCorner)
    var opacity: Float = 1
    var pixelBlockSize = WindowProxyStyle.standard.pixelBlockSize
    var edgePeekExtent = WindowProxyStyle.standard.edgePeekExtent
    var feather = WindowProxyStyle.standard.feather
    var shadowPad = WindowProxyStyle.standard.shadowPad
    var edge = EdgeDirection.bottom
    var flags = WindowProxyFlags.continuousCorners

    var abi: WindowProxyInstance {
        WindowProxyInstance(
            bounds: bounds.overlayBounds, targetBounds: targetBounds.overlayBounds, uvBounds: uvBounds.overlayBounds, cornerRadii: cornerRadii.overlayRadii, progress: progress, opacity: opacity,
            pixelBlockSize: pixelBlockSize, edgePeekExtent: edgePeekExtent, feather: feather, shadowPad: shadowPad, edge: edge, flags: flags)
    }
}

struct WindowProxyPassInput: Equatable {
    var style = WindowProxyStyle.standard
    var mode = WindowProxyMode.card
    var instances: [WindowProxyInstanceInput] = []
    var flags = WindowProxyFlags.continuousCorners

    func abi(in viewport: HUDOverlayViewport) -> WindowProxyUniforms {
        let timing = style.genieTiming ?? .init()
        let pattern = style.revealPattern ?? .init()
        func limits(_ interval: ClosedRange<Float>) -> SIMD2<Float> { SIMD2(unit(interval.lowerBound), unit(interval.upperBound)) }
        func unit(_ value: Float) -> Float { min(1, clampedHUDMetric(value)) }
        return WindowProxyUniforms(
            viewport: viewport.abi, rimColor: style.rimColor, shadowColor: style.shadowColor, burnColor: style.burnColor, shadowFeather: style.shadowFeather, rimWidth: style.rimWidth,
            hdrBoost: style.hdrBoost, burnEmberWidth: style.burnEmberWidth, shadowOffset: style.shadowOffset, mode: mode.shaderValue, flags: flags, genieNear: limits(timing.near),
            genieFar: limits(timing.far), genieFadeStart: unit(timing.fadeStart), grainSize: clampedHUDMetric(pattern.grainSize), burnDirectionalShare: unit(pattern.burnDirectionalShare),
            pixelBlockGrowth: clampedHUDMetric(style.pixelBlockGrowth ?? 8))
    }
}

enum HUDPass {
    case radialMenu(RadialMenuUniforms)
    case zoneQuads(ZonePassInput)
    case zoneField(ZonePassInput)
    case tilingGuides([TilingGuideInstance])
    case focusBorders(FocusBorderPassInput)
    case windowProxies(WindowProxyPassInput, texture: (any MTLTexture)? = nil)

    var shader: HUDShaderPass {
        switch self {
        case .radialMenu: .radialMenu
        case .zoneQuads(let input): .zoneQuad(appearance: input.configuration.appearance)
        case .zoneField(let input): .zoneField(appearance: input.configuration.appearance)
        case .tilingGuides(let guides): .tilingGuide(kind: guides.uniformValue(of: \.kind))
        case .focusBorders(let input): .focusBorder(style: input.configuration.style, glowEnabled: input.instances.uniformValue { $0.glowRadius > 0 })
        case .windowProxies(let input, let texture): .windowProxy(mode: input.mode == .edgePeek && texture != nil ? nil : input.mode)
        }
    }

    fileprivate func encoding(
        in viewport: HUDOverlayViewport, device: any MTLDevice, scratch: inout ScratchArena
    ) throws(RenderingError) -> (shader: HUDShaderPass, buffers: [BufferBinding], texture: (any MTLTexture)?, vertices: Int, instances: Int)? {
        switch self {
        case .radialMenu(let uniforms): (shader, try scratch.bind(uniforms, [] as [UInt32]), nil, (Int(max(uniforms.segmentCount, RadialMenuConfiguration.minimumSegments)) + 1) * 2, 1)
        case .zoneQuads(let input) where input.indices.isEmpty, .zoneField(let input) where input.indices.isEmpty: nil
        case .zoneQuads(let input): (shader, try scratch.bind(input.abi(in: viewport), input.instances), nil, 4, input.indices.count)
        case .zoneField(let input): (shader, try scratch.bind(input.abi(in: viewport), input.instances), nil, 4, 1)
        case .tilingGuides(let guides) where guides.isEmpty: nil
        case .tilingGuides(let guides): (shader, try scratch.bind(ZonePassInput(glowColor: .zero, shadowColor: .zero, instances: []).abi(in: viewport), guides), nil, 4, guides.count)
        case .focusBorders(let input): (shader, try input.bindings(in: viewport, scratch: &scratch), nil, 10, input.instances.count)
        case .windowProxies(let input, nil) where input.mode == .edgePeek: (shader, try scratch.bind(input.abi(in: viewport), input.instances.map(\.abi)), nil, 4, input.instances.count)
        case .windowProxies(let input, let texture?)
        where texture.device === device && texture.textureType == .type2D && !texture.isFramebufferOnly && (texture.usage.isEmpty || texture.usage.contains(.shaderRead)):
            (shader, try scratch.bind(input.abi(in: viewport), input.instances.map(\.abi)), texture, 4, input.instances.count)
        case .windowProxies(_, nil): nil
        case .windowProxies(_, let texture?) where texture.device !== device: throw .init(.unmet(.sameDevice))
        case .windowProxies(_, let texture?) where texture.textureType != .type2D: throw .init(.unmet(.textureType(.type2D)))
        case .windowProxies(_, .some): throw .init(.unmet(.textureUsage(.shaderRead)))
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable final class HUDPipelineRegistry {
    struct RetryPolicy: Sendable {
        static let standard = Self()

        var maxAttempts = 6
        var baseDelayMilliseconds = 125
    }

    enum Entry {
        case compiling(Task<Result<any MTLRenderPipelineState, RenderingError>, Never>)
        case ready(any MTLRenderPipelineState)
        case rejected(RenderingError)
        case coolingDown(RenderingError, attempts: Int, until: ContinuousClock.Instant)

        var pipeline: (any MTLRenderPipelineState)? {
            get throws(RenderingError) {
                switch self {
                case .compiling, .coolingDown: nil
                case .ready(let pipeline): pipeline
                case .rejected(let error): throw error
                }
            }
        }
    }

    private struct Key: Hashable {
        let device: ObjectIdentifier
        let shader: HUDShaderPass
        let pixelFormat: MTLPixelFormat
        let reflection: UInt
    }

    static let shared = HUDPipelineRegistry()

    @ObservationIgnored var retryPolicy = RetryPolicy.standard
    @ObservationIgnored private var libraries: [ObjectIdentifier: PipelineLibrary] = [:]
    @ObservationIgnored private var entries: [Key: Entry] = [:]
    private(set) var revision = 0

    func entry(for shader: HUDShaderPass, pixelFormat: MTLPixelFormat, device: any MTLDevice, reflection: MTL4ShaderReflection = []) -> Entry {
        let key = Key(device: ObjectIdentifier(device), shader: shader, pixelFormat: pixelFormat, reflection: reflection.rawValue)
        return switch entries[key] {
        case .coolingDown(_, let failures, let deadline) where ContinuousClock.now >= deadline: compile(key, device: device, failedAttempts: failures)
        case let entry?: entry
        case nil: compile(key, device: device, failedAttempts: 0)
        }
    }

    private func compile(_ key: Key, device: any MTLDevice, failedAttempts: Int) -> Entry {
        let policy = retryPolicy
        let entry = Entry.compiling(
            Task {
                let result = await Result { () async throws(RenderingError) -> any MTLRenderPipelineState in
                    let library =
                        switch libraries[key.device] {
                        case let cached?: cached
                        case nil: try PipelineLibrary(device: device, library: try PipelineLibrary.loadEffectsLibrary(device: device, bundle: .module))
                        }
                    libraries[key.device] = library
                    return try await library.renderPipeline(
                        vertexFunction: key.shader.entryPoints.vertex, fragmentFunction: key.shader.entryPoints.fragment, colorPixelFormats: [key.pixelFormat], blendModes: [.premultipliedAlpha],
                        functionConstants: key.shader.functionConstants, reflection: MTL4ShaderReflection(rawValue: key.reflection))
                }
                switch result {
                case .success(let pipeline): entries[key] = .ready(pipeline)
                case .failure(let error) where error.reason.isRetryableHUDCompilationFailure:
                    let failures = min(failedAttempts + 1, policy.maxAttempts)
                    let deadline = ContinuousClock.now.advanced(by: .milliseconds(policy.baseDelayMilliseconds << failures))
                    entries[key] = .coolingDown(error, attempts: failures, until: deadline)
                    retainRetry(at: deadline)
                case .failure(let error): entries[key] = .rejected(error)
                }
                revision &+= 1
                return result
            })
        entries[key] = entry
        return entry
    }

    private func retainRetry(at deadline: ContinuousClock.Instant) {
        Task { [weak self] in
            do {
                try await ContinuousClock().sleep(until: deadline)
                self?.revision &+= 1
            } catch {}
        }
    }
}

extension RenderingError.Reason {
    fileprivate var isRetryableHUDCompilationFailure: Bool {
        switch self {
        case .unavailable, .creationFailed, .libraryNotFound, .cancelled: true
        case .pipelineCompilationFailed(_, let error) where error.domain == MTLLibraryErrorDomain:
            switch MTLLibraryError.Code(rawValue: UInt(clamping: error.code)) {
            case .unsupported, .compileFailure, .compileWarning, .functionNotFound: false
            default: true
            }
        case .pipelineCompilationFailed: true
        default: false
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func clampedHUDMetric<Metric: FloatingPoint>(_ value: Metric, minimum: Metric = 0) -> Metric { value.isFinite ? max(minimum, value) : minimum }

func clampedHUDMetrics<each Metric: FloatingPoint>(_ values: repeat each Metric) -> (repeat each Metric) { (repeat clampedHUDMetric(each values)) }

extension PassGraph {
    @MainActor mutating func hudPass(_ passes: [HUDPass], viewport: HUDOverlayViewport, target: any MTLTexture, loadAction: MTLLoadAction = .clear, onEncoded: () -> Void = {}) throws(RenderingError) {
        let encodings = try passes.map { pass throws(RenderingError) in try pass.encoding(in: viewport, device: target.device, scratch: &scratch) }.compactMap(\.self).filter { encoding in
            encoding.instances > 0
        }
        let draws = try encodings.map { encoding throws(RenderingError) in
            try HUDPipelineRegistry.shared.entry(for: encoding.shader, pixelFormat: target.pixelFormat, device: target.device).pipeline.map { pipeline throws(RenderingError) in
                (pipeline: pipeline, table: try argumentTable(buffers: encoding.buffers, textures: [encoding.texture]), encoding: encoding)
            }
        }.compactMap(\.self)
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.colorAttachments[0].texture = target
        descriptor.colorAttachments[0].loadAction = loadAction
        descriptor.colorAttachments[0].clearColor = MTLClearColor()
        descriptor.colorAttachments[0].storeAction = .store
        let usages =
            draws.flatMap(\.encoding.buffers).compactMap(\.allocation).map { PassResourceUsage(resource: $0, access: .read(stages: [.vertex, .fragment])) }
            + draws.compactMap(\.encoding.texture).map { PassResourceUsage(resource: $0, access: .read(stages: .fragment)) }
        try renderPass(descriptor: descriptor, label: "WindowHUD", usages: usages) { scope in
            scope.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(target.width), height: Double(target.height), znear: 0, zfar: 1))
            scope.setScissorRect(MTLScissorRect(x: 0, y: 0, width: target.width, height: target.height))
            draws.forEach { draw in
                scope.setRenderPipelineState(draw.pipeline)
                scope.setArgumentTable(draw.table, atStages: [.vertex, .fragment])
                scope.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: draw.encoding.vertices, instanceCount: draw.encoding.instances)
            }
        }
        switch draws.count {
        case encodings.count where !draws.isEmpty: onEncoded()
        default: ()
        }
    }
}

extension ScratchArena {
    fileprivate mutating func bind<Uniforms: BitwiseCopyable, Instance: BitwiseCopyable>(_ uniforms: Uniforms, _ instances: [Instance]) throws(RenderingError) -> [BufferBinding] {
        let header = try allocate(uniforms)
        let payload = try allocate(instances.span)
        return [header.binding, payload.binding]
    }
}

extension Collection {
    fileprivate func uniformValue<Value: Equatable>(of value: (Element) -> Value) -> Value? { first.map(value).flatMap { shared in allSatisfy { element in value(element) == shared } ? shared : nil } }
}

extension CGRect { var overlayBounds: SIMD4<Float> { SIMD4(Float(minX), Float(minY), Float(width), Float(height)) } }

extension BezelRadii { var overlayRadii: SIMD4<Float> { SIMD4(Float(topLeading), Float(topTrailing), Float(bottomLeading), Float(bottomTrailing)) } }

// --- [COMPOSITION] ---------------------------------------------------------------------

struct HUDMetalCanvas: View {
    var configuration = MetalSurfaceConfiguration(drawableAccess: .renderAttachment)
    var cadence = EffectPass.Cadence.demand
    var accent: AdaptiveColor?
    var onPresentation: (@MainActor @Sendable () -> Void)?
    let passes: @MainActor @Sendable (HUDOverlayViewport, EffectContext, EffectBudget) -> [HUDPass]

    var body: some View {
        _ = HUDPipelineRegistry.shared.revision
        return MetalSurface(configuration: configuration, cadence: cadence) { graph, drawable, drawableSize, _, context, budget throws(RenderingError) in
            let viewport = HUDOverlayViewport(size: drawableSize.applying(CGAffineTransform(scaleX: context.pixelLength, y: context.pixelLength)), pixelScale: Float(1 / context.pixelLength))
            try graph.hudPass(passes(viewport, context, budget), viewport: viewport, target: drawable.texture) {
                switch onPresentation {
                case let notify?:
                    drawable.addPresentedHandler { presented in
                        switch presented.presentedTime {
                        case let time where time.isFinite && time > 0: Task { @MainActor in notify() }
                        default: ()
                        }
                    }
                case nil: ()
                }
            }
        }.environment(\.themeAccent, accent ?? inheritedAccent)
    }

    @Environment(\.themeAccent) private var inheritedAccent
}
