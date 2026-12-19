public import CoreGraphics
internal import EffectsLayout
internal import Foundation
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
    public struct Transmission: Equatable, Sendable {
        public var transmittance: SIMD3<Float>
        public var recess: Color
        public var recessOpacity: Float

        public init(transmittance: SIMD3<Float> = SIMD3(0.86, 0.90, 0.95), recess: Color = .black, recessOpacity: Float = 1) {
            self.transmittance = transmittance
            self.recess = recess
            self.recessOpacity = recessOpacity
        }

        fileprivate var record: SIMD4<Float> { SIMD4(simd_clamp(transmittance, .zero, SIMD3(repeating: 1)), min(max(recessOpacity, 0), 1)) }
    }

    case clearGlass(
        cornerRadii: SIMD4<Float>? = nil, continuousCorners: Bool = true, tint: Color? = nil, tintOpacity: CGFloat = 0.08, rimColor: Color? = nil, rimOpacity: CGFloat = 0.32, feather: CGFloat = 1.5,
        bend: CGFloat = 0.12, dispersion: CGFloat = 2.5, frost: CGFloat = 0.8, rimWidth: CGFloat = 1.25, refractiveIndex: CGFloat? = nil, specularStrength: CGFloat = 0.42,
        material: OpticalMaterial = .bk7, domeHeight: CGFloat? = nil, lighting: MaterialLighting = MaterialLighting(roughness: 0.24), transmission: Transmission = Transmission())
    case liquidLens(
        cornerRadius: CGFloat? = nil, thickness: CGFloat = 14, refractiveIndex: CGFloat? = nil, dispersion: CGFloat = 1.2, fresnelStrength: CGFloat = 0.65, bandAngle: Angle = .degrees(35),
        bandWidth: CGFloat = 0.22, tint: Color? = nil, tintOpacity: CGFloat = 0.06, rimColor: Color? = nil, rimOpacity: CGFloat = 0.45, continuousCorners: Bool = true,
        material: OpticalMaterial = .bk7, domeHeight: CGFloat = 0, lighting: MaterialLighting = MaterialLighting(roughness: 0.24), transmission: Transmission = Transmission())
    case enclosureBevel(
        cornerRadius: CGFloat = 18, bevelWidth: CGFloat = 2.5, keyStrength: CGFloat = 1.0 / 3, fillStrength: CGFloat = 0.5, tint: Color? = nil, tintOpacity: CGFloat = 0.06,
        highlightColor: Color? = nil, lighting: MaterialLighting = MaterialLighting(), shade: Color = .black)
    case reliefSurface(
        depth: CGFloat = 4, smoothness: CGFloat = 1.5, lightAngle: Angle = .degrees(-45), highlightColor: Color? = nil, highlightOpacity: CGFloat = 0.4, refractiveIndex: CGFloat = 1.5,
        dispersion: CGFloat = 0, height: Coverage? = nil)

    public var authoredColors: Set<Color> {
        let colors: [Color?] =
            switch self {
            case .clearGlass(_, _, let tint, _, let rim, _, _, _, _, _, _, _, _, _, _, let lighting, let transmission),
                .liquidLens(_, _, _, _, _, _, _, let tint, _, let rim, _, _, _, _, let lighting, let transmission):
                [tint, rim, transmission.recess] + lighting.glassLightColors.map(Optional.some)
            case .enclosureBevel(_, _, _, _, let tint, _, let highlight, let lighting, let shade): [tint, highlight, shade] + lighting.lights.prefix(2).map { Optional($0.color) }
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
            let domeHeight, let lighting, let transmission):
            let reflection = lighting.glassLighting(in: context)
            let record = ClearGlassRecord(
                radii: radii ?? SIMD4(repeating: context.theme.cornerRadius), lighting: reflection.record, transmission: transmission.record, material: material, continuous: continuous ? 1 : 0,
                feather: Float(max(CGFloat(pixel), feather)), bend: Float(bend) * scale, dispersion: Float(dispersion) * scale, frost: context.reduceTransparency ? 0 : Float(max(0, frost)) * scale,
                rim: Float(max(0, rimWidth)), index: Self.indexOverride(index), specular: Float(max(0, specular)), dome: max(0, domeHeight.map(Float.init) ?? (halfSide * abs(Float(bend)) * 4)))
            let frostReach = record.frost > 0 ? 0.75 * record.frost + 0.5 * pixel : 0
            let reach = abs(record.bend) * Float(max(0, max(size.width, size.height))) / 2 + abs(record.dispersion) + frostReach
            let colors = Self.colors(tint, tintOpacity, rimColor, rimOpacity, in: context) + [context.resolveRGBA(transmission.recess)]
            return EffectDraw(GlassFunction.clear, record, payload: reflection.lights, colors: colors, reach: Self.reach(reach))
        case .liquidLens(
            let cornerRadius, let thickness, let index, let dispersion, let fresnel, let bandAngle, let bandWidth, let tint, let tintOpacity, let rimColor, let rimOpacity, let continuous,
            let material, let domeHeight, let lighting, let transmission):
            let pointer = context.interaction
            let center = pointer.isActive ? SIMD2(Float(pointer.normalizedLocation.x), Float(pointer.normalizedLocation.y)) : SIMD2(repeating: 0.5)
            let reflection = lighting.glassLighting(in: context)
            let record = LiquidLensRecord(
                lighting: reflection.record, transmission: transmission.record, center: center, band: SIMD2(Float(bandAngle.radians), Float(max(0.02, bandWidth))), material: material,
                continuous: continuous ? 1 : 0, radius: max(0, cornerRadius.map(Float.init) ?? context.theme.cornerRadius), thickness: Float(max(0, thickness)) * scale,
                index: Self.indexOverride(index), dispersion: Float(max(0, dispersion)) * scale, fresnel: Float(max(0, fresnel)), dome: Float(max(0, domeHeight)))
            let colors = Self.colors(tint, tintOpacity, rimColor, rimOpacity, in: context) + [context.resolveRGBA(transmission.recess)]
            return EffectDraw(GlassFunction.lens, record, payload: reflection.lights, colors: colors, reach: Self.reach(record.thickness + record.dome))
        case .enclosureBevel(let cornerRadius, let bevelWidth, let keyStrength, let fillStrength, let tint, let tintOpacity, let highlight, let lighting, let shade):
            let lights = lighting.lights.prefix(2).map { light in
                let direction = SIMD2(light.direction.x, light.direction.y)
                let length = simd_length(direction)
                return (direction: length.isFinite && length > 0 ? direction / length : .zero, intensity: max(light.intensity, 0), color: context.resolveRGBA(light.color))
            }
            let absent: (direction: SIMD2<Float>, intensity: Float, color: SIMD4<Float>) = (.zero, 0, .zero)
            let key = lights.first ?? absent
            let fill = lights.dropFirst().first ?? absent
            let record = GlassBevelRecord(
                direction: SIMD4(key.direction.x, key.direction.y, fill.direction.x, fill.direction.y),
                strength: SIMD2(Float(max(0, keyStrength)) * key.intensity, Float(max(0, fillStrength)) * fill.intensity), radius: Float(max(0, cornerRadius)),
                width: Float(max(CGFloat(pixel), bevelWidth)))
            let colors = [
                context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1)), context.resolveColor(highlight, fallback: \.primaryInk), context.resolveRGBA(shade), key.color,
                fill.color
            ]
            return EffectDraw(GlassFunction.bevel, record, colors: colors)
        case .reliefSurface(let depth, let smoothness, let lightAngle, let highlight, let opacity, let index, let dispersion, let field):
            let record = GlassReliefRecord(
                field: (field ?? .whole).record(at: context.time), depth: Float(max(depth, 0)) * scale, smoothness: Float(max(smoothness, CGFloat(pixel))), bearing: Float(lightAngle.radians),
                index: Float(max(index, 1)), dispersion: Float(max(dispersion, 0)), fromAlpha: field == nil ? 1 : 0)
            return EffectDraw(
                GlassFunction.relief, record, colors: [context.resolveColor(highlight, fallback: \.primaryInk, opacity: min(max(opacity, 0), 1))], images: [field?.picture?.image],
                reach: GlassEffect.reach(max(record.depth, record.smoothness)))
        }
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let backdrop: (any MTLTexture)? =
            switch self {
            case .clearGlass(_, _, _, _, _, _, _, _, _, let frost, _, _, _, _, _, _, _):
                try frosted(source, radius: context.reduceTransparency ? 0 : max(0, frost) * budget.sampleScale / context.pixelLength, context: context, session: session, into: &graph)
            case .liquidLens, .enclosureBevel, .reliefSurface: nil
            }
        try encode(source: source, image: backdrop, destination: destination, context: context, budget: budget, into: &graph)
    }

    private func frosted(_ source: any MTLTexture, radius: CGFloat, context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> (any MTLTexture)? {
        let available = BlurEffect.levelCount(width: source.width, height: source.height)
        let count = 1 + Int(min(CGFloat(available - 1), ceil(log2(max(1, radius)))))
        switch count {
        case ...1: return nil
        default:
            let encoding = context.destination.stored(in: source.pixelFormat).displayEncoding
            let format = source.pixelFormat.blurIntermediate(on: session.device)
            let (pyramid, views) = try session.pyramid(of: ClearGlassRecord.self, width: source.width, height: source.height, pixelFormat: format, levels: count, in: &graph)
            try EffectLibrary.encode(BlurEffect.sourcePasses(source: source, origin: .zero, encoding: encoding, levels: views), into: &graph, label: "Effects.GlassFrost")
            return pyramid
        }
    }

    internal static func reach(_ points: Float) -> CGSize { CGSize(width: CGFloat(points), height: CGFloat(points)) }

    private static func colors(_ tint: Color?, _ tintOpacity: CGFloat, _ rim: Color?, _ rimOpacity: CGFloat, in context: EffectContext) -> [SIMD4<Float>] {
        [context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1)), context.resolveColor(rim, fallback: \.border, opacity: min(max(rimOpacity, 0), 1))]
    }

    internal static func indexOverride(_ value: CGFloat?) -> Float { value.map(Float.init).flatMap { $0.isFinite ? max(1, $0) : nil } ?? 0 }
}

extension MaterialLighting {
    internal var glassLightColors: [Color] { lights.prefix(Self.lightCapacity).map(\.color) }

    internal func glassLighting(in context: EffectContext, overriding color: Color? = nil) -> (record: GlassLightingRecord, lights: Data) {
        let tint = color.map(context.resolveLinearSRGB)
        let emitters = lights.prefix(Self.lightCapacity).compactMap { light -> FinishLightRecord? in
            switch light.bearing() {
            case let direction where direction.z > 0 && light.intensity.isFinite && light.intensity > 0:
                return tint.map { tint in FinishLightRecord(direction: direction, color: SIMD4(tint.x, tint.y, tint.z, 0) * (light.intensity * tint.w)) } ?? light.record(in: context)
            default: return nil
            }
        }
        let key = emitters.first?.direction ?? .zero
        let edge = SIMD2(key.x, key.y)
        let length = simd_length(edge)
        let record = GlassLightingRecord(edge: length > 0 ? edge / length : .zero, roughness: min(max(0.05, roughness), 1), count: UInt32(emitters.count))
        return (record, Data(elements: emitters))
    }
}
