public import Color
internal import CoreGraphics
internal import Desktop
internal import Effects
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import OverlayLayout
internal import QuartzCore
internal import Rendering
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

// --- [STYLES]

public enum ZoneAppearance: String, CaseIterable, Codable, Sendable {
    case system
    case glass
    case custom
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

    var look: BorderLook {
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
        case .card, .dissolve, .burn, .wipe, .circle: .order
        case .pixelate: .camera
        case .genie: .genie
        case .edgePeek: .edgePeek
        }
    }
}

@MemberwiseInit(.public) public struct OverlayLighting: Codable, Equatable, Sendable {
    public var angleDegrees: Float = 45
    public var ambient: Float? = nil

    func abi(ambient defaultAmbient: Float, reflectance: Float) -> (room: IlluminationRecord, key: FinishLightRecord) {
        let angle = (angleDegrees.isFinite ? angleDegrees : Self().angleDegrees).truncatingRemainder(dividingBy: 360) * (.pi / 180)
        let level = ambient.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil } ?? defaultAmbient
        let (bearing, rise) = (SIMD2<Float>(cos(angle), sin(angle)), Float(0.8))
        let across = bearing * (1 - rise * rise).squareRoot()
        let studio = StudioLight(
            sky: PackedFloat3(x: 0.14, y: 0.17, z: 0.21), ground: 0.25, horizon: PackedFloat3(x: 0.2, y: 0.15, z: 0.11), horizonHeight: -0.18, softbox: PackedFloat3(x: 0.31, y: 0.31, z: 0.31),
            softboxSide: -0.37, horizonWidth: 0.12, softboxWidth: 0.11)
        return (
            IlluminationRecord(studio: studio, roughness: 0.24, lamps: 1, reflectance: SIMD2(0, reflectance), bearing: bearing, shade: level),
            FinishLightRecord(direction: SIMD4(across.x, across.y, rise, 0.28), color: SIMD4(2.4, 2.4, 2.4, 0))
        )
    }
}

public struct WindowProxyStyle: Codable, Equatable, Sendable {
    @MemberwiseInit(.public) public struct GenieTiming: Codable, Equatable, Sendable {
        public var near: ClosedRange<Float> = 0...0.55
        public var far: ClosedRange<Float> = 0.35...1
        public var fadeStart: Float = 0.85
    }

    @MemberwiseInit(.public) public struct RevealPattern: Codable, Equatable, Sendable {
        public var grainSize: Float = 0
        public var burnDirectionalShare: Float = 0.35
    }

    public static let standard = Self()

    public var rimColor = PerceptualColor(gamut: .displayP3, linear: SIMD3(1, 1, 1), alpha: 0.35)
    public var shadowColor = PerceptualColor(gamut: .displayP3, linear: .zero, alpha: 0.28)
    public var burnColor = PerceptualColor(gamut: .displayP3, linear: SIMD3(1, 0.48, 0.14), alpha: 0.92)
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

// --- [PASSES]

enum HUDShaderPass: Hashable, Sendable {
    case radialMenu
    case zoneQuad
    case zoneField
    case tilingGuide
    case focusBorder
    case windowProxy(mode: ShaderWindowProxyMode, textured: Bool = true)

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
        switch self {
        case .radialMenu, .zoneQuad, .zoneField, .tilingGuide, .focusBorder: FunctionConstants()
        case .windowProxy(let mode, let textured): FunctionConstants([0: .uint32(mode.rawValue), 1: .bool(textured)])
        }
    }
}

struct HUDOverlayViewport {
    let size: CGSize
    let pixelScale: Float

    func frame(
        flags: OverlayFlags = [], headroom: Float = 0, shadowColor: SIMD4<Float> = .zero, shadowFeather: Float = 0, glowExtent: Float = Float(standardFalloffExtent), lighting: OverlayLighting? = nil,
        ambient: Float = 0.35, reflectance: Float = 1, thickness: Float = 0
    ) -> OverlayFrame {
        let light = (lighting ?? .init()).abi(ambient: ambient, reflectance: reflectance)
        return OverlayFrame(
            shadowColor: shadowColor, key: light.key, invSize: SIMD2(1 / Float(max(size.width, 1)), 1 / Float(max(size.height, 1))), pixel: 1 / pixelScale, headroom: headroom,
            shadowFeather: shadowFeather, glowExtent: glowExtent, thickness: thickness, bezel: 0, index: 1.5, flags: flags, room: light.room)
    }
}

struct ZonePassInput {
    var glowColor: SIMD4<Float>
    var shadowColor: SIMD4<Float>
    var instances: [ZoneInstance]
    var configuration = ZonePreviewConfiguration()
    var zoneOffset: UInt32 = 0
    var zoneCount: UInt32 = .max
    var flags = OverlayFlags.continuousCorners

    var merged: Self {
        var field = self
        field.zoneCount = min(zoneCount, UInt32(mostMergedZones))
        return field
    }

    var indices: Range<Int> { instances.indices.dropFirst(Int(zoneOffset)).prefix(Int(zoneCount)) }

    func abi(in viewport: HUDOverlayViewport) -> ZonePassUniforms {
        ZonePassUniforms(
<<<<<<< rebuild
            viewport: viewport.abi, glowColor: glowColor, shadowColor: shadowColor, morphK: configuration.mergeDistance, shadowFeather: configuration.shadowFeather, hdrBoost: configuration.hdrBoost,
            glassRimIntensity: configuration.glassRimIntensity, zoneOffset: UInt32(indices.lowerBound), zoneCount: UInt32(indices.count), appearance: configuration.appearance.shaderValue,
            flags: flags, lighting: (configuration.lighting ?? .init()).abi(ambient: 0.35))
||||||| base
            viewport: viewport.abi, glowColor: glowColor, shadowColor: shadowColor, morphK: configuration.morphK, shadowFeather: configuration.shadowFeather, hdrBoost: configuration.hdrBoost,
            glassRimIntensity: configuration.glassRimIntensity, zoneOffset: UInt32(indices.lowerBound), zoneCount: UInt32(indices.count), appearance: configuration.appearance.shaderValue,
            flags: flags, lighting: (configuration.lighting ?? .init()).abi(ambient: 0.35))
=======
            frame: viewport.frame(
                flags: flags, headroom: configuration.hdrBoost, shadowColor: shadowColor, shadowFeather: configuration.shadowFeather, lighting: configuration.lighting,
                reflectance: configuration.glassRimIntensity, thickness: configuration.appearance == .glass ? clampedHUDMetric(configuration.glassThickness ?? 6) : 0), glowColor: glowColor,
            morphK: configuration.morphK, accent: configuration.appearance == .custom ? 1 : 0, haloStrength: 0.5, zoneOffset: UInt32(indices.lowerBound), zoneCount: UInt32(indices.count))
>>>>>>> shaders
    }
}

struct FocusBorderPassInput {
    var instances: [FocusBorderInstance]
    var time: Float = 0
    var configuration = FocusBorderConfiguration()
    var flags: OverlayFlags = []
    var ramp: [SIMD4<Float>] = []

    func abi(in viewport: HUDOverlayViewport) -> FocusBorderUniforms {
        let phase = configuration.phaseInTurns ?? 0
        return FocusBorderUniforms(
            frame: viewport.frame(flags: flags, headroom: configuration.hdrBoost, glowExtent: Float(configuration.haloExtentMultiplier)), look: configuration.look,
            time: time * configuration.cycleRate, phase: phase.isFinite ? phase.truncatingRemainder(dividingBy: 1) : 0, rampCount: UInt32(ramp.count), railWidth: configuration.railWidth)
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
    var cornerRadii: BezelRadii
    var opacity: Float = 1
    var pixelBlockSize = WindowProxyStyle.standard.pixelBlockSize
    var edgePeekExtent = WindowProxyStyle.standard.edgePeekExtent
    var feather = WindowProxyStyle.standard.feather
    var shadowPad = WindowProxyStyle.standard.shadowPad
    var edge = EdgeDirection.bottom
    var flags = OverlayFlags.continuousCorners

    func abi(mode: WindowProxyMode, style: WindowProxyStyle) -> WindowProxyInstance {
        var camera = shader_camera_transition_pixelate
        (camera.mosaic, camera.dissolve) = (max(0, pixelBlockSize) * (1 + clampedHUDMetric(style.pixelBlockGrowth ?? 8)), 0)
        return WindowProxyInstance(
            bounds: bounds.overlayBounds.covering(SIMD2(1, 1)), targetBounds: targetBounds.overlayBounds.covering(SIMD2(1, 1)), uvBounds: uvBounds.overlayBounds, cornerRadii: cornerRadii.overlayRadii,
            progress: progress, opacity: opacity, edgePeekExtent: edgePeekExtent, shadowPad: shadowPad, edge: edge, flags: flags, order: order(leaving: mode, style: style), camera: camera)
    }

    private func order(leaving mode: WindowProxyMode, style: WindowProxyStyle) -> OrderTransition {
        let pattern = style.revealPattern ?? .init()
        let feather = clampedHUDMetric(self.feather)
        let softened = 2 * feather / (1 + 2 * feather)
        let grain = pattern.grainSize > 0 ? Float(max(1, min(bounds.width, bounds.height))) / pattern.grainSize : nil
        let heading: Float =
            switch edge {
            case .bottom: .pi / 2
            case .top: -.pi / 2
            case .left: .pi
            case .right: 0
            }
        switch mode {
        case .card, .genie, .pixelate, .edgePeek: return shader_order_transition_crossfade
        case .dissolve:
            var record = shader_order_transition_crossfade
            (record.order.roughness, record.order.grain, record.trailing.duration) = (1, grain ?? 24, softened)
            return record
        case .wipe:
            var record = shader_order_transition_wipe
            (record.order.angle, record.trailing.duration) = (heading, softened)
            return record
        case .circle:
            var record = shader_order_transition_iris
            (record.order.inverted, record.trailing.duration) = (1, softened)
            return record
        case .burn:
            var record = shader_order_transition_burn
            let (width, ember) = (clampedHUDMetric(style.burnEmberWidth), record.trailing.emission)
            let light = style.burnColor * (style.burnColor.w * (1 + style.hdrBoost) * ember.max())
            (record.order.angle, record.order.roughness, record.order.grain) = (heading + .pi, 1 - min(1, clampedHUDMetric(pattern.burnDirectionalShare)), grain ?? record.order.grain)
            record.leading.ahead = feather
            record.trailing.emission = width > 0 ? SIMD4(light.x, light.y, light.z, ember.w) : .zero
            (record.trailing.ahead, record.trailing.behind, record.trailing.relief) = (record.trailing.ahead * width, record.trailing.behind * width, width > 0 ? record.trailing.relief : 0)
            return record
        }
    }
}

struct WindowProxyPassInput: Equatable {
    var style = WindowProxyStyle.standard
    var mode = WindowProxyMode.card
    var instances: [WindowProxyInstanceInput] = []
    var flags = OverlayFlags.continuousCorners

    var presented: WindowProxyMode { mode != .edgePeek && instances.contains { flags.union($0.flags).contains(.reduceMotion) } ? .card : mode }

    func abi(in viewport: HUDOverlayViewport) -> WindowProxyUniforms {
        let timing = style.genieTiming ?? .init()
        func limits(_ interval: ClosedRange<Float>) -> SIMD2<Float> { SIMD2(unit(interval.lowerBound), unit(interval.upperBound)) }
        func unit(_ value: Float) -> Float { min(1, clampedHUDMetric(value)) }
        return WindowProxyUniforms(
<<<<<<< rebuild
            viewport: viewport.abi, rimColor: style.rimColor.linearRGBA(.displayP3), shadowColor: style.shadowColor.linearRGBA(.displayP3), burnColor: style.burnColor.linearRGBA(.displayP3),
            shadowFeather: style.shadowFeather, rimWidth: style.rimWidth, hdrBoost: style.hdrBoost, burnEmberWidth: style.burnEmberWidth, shadowOffset: style.shadowOffset, mode: mode.shaderValue,
            flags: flags, genieNear: limits(timing.near), genieFar: limits(timing.far), genieFadeStart: unit(timing.fadeStart), grainSize: clampedHUDMetric(pattern.grainSize),
            burnDirectionalShare: unit(pattern.burnDirectionalShare), pixelBlockGrowth: clampedHUDMetric(style.pixelBlockGrowth ?? 8))
||||||| base
            viewport: viewport.abi, rimColor: style.rimColor, shadowColor: style.shadowColor, burnColor: style.burnColor, shadowFeather: style.shadowFeather, rimWidth: style.rimWidth,
            hdrBoost: style.hdrBoost, burnEmberWidth: style.burnEmberWidth, shadowOffset: style.shadowOffset, mode: mode.shaderValue, flags: flags, genieNear: limits(timing.near),
            genieFar: limits(timing.far), genieFadeStart: unit(timing.fadeStart), grainSize: clampedHUDMetric(pattern.grainSize), burnDirectionalShare: unit(pattern.burnDirectionalShare),
            pixelBlockGrowth: clampedHUDMetric(style.pixelBlockGrowth ?? 8))
=======
            frame: viewport.frame(flags: flags, headroom: style.hdrBoost, shadowColor: style.shadowColor, shadowFeather: style.shadowFeather), rimColor: style.rimColor,
            peekColor: style.burnColor * SIMD4(1, 1, 1, 0.45), shadowOffset: style.shadowOffset, genieNear: limits(timing.near), genieFar: limits(timing.far), genieFadeStart: unit(timing.fadeStart),
            rimWidth: style.rimWidth, peekVeil: 0.5, peekLength: 2 * style.edgePeekExtent)
>>>>>>> shaders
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
        case .zoneQuads: .zoneQuad
        case .zoneField: .zoneField
        case .tilingGuides: .tilingGuide
        case .focusBorders: .focusBorder
        case .windowProxies(let input, let texture): .windowProxy(mode: input.presented.shaderValue, textured: texture != nil)
        }
    }

    fileprivate func encoding(
        in viewport: HUDOverlayViewport, device: any MTLDevice
    ) throws(RenderingError) -> (texture: (any MTLTexture)?, vertices: Int, instances: Int, bind: (inout ScratchArena) throws(RenderingError) -> [BufferBinding])? {
        switch self {
        case .radialMenu(let uniforms):
            (nil, (Int(max(uniforms.segmentCount, RadialMenuConfiguration.minimumSegments)) + 1) * 2, 1, { arena throws(RenderingError) in try arena.bind(uniforms, [] as [UInt32]) })
        case .zoneQuads(let input) where input.indices.isEmpty, .zoneField(let input) where input.indices.isEmpty: nil
        case .zoneQuads(let input): (nil, 4, input.indices.count, { arena throws(RenderingError) in try arena.bind(input.abi(in: viewport), input.instances) })
        case .zoneField(let input): (nil, 4, 1, { arena throws(RenderingError) in try arena.bind(input.merged.abi(in: viewport), input.instances) })
        case .tilingGuides(let guides) where guides.isEmpty: nil
        case .tilingGuides(let guides): (nil, 4, guides.count, { arena throws(RenderingError) in try arena.bind(viewport.frame(), guides) })
        case .focusBorders(let input) where input.instances.isEmpty: nil
        case .focusBorders(let input): (nil, 10, input.instances.count, { arena throws(RenderingError) in try input.bindings(in: viewport, scratch: &arena) })
        case .windowProxies(_, let texture?) where texture.device !== device: throw .unmet(.sameDevice)
        case .windowProxies(_, let texture?) where texture.textureType != .type2D: throw .unmet(.textureType(.type2D))
        case .windowProxies(_, let texture?) where texture.isFramebufferOnly || (!texture.usage.isEmpty && !texture.usage.contains(.shaderRead)): throw .unmet(.textureUsage(.shaderRead))
        case .windowProxies(let input, let texture) where !input.instances.isEmpty && (texture != nil || input.mode == .edgePeek):
            (texture, 4, input.instances.count, { arena throws(RenderingError) in try arena.bind(input.abi(in: viewport), input.instances.map { $0.abi(mode: input.presented, style: input.style) }) })
        case .windowProxies: nil
        }
    }
}

struct HUDMetalCanvas: View {
    var configuration = MetalSurfaceConfiguration()
    var cadence = EffectPass.Cadence.demand
    var accent: AdaptiveColor?
    var onPresentation: (@MainActor @Sendable () -> Void)?
    let passes: @MainActor @Sendable (HUDOverlayViewport, EffectContext, EffectBudget) -> [HUDPass]

    @Environment(\.themeAccent) private var inheritedAccent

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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func clampedHUDMetric<Metric: FloatingPoint>(_ value: Metric, minimum: Metric = 0) -> Metric { value.isFinite ? max(minimum, value) : minimum }

func clampedHUDMetrics<each Metric: FloatingPoint>(_ values: repeat each Metric) -> (repeat each Metric) { (repeat clampedHUDMetric(each values)) }

extension PassGraph {
    @MainActor mutating func hudPass(_ passes: [HUDPass], viewport: HUDOverlayViewport, target: any MTLTexture, loadAction: MTLLoadAction = .clear, onEncoded: () -> Void = {}) throws(RenderingError) {
        let encodings = try passes.map { pass throws(RenderingError) in try pass.encoding(in: viewport, device: target.device).map { (pass.shader, $0) } }.compactMap(\.self)
        let draws = try encodings.map { shader, encoding throws(RenderingError) in
            try HUDPipelineRegistry.shared.entry(for: shader, pixelFormat: target.pixelFormat, device: target.device).pipeline.map { pipeline throws(RenderingError) in
                let buffers = try encoding.bind(&scratch)
                let table = try argumentTable(buffers: buffers, textures: [encoding.texture])
                return (pipeline: pipeline, table: table, buffers: buffers, texture: encoding.texture, vertices: encoding.vertices, instances: encoding.instances)
            }
        }.compactMap(\.self)
        let buffers = draws.flatMap(\.buffers).compactMap(\.allocation)
        let bufferUses = buffers.map { PassResourceUsage(resource: $0, access: .read(stages: [.vertex, .fragment])) }
        let textureUses = draws.compactMap(\.texture).map { PassResourceUsage(resource: $0, access: .read(stages: .fragment)) }
        try renderPass(descriptor: .color(target, load: loadAction), label: "WindowHUD", usages: bufferUses + textureUses) { scope in
            scope.encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(target.width), height: Double(target.height), znear: 0, zfar: 1))
            scope.encoder.setScissorRect(MTLScissorRect(x: 0, y: 0, width: target.width, height: target.height))
            draws.forEach { draw in
                scope.setRenderPipelineState(draw.pipeline)
                scope.setArgumentTable(draw.table, atStages: [.vertex, .fragment])
                scope.encoder.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: draw.vertices, instanceCount: draw.instances)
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

extension SIMD4<Float> { fileprivate func covering(_ least: SIMD2<Float>) -> Self { Self(lowHalf: lowHalf, highHalf: pointwiseMax(highHalf, least)) } }

extension ZoneInstance {
    init(
<<<<<<< rebuild
        bounds: CGRect, fillColor: SIMD4<Float>, accentColor: SIMD4<Float>, borderColor: SIMD4<Float>, cornerRadii: BezelRadii, borderWidth: Float = 1, glowRadius: Float = 8,
        sensitivityHalo: Float = 0, haloWidth: Float = 1, progress: Float = 1, flags: ZoneFlags = .continuousCorners, shadowOffset: SIMD2<Float> = .zero
||||||| base
        bounds: CGRect, fillColor: SIMD4<Float>, accentColor: SIMD4<Float>, borderColor: SIMD4<Float>, cornerRadii: BezelRadii = .uniform(BezelRadii.standardWindowCorner), borderWidth: Float = 1,
        glowRadius: Float = 8, sensitivityHalo: Float = 0, haloWidth: Float = 1, progress: Float = 1, flags: ZoneFlags = .continuousCorners, shadowOffset: SIMD2<Float> = .zero
=======
        bounds: CGRect, fillColor: SIMD4<Float>, accentColor: SIMD4<Float>, borderColor: SIMD4<Float>, cornerRadii: BezelRadii = .uniform(BezelRadii.standardWindowCorner), borderWidth: Float = 1,
        glowRadius: Float = 8, sensitivityHalo: Float = 0, haloWidth: Float = 1, progress: Float = 1, flags: OverlayFlags = .continuousCorners, shadowOffset: SIMD2<Float> = .zero
>>>>>>> shaders
    ) {
        self.init(
            bounds: bounds.overlayBounds, cornerRadii: cornerRadii.overlayRadii, fillColor: fillColor, accentColor: accentColor, borderColor: borderColor, borderWidth: borderWidth,
            glowRadius: glowRadius, sensitivityHalo: sensitivityHalo, haloWidth: haloWidth, progress: progress, flags: flags, shadowOffset: shadowOffset)
    }
}

extension CGRect { var overlayBounds: SIMD4<Float> { SIMD4(Float(minX), Float(minY), Float(width), Float(height)) } }

extension BezelRadii { var overlayRadii: SIMD4<Float> { SIMD4(Float(topLeading), Float(topTrailing), Float(bottomLeading), Float(bottomTrailing)) } }
