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
    case panel = "glass_panel"
    case relief = "glass_relief"
    case fluted = "fluted_glass"

    var usage: Shader.UsageType { .layerEffect }
}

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

        internal static let clear = Self(transmittance: SIMD3(repeating: 1), recessOpacity: 0)
    }

    case clearGlass(
        cornerRadii: SIMD4<Float>? = nil, continuousCorners: Bool = true, tint: Color? = nil, tintOpacity: CGFloat = 0.08, rimColor: Color? = nil, rimOpacity: CGFloat = 0.32, feather: CGFloat = 1.5,
        bend: CGFloat = 0.12, frost: CGFloat = 0.8, rimWidth: CGFloat = 1.25, specularStrength: CGFloat = 0.42,
        glass: LensGlass = LensGlass(curve: dielectric_n_bk7.index, index: 0, spread: 2.5), domeHeight: CGFloat? = nil, lighting: MaterialLighting = MaterialLighting(roughness: 0.24), transmission: Transmission = Transmission())
    case liquidLens(
        cornerRadius: CGFloat? = nil, thickness: CGFloat = 14, fresnelStrength: CGFloat = 0.65, bandAngle: Angle = .degrees(35),
        bandWidth: CGFloat = 0.22, tint: Color? = nil, tintOpacity: CGFloat = 0.06, rimColor: Color? = nil, rimOpacity: CGFloat = 0.45, continuousCorners: Bool = true,
        glass: LensGlass = LensGlass(curve: dielectric_n_bk7.index, index: 0, spread: 1.2), domeHeight: CGFloat = 0, lighting: MaterialLighting = MaterialLighting(roughness: 0.24), transmission: Transmission = Transmission())
    case enclosureBevel(
        cornerRadius: CGFloat = 18, bevelWidth: CGFloat = 2.5, keyStrength: CGFloat = 1.0 / 3, fillStrength: CGFloat = 0.5, tint: Color? = nil, tintOpacity: CGFloat = 0.06,
        highlightColor: Color? = nil, lighting: MaterialLighting = MaterialLighting(), shade: Color = .black)
    case reliefSurface(
        depth: CGFloat = 4, smoothness: CGFloat = 1.5, lightAngle: Angle = .degrees(-45), highlightColor: Color? = nil, highlightOpacity: CGFloat = 0.4,
        glass: LensGlass = LensGlass(curve: dielectric_n_bk7.index, index: 1.5, spread: 0), height: Coverage? = nil)

    public var drivers: EffectDriver {
        switch self {
        case .liquidLens: .hover
        case .reliefSurface(_, _, _, _, _, _, let field): field?.drivers ?? []
        case .clearGlass, .enclosureBevel: []
        }
    }

    public var authoredColors: Set<Color> {
        let colors: [Color?] =
            switch self {
            case .clearGlass(_, _, let tint, _, let rim, _, _, _, _, _, _, _, _, let lighting, let transmission),
                .liquidLens(_, _, _, _, _, let tint, _, let rim, _, _, _, _, let lighting, let transmission):
                [tint, rim, transmission.recess] + lighting.glassLightColors.map(Optional.some)
            case .enclosureBevel(_, _, _, _, let tint, _, let highlight, let lighting, let shade): [tint, highlight, shade] + lighting.lights.prefix(2).map { Optional($0.color) }
            case .reliefSurface(_, _, _, let highlight, _, _, _): [highlight]
            }
        return Set(colors.compactMap(\.self))
    }

    public var degradesOnReduceTransparency: Bool {
        switch self {
        case .clearGlass, .liquidLens: true
        case .enclosureBevel, .reliefSurface: false
        }
    }

    // --- [DRAWING]

    public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let scale = Float(budget.sampleScale)
        let halfSide = Float(max(0, min(size.width, size.height))) / 2
        let pixel = Float(context.pixelLength)
        switch self {
        case .clearGlass(
            let radii, let continuous, let tint, let tintOpacity, let rimColor, let rimOpacity, let feather, let bend, let frost, let rimWidth, let specular, let glass,
            let domeHeight, let lighting, let transmission):
            let depth = abs(Float(bend)) * Float(max(0, max(size.width, size.height))) / 2 * scale
            let frost = context.reduceTransparency ? 0 : Float(max(0, frost)) * scale
            let body = lighting.glass(
                in: context, lens: glass.bent(by: scale), reflectance: SIMD2(0, Float(max(0, specular))), transmission: transmission, thickness: depth, lift: depth, frost: frost,
                rim: Float(max(0, rimWidth)))
            let record = GlassPanelRecord(
                glass: body.record, radii: radii ?? SIMD4(repeating: context.theme.cornerRadius), center: SIMD2(repeating: 0.5), footprint: .one, bezel: 0,
                dome: max(0, domeHeight.map(Float.init) ?? (halfSide * abs(Float(bend)) * 4)), feather: Float(max(0, feather)), band: .zero, continuous: continuous ? 1 : 0)
            let inks = Self.inks(tint, tintOpacity, rimColor, rimOpacity, recess: transmission.recess, in: context)
            return EffectDraw(GlassFunction.panel, record, payload: body.lamps, colors: inks, reach: body.reach(rising: record.dome))
        case .liquidLens(
            let cornerRadius, let thickness, let fresnel, let bandAngle, let bandWidth, let tint, let tintOpacity, let rimColor, let rimOpacity, let continuous,
            let glass, let domeHeight, let lighting, let transmission):
            let pointer = context.interaction
            let depth = Float(max(0, thickness)) * scale
            let body = lighting.glass(
                in: context, lens: glass.bent(by: scale), reflectance: SIMD2(0, Float(max(0, fresnel))), transmission: transmission, thickness: depth, lift: depth, rim: 1.5 * pixel)
            let record = GlassPanelRecord(
                glass: body.record, radii: SIMD4(repeating: max(0, cornerRadius.map(Float.init) ?? context.theme.cornerRadius)),
                center: pointer.isActive ? SIMD2(Float(pointer.normalizedLocation.x), Float(pointer.normalizedLocation.y)) : SIMD2(repeating: 0.5), footprint: .one, bezel: 0,
                dome: Float(max(0, domeHeight)), feather: 0, band: SIMD2(Float(bandAngle.radians), Float(max(0.02, bandWidth))), continuous: continuous ? 1 : 0)
            let inks = Self.inks(tint, tintOpacity, rimColor, rimOpacity, recess: transmission.recess, in: context)
            return EffectDraw(GlassFunction.panel, record, payload: body.lamps, colors: inks, reach: body.reach(rising: record.dome))
        case .enclosureBevel(let cornerRadius, let bevelWidth, let keyStrength, let fillStrength, let tint, let tintOpacity, let highlight, let lighting, let shade):
            let width = Float(max(CGFloat(pixel), bevelWidth))
            var lit = lighting
            lit.lights = zip(lighting.lights, [keyStrength, fillStrength]).map { light, strength in
                MaterialLighting.Light(direction: light.direction, intensity: light.intensity * Float(max(0, strength)), color: light.color, angularRadius: light.angularRadius)
            }
            let body = lit.glass(in: context, lens: LensGlass(curve: dielectric_n_bk7.index, index: 0, spread: 0), thickness: width, rim: width)
            let record = GlassPanelRecord(
                glass: body.record, radii: SIMD4(repeating: Float(max(0, cornerRadius))), center: SIMD2(repeating: 0.5), footprint: .one, bezel: width, dome: 0, feather: 0, band: .zero, continuous: 1)
            let rim = context.resolveColor(highlight, fallback: \.primaryInk, opacity: min(max(keyStrength, 0), 1))
            let inks = [context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1)), rim, context.resolveRGBA(shade), .zero]
            return EffectDraw(GlassFunction.panel, record, payload: body.lamps, colors: inks, reach: body.reach())
        case .reliefSurface(let depth, let smoothness, let lightAngle, let highlight, let opacity, let glass, let field):
            let lamp = MaterialLighting.Light(
                direction: SIMD3(Float(cos(lightAngle.radians)), Float(sin(lightAngle.radians)), 0.72), intensity: Float(max(opacity, 0)),
                color: EffectContext.color(inLinearDisplayP3: context.resolveColor(highlight, fallback: \.primaryInk)))
            let height = Float(max(depth, 0)) * scale
            let body = MaterialLighting(roughness: 0.33, lights: [lamp]).glass(in: context, lens: glass.bent(by: 1), thickness: height, lift: height)
            let record = GlassReliefRecord(
                field: (field ?? .whole).record(at: context.time), glass: body.record, smoothness: Float(max(smoothness, CGFloat(pixel))), fromAlpha: field == nil ? 1 : 0)
            let reach = body.reach()
            return EffectDraw(
                GlassFunction.relief, record, payload: body.lamps, colors: Self.absentInks, images: [field?.picture?.image],
                reach: CGSize(width: max(reach.width, CGFloat(record.smoothness)), height: max(reach.height, CGFloat(record.smoothness))))
        }
    }

    internal static let absentInks = [SIMD4<Float>](repeating: .zero, count: 4)

    private static func inks(_ tint: Color?, _ tintOpacity: CGFloat, _ rim: Color?, _ rimOpacity: CGFloat, recess: Color, in context: EffectContext) -> [SIMD4<Float>] {
        [
            context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1)), context.resolveColor(rim, fallback: \.border, opacity: min(max(rimOpacity, 0), 1)),
            context.resolveRGBA(recess), .zero
        ]
    }

    internal static func reach(_ points: Float) -> CGSize { CGSize(width: CGFloat(points), height: CGFloat(points)) }

    // --- [ENCODING]

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let backdrop: (any MTLTexture)? =
            switch self {
            case .clearGlass(_, _, _, _, _, _, _, _, let frost, _, _, _, _, _, _):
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
            let (pyramid, views) = try session.pyramid(of: GlassPanelRecord.self, width: source.width, height: source.height, pixelFormat: format, levels: count, in: &graph)
            try EffectLibrary.encode(BlurEffect.sourcePasses(source: source, origin: .zero, encoding: encoding, levels: views), into: &graph, label: "Effects.GlassFrost")
            return pyramid
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LensGlass {
    internal func bent(by scale: Float) -> Self {
        Self(curve: curve, index: index.isFinite && index > 0 ? max(1, index) : 0, spread: spread.isFinite ? max(0, spread) * scale : 0)
    }

    fileprivate var strongest: Float {
        let blue = curve.index(at: visible_light.shortest)
        return (index > 0 ? index : blue) + spread * (blue - curve.index(at: visible_light.longest))
    }
}

extension RefractiveIndex {
    fileprivate func index(at wavelength: Float) -> Float {
        let squared = wavelength * wavelength
        let strengths = SIMD4(strengths.x, strengths.y, strengths.z, strengths.w)
        let resonances = SIMD4(resonances.x, resonances.y, resonances.z, resonances.w)
        return (1 + (strengths * squared / (squared - resonances)).sum()).squareRoot() + (cauchy.x + cauchy.y / squared) / squared
    }
}

extension LensGlass: @retroactive Equatable {
    public static func == (left: Self, right: Self) -> Bool { identical(left, right) }
}

extension MaterialLighting {
    internal var glassLightColors: [Color] { lights.map(\.color) + [sky, horizon, strip] }

    internal func illumination(
        in context: EffectContext, reflectance: SIMD2<Float> = SIMD2(0, 1), overriding color: Color? = nil
    ) -> (record: IlluminationRecord, lamps: Data) {
        let tint = color.map(context.resolveLinearSRGB)
        let lamps = lights.compactMap { light -> FinishLightRecord? in
            switch light.bearing() {
            case let direction where direction.z > 0 && light.intensity.isFinite && light.intensity > 0:
                return tint.map { tint in FinishLightRecord(direction: direction, color: SIMD4(tint.x, tint.y, tint.z, 0) * (light.intensity * tint.w)) } ?? light.record(in: context)
            default: return nil
            }
        }
        let key = lamps.first?.direction ?? .zero
        let edge = SIMD2(key.x, key.y)
        let length = simd_length(edge)
        let radiance = { (color: Color) in
            let value = context.resolveLinearSRGB(color) * max(environment, 0)
            return PackedFloat3(x: value.x * value.w, y: value.y * value.w, z: value.z * value.w)
        }
        let studio = StudioLight(
            sky: radiance(sky), ground: 0.25, horizon: radiance(horizon), horizonHeight: -0.18, softbox: radiance(strip), softboxSide: -0.37, horizonWidth: 0.12, softboxWidth: 0.11)
        let record = IlluminationRecord(
            studio: studio, roughness: min(max(0.05, roughness), 1), lamps: UInt32(min(lamps.count, Int(shader_most_lamps))), reflectance: pointwiseMax(reflectance, .zero),
            bearing: length > 0 ? edge / length : .zero, shade: 0.35)
        return (record, Data(elements: lamps))
    }

    internal func glass(
        in context: EffectContext, lens: LensGlass, reflectance: SIMD2<Float> = SIMD2(0, 1), transmission: GlassEffect.Transmission = .clear, scattering: Float = 0, thickness: Float,
        lift: Float = 0, frost: Float = 0, rim: Float = 0, shadow: Float = 0, opacity: Float = 1, overriding color: Color? = nil
    ) -> GlassBody {
        let room = illumination(in: context, reflectance: reflectance, overriding: color)
        let clear = simd_clamp(transmission.transmittance, .zero, .one)
        let record = GlassRecord(
            room: room.record, lens: lens, transmittance: PackedFloat3(x: clear.x, y: clear.y, z: clear.z), scattering: scattering, thickness: thickness, lift: lift, frost: frost, rim: rim,
            recess: min(max(transmission.recessOpacity, 0), 1), shadow: shadow, opacity: opacity)
        return GlassBody(record: record, lamps: room.lamps)
    }
}

internal struct GlassBody {
    internal let record: GlassRecord
    internal let lamps: Data

    internal func reach(rising dome: Float = 0) -> CGSize {
        let index = record.lens.strongest
        let steepest = max(index * index - 1, 0).squareRoot()
        return GlassEffect.reach((record.thickness + dome) * steepest + record.lift * Float(shader_widest_glass_exit) + 2 * record.frost)
    }
}
