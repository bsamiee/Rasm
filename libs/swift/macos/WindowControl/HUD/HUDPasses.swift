internal import AppKit
internal import CoreGraphics
internal import Desktop
internal import Effects
internal import Encoding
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

enum TilingGuideKind: String, CaseIterable, Codable, Sendable {
    case dropZone
    case dwindleSplit
    case snapStrip
    case resizeSeam
    case zoneDivider

    var shaderValue: GuideKind {
        switch self {
        case .dropZone: .dropZone
        case .dwindleSplit: .dwindleSplit
        case .snapStrip: .snapStrip
        case .resizeSeam: .resizeSeam
        case .zoneDivider: .zoneDivider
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

    var cadence: EffectPass.Cadence {
        switch self {
        case .rotatingGradient, .aurora, .sheen, .breathingGlow, .neonPulse, .liquidShimmer, .magneticSnap: .display
        case .solid, .ring, .glow, .dashed, .cornerBrackets, .chromaticRim: .demand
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
    case tilingGuide(kind: TilingGuideKind?)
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
            case .tilingGuide(let kind): [1: kind.map { value in .uint32(value.shaderValue.rawValue) }]
            case .focusBorder(let style, let glowEnabled): [0: style.map { value in .uint32(value.shaderValue.rawValue) }, 1: glowEnabled.map(FunctionConstantValue.bool)]
            case .windowProxy(let mode): [0: mode.map { value in .uint32(value.shaderValue.rawValue) }]
            }
        return FunctionConstants(values.compactMapValues(\.self))
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct WindowProxyStyle: Codable, Equatable, Sendable {
    public struct Defaults: Sendable {
        public static let standard = Self()

        public let rimColor = SIMD4<Float>(1, 1, 1, 0.35)
        public let shadowColor = SIMD4<Float>(0, 0, 0, 0.28)
        public let burnColor = SIMD4<Float>(1, 0.48, 0.14, 0.92)
        public let shadowFeather: Float = 8
        public let rimWidth: Float = 1.5
        public let hdrBoost: Float = 0.15
        public let burnEmberWidth: Float = 1.5
        public let shadowOffset = SIMD2<Float>(0, 2)
        public let pixelBlockSize: Float = 6
        public let edgePeekExtent: Float = 12
        public let feather: Float = 0.18
        public let shadowPad: Float = 12

        public init() {}
    }

    public var rimColor: SIMD4<Float>
    public var shadowColor: SIMD4<Float>
    public var burnColor: SIMD4<Float>
    public var shadowFeather: Float
    public var rimWidth: Float
    public var hdrBoost: Float
    public var burnEmberWidth: Float
    public var shadowOffset: SIMD2<Float>
    public var pixelBlockSize: Float
    public var edgePeekExtent: Float
    public var feather: Float
    public var shadowPad: Float

    public init(defaults: Defaults = .standard) {
        (rimColor, shadowColor, burnColor) = (defaults.rimColor, defaults.shadowColor, defaults.burnColor)
        (shadowFeather, rimWidth, hdrBoost, burnEmberWidth, shadowOffset) = (defaults.shadowFeather, defaults.rimWidth, defaults.hdrBoost, defaults.burnEmberWidth, defaults.shadowOffset)
        (pixelBlockSize, edgePeekExtent, feather, shadowPad) = (defaults.pixelBlockSize, defaults.edgePeekExtent, defaults.feather, defaults.shadowPad)
    }

    mutating func clamp() {
        (shadowFeather, rimWidth, hdrBoost, burnEmberWidth, edgePeekExtent, feather, shadowPad) = clampedHUDMetrics(
            shadowFeather, rimWidth, hdrBoost, burnEmberWidth, edgePeekExtent, feather, shadowPad)
        pixelBlockSize = clampedHUDMetrics(pixelBlockSize, minimum: 1)
    }
}

struct HUDOverlayViewport {
    let size: CGSize
    let pixelScale: Float

    var abi: OverlayViewport { OverlayViewport(invSize: SIMD2(1 / Float(max(size.width, 1)), 1 / Float(max(size.height, 1))), pixelScale: pixelScale, invPixelScale: 1 / pixelScale) }
}

struct ZoneInstanceInput: Equatable {
    enum Defaults {
        static let cornerRadius = BezelRadii.standardWindowCorner
        static let borderWidth: Float = 1
        static let glowRadius: Float = 8
        static let haloWidth: Float = 1
    }

    var bounds: CGRect
    var fillColor: SIMD4<Float>
    var accentColor: SIMD4<Float>
    var borderColor: SIMD4<Float>
    var cornerRadii = BezelRadii.uniform(Defaults.cornerRadius)
    var borderWidth = Defaults.borderWidth
    var glowRadius = Defaults.glowRadius
    var sensitivityHalo: Float = 0
    var haloWidth = Defaults.haloWidth
    var progress: Float = 1
    var flags = ZoneFlags.continuousCorners
    var shadowOffset: SIMD2<Float> = .zero

    var abi: ZoneInstance {
        ZoneInstance(
            bounds: bounds.overlayBounds, cornerRadii: cornerRadii.overlayRadii, fillColor: fillColor, accentColor: accentColor, borderColor: borderColor, borderWidth: borderWidth,
            glowRadius: glowRadius, sensitivityHalo: sensitivityHalo, haloWidth: haloWidth, progress: progress, stateFlags: flags, shadowOffset: shadowOffset)
    }
}

struct ZonePassInput: Equatable {
    enum Defaults {
        static let morphK: Float = 24
        static let shadowFeather: Float = 10
        static let hdrBoost: Float = 0.15
        static let glassRimIntensity: Float = 0.25
    }

    var glowColor: SIMD4<Float>
    var shadowColor: SIMD4<Float>
    var instances: [ZoneInstanceInput]
    var morphK = Defaults.morphK
    var shadowFeather = Defaults.shadowFeather
    var hdrBoost = Defaults.hdrBoost
    var glassRimIntensity = Defaults.glassRimIntensity
    var zoneOffset: UInt32 = 0
    var appearance = ZoneAppearance.glass
    var flags = ZoneFlags.continuousCorners

    func abi(in viewport: HUDOverlayViewport) -> ZonePassUniforms {
        let offset = min(zoneOffset, UInt32(instances.count))
        return ZonePassUniforms(
            viewport: viewport.abi, glowColor: glowColor, shadowColor: shadowColor, morphK: morphK, shadowFeather: shadowFeather, hdrBoost: hdrBoost, glassRimIntensity: glassRimIntensity,
            zoneOffset: offset, zoneCount: UInt32(instances.count) - offset, appearance: appearance.shaderValue, flags: flags)
    }
}

struct TilingGuideInstanceInput: Equatable {
    enum Defaults {
        static let lineWidth: Float = 1.5
        static let centerRatio = Float(DropZone.centerHalfFraction)
        static let cornerRadius = Float(BezelRadii.standardWindowCorner)
    }

    var bounds: CGRect
    var primaryColor: SIMD4<Float>
    var secondaryColor: SIMD4<Float>
    var pointer: SIMD2<Float>
    var kind: TilingGuideKind
    var lineWidth = Defaults.lineWidth
    var centerRatio = Defaults.centerRatio
    var cornerRadius = Defaults.cornerRadius
    var progress: Float = 1
    var activeSector: UInt32 = 0

    var abi: TilingGuideInstance {
        TilingGuideInstance(
            bounds: bounds.overlayBounds, primaryColor: primaryColor, secondaryColor: secondaryColor, pointer: pointer, lineWidth: lineWidth, centerRatio: centerRatio, cornerRadius: cornerRadius,
            progress: progress, kind: kind.shaderValue, activeSector: activeSector)
    }
}

struct FocusBorderPassInput {
    var instances: [FocusBorderInstance]
    var time: Float = 0
    var hdrBoost = FocusBorderConfiguration.Defaults.standard.hdrBoost
    var railWidth = FocusBorderConfiguration.Defaults.standard.railWidth
    var sheenWidth = FocusBorderConfiguration.Defaults.standard.sheenWidth
    var style = FocusBorderStyle.solid
    var flags: BorderFlags = []

    func abi(in viewport: HUDOverlayViewport) -> FocusBorderUniforms {
        FocusBorderUniforms(viewport: viewport.abi, time: time, hdrBoost: hdrBoost, railWidth: railWidth, sheenWidth: sheenWidth, style: style.shaderValue, flags: flags)
    }
}

struct WindowProxyInstanceInput: Equatable {
    var bounds: CGRect
    var targetBounds: CGRect
    var progress: Float
    var uvBounds = CGRect(x: 0, y: 0, width: 1, height: 1)
    var cornerRadii = BezelRadii.uniform(BezelRadii.standardWindowCorner)
    var opacity: Float = 1
    var pixelBlockSize = WindowProxyStyle.Defaults.standard.pixelBlockSize
    var edgePeekExtent = WindowProxyStyle.Defaults.standard.edgePeekExtent
    var feather = WindowProxyStyle.Defaults.standard.feather
    var shadowPad = WindowProxyStyle.Defaults.standard.shadowPad
    var edge = EdgeDirection.bottom
    var flags = WindowProxyFlags.continuousCorners

    var abi: WindowProxyInstance {
        WindowProxyInstance(
            bounds: bounds.overlayBounds, targetBounds: targetBounds.overlayBounds, uvBounds: uvBounds.overlayBounds, cornerRadii: cornerRadii.overlayRadii, progress: progress, opacity: opacity,
            pixelBlockSize: pixelBlockSize, edgePeekExtent: edgePeekExtent, feather: feather, shadowPad: shadowPad, edge: edge, flags: flags)
    }
}

struct WindowProxyPassInput: Equatable {
    var rimColor: SIMD4<Float>
    var shadowColor: SIMD4<Float>
    var burnColor: SIMD4<Float>
    var mode = WindowProxyMode.card
    var instances: [WindowProxyInstanceInput] = []
    var shadowFeather: Float
    var rimWidth: Float
    var hdrBoost: Float
    var burnEmberWidth: Float
    var shadowOffset: SIMD2<Float>
    var flags = WindowProxyFlags.continuousCorners

    init(style: WindowProxyStyle = WindowProxyStyle(), mode: WindowProxyMode = .card, instances: [WindowProxyInstanceInput] = [], flags: WindowProxyFlags = .continuousCorners) {
        (rimColor, shadowColor, burnColor) = (style.rimColor, style.shadowColor, style.burnColor)
        (self.mode, self.instances, shadowFeather, rimWidth, hdrBoost, burnEmberWidth, shadowOffset, self.flags) = (
            mode, instances, style.shadowFeather, style.rimWidth, style.hdrBoost, style.burnEmberWidth, style.shadowOffset, flags
        )
    }

    init(
        rimColor: SIMD4<Float>, shadowColor: SIMD4<Float>, burnColor: SIMD4<Float>, mode: WindowProxyMode = .card, instances: [WindowProxyInstanceInput] = [],
        shadowFeather: Float = WindowProxyStyle.Defaults.standard.shadowFeather, rimWidth: Float = WindowProxyStyle.Defaults.standard.rimWidth,
        hdrBoost: Float = WindowProxyStyle.Defaults.standard.hdrBoost, burnEmberWidth: Float = WindowProxyStyle.Defaults.standard.burnEmberWidth,
        shadowOffset: SIMD2<Float> = WindowProxyStyle.Defaults.standard.shadowOffset, flags: WindowProxyFlags = .continuousCorners
    ) {
        (self.rimColor, self.shadowColor, self.burnColor, self.mode, self.instances) = (rimColor, shadowColor, burnColor, mode, instances)
        (self.shadowFeather, self.rimWidth, self.hdrBoost, self.burnEmberWidth, self.shadowOffset, self.flags) = (shadowFeather, rimWidth, hdrBoost, burnEmberWidth, shadowOffset, flags)
    }

    func abi(in viewport: HUDOverlayViewport) -> WindowProxyUniforms {
        WindowProxyUniforms(
            viewport: viewport.abi, rimColor: rimColor, shadowColor: shadowColor, burnColor: burnColor, shadowFeather: shadowFeather, rimWidth: rimWidth, hdrBoost: hdrBoost,
            burnEmberWidth: burnEmberWidth, shadowOffset: shadowOffset, mode: mode.shaderValue, flags: flags)
    }
}

enum HUDPass {
    case radialMenu(RadialMenuUniforms)
    case zoneQuads(ZonePassInput)
    case zoneField(ZonePassInput)
    case tilingGuides([TilingGuideInstanceInput])
    case focusBorders(FocusBorderPassInput)
    case windowProxies(WindowProxyPassInput, texture: (any MTLTexture)? = nil)

    fileprivate func encoding(
        in viewport: HUDOverlayViewport, device: any MTLDevice, scratch: inout ScratchArena
    ) throws(RenderingError) -> (shader: HUDShaderPass, buffers: [BufferBinding], texture: (any MTLTexture)?, vertices: Int, instances: Int)? {
        switch self {
        case .radialMenu(let uniforms): (.radialMenu, try scratch.bind(uniforms, [] as [UInt32]), nil, (Int(max(uniforms.segmentCount, 3)) + 1) * 2, 1)
        case .zoneQuads(let input): (.zoneQuad(appearance: input.appearance), try scratch.bind(input.abi(in: viewport), input.instances.map(\.abi)), nil, 4, input.instances.count)
        case .zoneField(let input): (.zoneField(appearance: input.appearance), try scratch.bind(input.abi(in: viewport), input.instances.map(\.abi)), nil, 4, min(input.instances.count, 1))
        case .tilingGuides(let guides):
            (
                .tilingGuide(kind: guides.uniformValue(of: \.kind)), try scratch.bind(ZonePassInput(glowColor: .zero, shadowColor: .zero, instances: []).abi(in: viewport), guides.map(\.abi)), nil, 4,
                guides.count
            )
        case .focusBorders(let input):
            (
                .focusBorder(style: input.style, glowEnabled: input.instances.uniformValue { instance in instance.glowRadius > 0 }), try scratch.bind(input.abi(in: viewport), input.instances), nil,
                10, input.instances.count
            )
        case .windowProxies(let input, nil) where input.mode == .edgePeek:
            (.windowProxy(mode: .edgePeek), try scratch.bind(input.abi(in: viewport), input.instances.map(\.abi)), nil, 4, input.instances.count)
        case .windowProxies(let input, let texture?)
        where texture.device === device && texture.textureType == .type2D && !texture.isFramebufferOnly && (texture.usage.isEmpty || texture.usage.contains(.shaderRead)):
            (.windowProxy(mode: input.mode == .edgePeek ? nil : input.mode), try scratch.bind(input.abi(in: viewport), input.instances.map(\.abi)), texture, 4, input.instances.count)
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

    private enum Entry {
        case compiling(Task<Result<any MTLRenderPipelineState, RenderingError>, Never>)
        case ready(any MTLRenderPipelineState)
        case rejected(RenderingError)
        case coolingDown(RenderingError, attempts: Int, until: ContinuousClock.Instant)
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

    func pipeline(for shader: HUDShaderPass, pixelFormat: MTLPixelFormat, device: any MTLDevice) throws(RenderingError) -> (any MTLRenderPipelineState)? {
        let key = Key(device: ObjectIdentifier(device), shader: shader, pixelFormat: pixelFormat, reflection: 0)
        return switch entry(for: key, device: device) {
        case .compiling, .coolingDown: nil
        case .ready(let pipeline): pipeline
        case .rejected(let error): throw error
        }
    }

    @discardableResult func prewarm(
        _ shader: HUDShaderPass, pixelFormat: MTLPixelFormat, device: any MTLDevice, reflection: MTL4ShaderReflection = []
    ) async -> Result<any MTLRenderPipelineState, RenderingError> {
        let key = Key(device: ObjectIdentifier(device), shader: shader, pixelFormat: pixelFormat, reflection: reflection.rawValue)
        return switch entry(for: key, device: device) {
        case .compiling(let task): await task.value
        case .ready(let pipeline): .success(pipeline)
        case .rejected(let error), .coolingDown(let error, _, _): .failure(error)
        }
    }

    private func entry(for key: Key, device: any MTLDevice) -> Entry {
        switch entries[key] {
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

func clampedHUDMetrics<each Metric: FloatingPoint>(_ values: repeat each Metric, minimum: Int = 0) -> (repeat each Metric) {
    (repeat max((each Metric)(minimum), (each values).isFinite ? each values : -.infinity))
}

extension PassGraph {
    @MainActor mutating func hudPass(_ passes: [HUDPass], viewport: HUDOverlayViewport, target: any MTLTexture, loadAction: MTLLoadAction = .clear, onEncoded: () -> Void = {}) throws(RenderingError) {
        let encodings = try passes.map { pass throws(RenderingError) in try pass.encoding(in: viewport, device: target.device, scratch: &scratch) }.compactMap(\.self).filter { encoding in
            encoding.instances > 0
        }
        let draws = try encodings.map { encoding throws(RenderingError) in
            try HUDPipelineRegistry.shared.pipeline(for: encoding.shader, pixelFormat: target.pixelFormat, device: target.device).map { pipeline throws(RenderingError) in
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
    static let defaultConfiguration = MetalSurfaceConfiguration(
        preferredMinimumFrameRate: 80, preferredMaximumFrameRate: 120, preferredFrameRate: 120, frameBudgetSeconds: 0.008, drawableAccess: .renderAttachment)

    var configuration = Self.defaultConfiguration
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
