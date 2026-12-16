public import CoreGraphics
internal import EffectsLayout
internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum GlassFunction: String, EffectFunction {
    case clear = "clear_glass"
    case lens = "liquid_lens"
    case bevel = "glass_bevel"
    case relief = "glass_relief"
    case fluted = "fluted_glass"

    var usage: Shader.UsageType { .layerEffect }
}

// --- [MODELS] --------------------------------------------------------------------------

public enum GlassEffect: DrawnEffect {
    case clearGlass(
        cornerRadii: SIMD4<Float>? = nil, continuousCorners: Bool = true, tint: Color? = nil, tintOpacity: CGFloat = 0.08, rimColor: Color? = nil, rimOpacity: CGFloat = 0.32, feather: CGFloat = 1.5,
        bend: CGFloat = 0.12, dispersion: CGFloat = 2.5, frost: CGFloat = 0.8, rimWidth: CGFloat = 1.25, refractiveIndex: CGFloat? = nil, specularStrength: CGFloat = 0.42,
        material: OpticalMaterial = .bk7, domeHeight: CGFloat? = nil, lighting: MaterialLighting = MaterialLighting(roughness: 0.24))
    case liquidLens(
        cornerRadius: CGFloat? = nil, thickness: CGFloat = 14, refractiveIndex: CGFloat? = nil, dispersion: CGFloat = 1.2, fresnelStrength: CGFloat = 0.65, bandAngle: Angle = .degrees(35),
        bandWidth: CGFloat = 0.22, tint: Color? = nil, tintOpacity: CGFloat = 0.06, rimColor: Color? = nil, rimOpacity: CGFloat = 0.45, continuousCorners: Bool = true,
        material: OpticalMaterial = .bk7, domeHeight: CGFloat = 0, lighting: MaterialLighting = MaterialLighting(roughness: 0.24))
    case enclosureBevel(
        cornerRadius: CGFloat = 18, bevelWidth: CGFloat = 2.5, keyStrength: CGFloat = 0.8, fillStrength: CGFloat = 0.35, tint: Color? = nil, tintOpacity: CGFloat = 0.06, highlightColor: Color? = nil,
        lighting: MaterialLighting = MaterialLighting())
    case reliefSurface(
        depth: CGFloat = 4, smoothness: CGFloat = 1.5, lightAngle: Angle = .degrees(-45), highlightColor: Color? = nil, highlightOpacity: CGFloat = 0.4, refractiveIndex: CGFloat = 1.5,
        dispersion: CGFloat = 0, height: Coverage? = nil)

    public var authoredColors: Set<Color> {
        let colors: [Color?] =
            switch self {
            case .clearGlass(_, _, let tint, _, let rim, _, _, _, _, _, _, _, _, _, _, let lighting), .liquidLens(_, _, _, _, _, _, _, let tint, _, let rim, _, _, _, _, let lighting):
                [tint, rim, lighting.lights.first?.color]
            case .enclosureBevel(_, _, _, _, let tint, _, let highlight, _): [tint, highlight]
            case .reliefSurface(_, _, _, let highlight, _, _, _, _): [highlight]
            }
        return Set(colors.compactMap(\.self))
    }

    public var degradesOnReduceTransparency: Bool {
        switch self {
        case .clearGlass, .liquidLens: true
        case .enclosureBevel, .reliefSurface: false
        }
    }

    public var drivers: EffectDriver {
        switch self {
        case .liquidLens: .hover
        case .reliefSurface(_, _, _, _, _, _, _, let field): field?.drivers ?? []
        case .clearGlass, .enclosureBevel: []
        }
    }

    // --- [DRAWING]

    public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let scale = Float(budget.sampleScale)
        let halfSide = Float(max(0, min(size.width, size.height))) / 2
        let pixel = Float(context.pixelLength)
        switch self {
        case .clearGlass(
            let radii, let continuous, let tint, let tintOpacity, let rimColor, let rimOpacity, let feather, let bend, let dispersion, let frost, let rimWidth, let index, let specular, let material,
            let domeHeight, let lighting):
            let reflection = lighting.glassReflection(in: context)
            let record = ClearGlassRecord(
                radii: radii ?? SIMD4(repeating: context.theme.cornerRadius), reflection: reflection.lobe, material: material, continuous: continuous ? 1 : 0,
                feather: Float(max(CGFloat(pixel), feather)), bend: Float(bend) * scale, dispersion: Float(dispersion) * scale, frost: context.reduceTransparency ? 0 : Float(max(0, frost)) * scale,
                rim: Float(max(0, rimWidth)), index: Self.indexOverride(index), specular: Float(max(0, specular)), dome: max(0, domeHeight.map(Float.init) ?? (halfSide * abs(Float(bend)) * 4)))
            let frostReach = record.frost > 0 ? 0.75 * record.frost + 0.5 * pixel : 0
            let reach = abs(record.bend) * Float(max(0, max(size.width, size.height))) / 2 + abs(record.dispersion) + frostReach
            return EffectDraw(GlassFunction.clear, record, colors: Self.colors(tint, tintOpacity, rimColor, rimOpacity, in: context) + [reflection.color], reach: GlassEffect.reach(reach))
        case .liquidLens(
            let cornerRadius, let thickness, let index, let dispersion, let fresnel, let bandAngle, let bandWidth, let tint, let tintOpacity, let rimColor, let rimOpacity, let continuous,
            let material, let domeHeight, let lighting):
            let pointer = context.interaction
            let center = pointer.isActive ? SIMD2(Float(pointer.normalizedLocation.x), Float(pointer.normalizedLocation.y)) : SIMD2(repeating: 0.5)
            let reflection = lighting.glassReflection(in: context)
            let record = LiquidLensRecord(
                reflection: reflection.lobe, center: center, band: SIMD2(Float(bandAngle.radians), Float(max(0.02, bandWidth))), material: material, continuous: continuous ? 1 : 0,
                radius: max(0, cornerRadius.map(Float.init) ?? context.theme.cornerRadius), thickness: Float(max(0, thickness)) * scale, index: Self.indexOverride(index),
                dispersion: Float(max(0, dispersion)) * scale, fresnel: Float(max(0, fresnel)), dome: Float(max(0, domeHeight)))
            return EffectDraw(
                GlassFunction.lens, record, colors: Self.colors(tint, tintOpacity, rimColor, rimOpacity, in: context) + [reflection.color], reach: GlassEffect.reach(record.thickness + record.dome))
        case .enclosureBevel(let cornerRadius, let bevelWidth, let keyStrength, let fillStrength, let tint, let tintOpacity, let highlight, let lighting):
            let directions = lighting.lights.prefix(2).map { light in
                let direction = SIMD2(light.direction.x, light.direction.y)
                let length = simd_length(direction)
                return length.isFinite && length > 0 ? direction / length : .zero
            }
            let key = directions.first ?? .zero
            let fill = directions.dropFirst().first ?? .zero
            let record = GlassBevelRecord(
                direction: SIMD4(key.x, key.y, fill.x, fill.y), strength: SIMD2(Float(max(0, keyStrength)), Float(max(0, fillStrength))), radius: Float(max(0, cornerRadius)),
                width: Float(max(CGFloat(pixel), bevelWidth)))
            let colors = [context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1)), context.resolveColor(highlight, fallback: \.primaryInk)]
            return EffectDraw(GlassFunction.bevel, record, colors: colors)
        case .reliefSurface(let depth, let smoothness, let lightAngle, let highlight, let opacity, let index, let dispersion, let field):
            let record = GlassReliefRecord(
                field: (field ?? .whole).record(at: context.time), depth: Float(max(depth, 0)) * scale, smoothness: Float(max(smoothness, CGFloat(pixel))), bearing: Float(lightAngle.radians),
                index: Float(max(index, 1)), dispersion: Float(max(dispersion, 0)), fromAlpha: field == nil ? 1 : 0)
            return EffectDraw(
                GlassFunction.relief, record, colors: [context.resolveColor(highlight, fallback: \.primaryInk, opacity: min(max(opacity, 0), 1))], image: field?.picture?.image,
                reach: GlassEffect.reach(max(record.depth, record.smoothness)))
        }
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let backdrop: (any MTLTexture)? =
            switch self {
            case .clearGlass(_, _, _, _, _, _, _, _, _, let frost, _, _, _, _, _, _):
                try frosted(source, radius: context.reduceTransparency ? 0 : max(0, frost) * budget.sampleScale / context.pixelLength, context: context, session: session, into: &graph)
            case .liquidLens, .enclosureBevel, .reliefSurface: nil
            }
        try encode(source: source, image: backdrop, destination: destination, context: context, budget: budget, into: &graph)
    }

    private func frosted(_ source: any MTLTexture, radius: CGFloat, context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> (any MTLTexture)? {
        let available = Int.bitWidth - max(source.width, source.height).leadingZeroBitCount
        let count = 1 + Int(min(CGFloat(available - 1), ceil(log2(max(radius, 1)))))
        let encoding = context.destination.stored(in: source.pixelFormat).displayEncoding
        let format = source.pixelFormat.blurIntermediate(on: session.device)
        switch count {
        case ...1: return nil
        case ...source.mipmapLevelCount where encoding == encoding.linear && source.pixelFormat == format: return source
        default:
            let (pyramid, views) = try session.pyramid(of: Self.self, width: source.width, height: source.height, pixelFormat: format, levels: count, in: &graph)
            try EffectLibrary.encode(BlurEffect.sourcePasses(source: source, origin: .zero, encoding: encoding, levels: views), into: &graph, label: "Effects.GlassFrost")
            return pyramid
        }
    }

    internal static func reach(_ points: Float) -> CGSize { CGSize(width: CGFloat(points), height: CGFloat(points)) }

    private static func colors(_ tint: Color?, _ tintOpacity: CGFloat, _ rim: Color?, _ rimOpacity: CGFloat, in context: EffectContext) -> [SIMD4<Float>] {
        [context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1)), context.resolveColor(rim, fallback: \.border, opacity: min(max(rimOpacity, 0), 1))]
    }

    private static func indexOverride(_ value: CGFloat?) -> Float { value.map(Float.init).flatMap { $0.isFinite ? max(1, $0) : nil } ?? 0 }
}

extension MaterialLighting {
    internal func glassReflection(in context: EffectContext) -> (lobe: SIMD4<Float>, color: SIMD4<Float>) {
        switch lights.first {
        case let light? where light.direction.z > 0 && light.intensity > 0:
            let half = simd_normalize(simd_normalize(light.direction) + SIMD3(0, 0, 1))
            let alpha = min(max(roughness, 0.05), 1)
            let angular = min(max(light.angularRadius, 0), 1)
            let width = alpha * alpha + angular * angular
            let color = context.resolveRGBA(light.color)
            return (SIMD4(half.x, half.y, half.z, 2 / width), SIMD4(color.x * light.intensity, color.y * light.intensity, color.z * light.intensity, color.w))
        case .some, nil: return (.zero, .zero)
        }
    }
}
