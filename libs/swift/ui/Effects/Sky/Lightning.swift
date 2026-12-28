internal import Darwin
internal import EffectsLayout
internal import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Lightning: DrawnEffect {
    public var start: UnitPoint = UnitPoint(x: 0.5, y: 0)
    public var end: UnitPoint = UnitPoint(x: 0.5, y: 1)
    public var thickness: Float = 0.00085
    public var jitter: Float = 0.36
    public var roughness: Float = 0.58
    public var depth: Int? = nil
    public var branches: Int = 16
    public var branchChance: Float = 0.68
    public var branchReach: Float = 0.46
    public var spread: Angle = .radians(0.5)
    public var taper: Float = 0.48
    public var flashesPerSecond: Double = 1
    public var strokes: Int = 3
    public var glowReach: Float = 0.045
    public var glowStops: Float? = -1.7
    public var glowFalloff: Float = 1
    public var radiance: Float = 2.4
    public var sceneFlash: Float = 0
    public var coreColor: Color? = .white
    public var glowColor: Color? = Color(.sRGBLinear, red: 0.1, green: 0.24, blue: 1)
    public var seed: UInt32 = 0

    public var drivers: EffectDriver { flashesPerSecond > 0 ? .clock : [] }
    public var authoredColors: Set<Color> { Set([coreColor, glowColor].compactMap(\.self)) }
    public var withoutFlashes: Self { with { bolt in bolt.flashesPerSecond = 0 } }

    private func colors(in context: EffectContext) -> [SIMD4<Float>] { [context.resolveColor(coreColor, fallback: \.primaryInk), context.resolveColor(glowColor, fallback: \.accent)] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        EffectDraw(ProceduralFunction.lightning, record(in: frame.bounds.size, pixel: Float(frame.context.pixelLength), at: frame.context.time), colors: colors(in: frame.context))
    }

    private func record(in size: CGSize, pixel: Float, at time: Double) -> shader_lightning {
        let levels = Int(Bolt_limit.bolt_limit_levels.rawValue)
        let extent = SIMD2(Float(size.width), Float(size.height))
        let unit = 1 / max(1, min(extent.x, extent.y))
        let first = SIMD2(Float(start.x), Float(start.y)) * extent
        let last = SIMD2(Float(end.x), Float(end.y)) * extent
        let center = (first + last) * 0.5
        let axis = last - first
        let length = hypot(axis.x, axis.y)
        let direction = length > 0 ? axis / length : SIMD2(0, 1)
        let horizontal = SIMD2(direction.y, -direction.x)
        let row = SIMD2(horizontal.x, -direction.x) * unit
        let column = SIMD2(horizontal.y, -direction.y) * unit
        let frame = metal_packed_float3x2(rows: (row * pixel, column * pixel, -row * center.x - column * center.y))
        let clock = max(0, flashesPerSecond) * time
        let turn = clock.isFinite ? clock : 0
        let event = floor(turn)
        let stroke = (turn - event) * Double(max(1, strokes))
        let pulse = Float(1 - (stroke - floor(stroke)))
        let path = Bolt_path(
            length: length * unit * 0.5, thickness: max(0, thickness), displacement: max(0, jitter), reach: max(0, branchReach), spread: Float(spread.radians), taper: min(max(taper, 0), 1), clock: 0,
            depth: Int32(min(max(depth ?? levels, 0), levels)), seed: .init(seed: Int32(bitPattern: seed), draw: Float(event).bitPattern, stream: Bolt_path.self), roughness: min(max(roughness, 0), 1),
            chance: min(max(branchChance, 0), 1))
        let halo = glowStops == nil ? 0 : max(0, glowReach)
        let gain = glowStops.map { exp2(min(max($0, -24), 24)) } ?? 0
        let falloff = max(0.01, glowFalloff)
        let peak = exp2(min(max(radiance, -24), 24)) * pulse
        let support = path.thickness * 0.5 + halo * max(1, log(max(1, peak * gain * Float(UInt16.max))) / falloff)
        return shader_lightning(
            path: path, field: Bolt_field(frame: frame, reach: halo / falloff, gain: gain), support: support, radiance: peak, flash: exp2(min(max(sceneFlash, -24), 24) * pulse),
            branches: path.reach > 0 && path.taper > 0 && path.chance > 0 ? UInt32(min(max(branches, 0), (1 << levels) - 1)) : 0)
    }

    public func encode(_ textures: EffectTextures, image _: (any MTLTexture)?, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        try textures.destination.requireExtent(of: [source])
        let settings = record(in: frame.bounds.size, pixel: Float(frame.context.pixelLength), at: frame.context.time)
        let placed = shader_effect_frame(frame.context, in: textures.destination.pixelFormat, size: MemoryLayout<shader_lightning>.size)
        let (width, height) = (textures.destination.width, textures.destination.height)
        let active = settings.path.length > 0 && settings.path.thickness > 0 && settings.radiance > 0
        let field: (any MTLTexture)? =
            active
            ? try textures.session.resources(of: Self.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: width, height: height, pixelFormat: .rg32Float, label: "Effects.Bolt")
            } : nil
        let bolt: [Pass] =
            try field.map { texture throws(RenderingError) in
                try ImageShapeLayer.bolt(settings.path, field: Bolt_field(frame: settings.field.frame, reach: 0, gain: 0), branches: Int(settings.branches), into: texture)
            } ?? []
        let space = frame.context.destination.stored(in: textures.destination.pixelFormat).linear
        let palette = colors(in: frame.context).map { ink in
            let light = EffectContext.convertLinearDisplayP3(ink, to: space)
            return SIMD4(light.x * light.w, light.y * light.w, light.z * light.w, light.w)
        }
        let input = frame.context.destination.stored(in: source.pixelFormat).displayEncoding
        let join = EffectLibrary.pass("lightning_field", textures: [textures.destination, source, field], buffers: [.value(placed), .value(settings), .array(palette), .value(input)])
        try EffectLibrary.encode(bolt + [join], into: &graph, label: "Lightning")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Lightning {
    public static var lightning: Self { Self() }
    public static var branchyLightning: Self { Self(jitter: 0.22, roughness: 0.65, branches: 15, branchChance: 0.65, spread: .radians(0.74)) }
}
