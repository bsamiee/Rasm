public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Interface
internal import MemberwiseInit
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

public enum GlassEffect: Sendable {
    public enum Refraction: Equatable, Sendable {
        case dome(bend: CGFloat = 0.12, height: CGFloat? = nil, index: CGFloat? = nil, material: OpticalMaterial = .bk7, dispersion: CGFloat = 2.5)
        case rim(pull: CGFloat = 60, depth: CGFloat = 20)
    }

    @MemberwiseInit(.public) public struct Transmission: Equatable, Sendable {
        public var transmittance: SIMD3<Float> = SIMD3(0.86, 0.90, 0.95)
        public var recess: Color = .black
        public var recessOpacity: Float = 1

        fileprivate var record: SIMD4<Float> { SIMD4(simd_clamp(transmittance, .zero, SIMD3(repeating: 1)), min(max(recessOpacity, 0), 1)) }
    }

    @MemberwiseInit(.public) public struct Clear: DrawnEffect {
        public var cornerRadii: SIMD4<Float>? = nil
        public var continuousCorners: Bool = true
        public var tint: Color? = nil
        public var tintOpacity: CGFloat = 0.08
        public var rimColor: Color? = nil
        public var rimOpacity: CGFloat = 0.32
        public var rimWidth: CGFloat = 1.25
        public var feather: CGFloat = 1.5
        public var refraction: Refraction = .dome()
        public var frost: CGFloat = 0.8
        public var specularStrength: CGFloat = 0.42
        public var lighting: MaterialLighting = MaterialLighting(roughness: 0.24)
        public var transmission: Transmission = Transmission()

        public var authoredColors: Set<Color> { .stated(tint, rimColor, transmission.recess).union(lighting.glassLightColors) }
        public var degradesOnReduceTransparency: Bool { true }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let halfSide = Float(max(0, min(size.width, size.height))) / 2
            let halfLength = Float(max(0, max(size.width, size.height))) / 2
            let pixel = Float(context.pixelLength)
            let reflection = lighting.glassLighting(in: context)
            let optics: (material: OpticalMaterial, index: Float, bend: Float, dispersion: Float, dome: Float, pull: Float, depth: Float) =
                switch refraction {
                case .dome(let bend, let height, let index, let material, let dispersion):
                    (material, Self.indexOverride(index), Float(bend), Float(dispersion), max(0, height.map { Float($0) } ?? (halfSide * abs(Float(bend)) * 4)), 0, 0)
                case .rim(let pull, let depth): (.bk7, 0, 0, 0, 0, Float(max(0, pull)), Float(max(0, depth)))
                }
            let record = ClearGlassRecord(
                radii: cornerRadii ?? SIMD4(repeating: context.theme.cornerRadius), lighting: reflection.record, transmission: transmission.record, material: optics.material,
                continuous: continuousCorners ? 1 : 0, feather: max(pixel, Float(feather)), bend: optics.bend, dispersion: optics.dispersion,
                frost: context.reduceTransparency ? 0 : Float(max(0, frost)), rim: Float(max(0, rimWidth)), index: optics.index, specular: Float(max(0, specularStrength)), dome: optics.dome,
                rimPull: optics.pull, rimDepth: optics.depth)
            let bent = min(max(abs(record.bend) * halfLength, record.rimPull), halfSide) + abs(record.dispersion)
            let reach = bent + (record.frost > 0 ? 0.75 * record.frost + 0.5 * pixel : 0)
            let colors = context.glassColors(tint: tint, tintOpacity, rim: rimColor, rimOpacity) + [context.resolveRGBA(transmission.recess)]
            return EffectDraw(GlassFunction.clear, record, payload: reflection.lights, colors: colors, reach: .square(reach))
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let radius = context.reduceTransparency ? 0 : max(0, frost) / context.pixelLength
            let backdrop: (any MTLTexture)? =
                switch image {
                case let image?: image
                case nil: try frosted(source, radius: radius, context: context, session: session, into: &graph)
                }
            try draw(in: context.size(of: destination), context: context, budget: budget).encode(source: source, destination: destination, context: context, into: &graph, image: backdrop)
        }

        private func frosted(_ source: any MTLTexture, radius: CGFloat, context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> (any MTLTexture)?
        {
            let available = MipPyramid.levelCount(width: source.width, height: source.height)
            let count = 1 + Int(min(CGFloat(available - 1), ceil(log2(max(1, radius)))))
            switch count {
            case ...1: return nil
            default:
                let encoding = context.destination.stored(in: source.pixelFormat).displayEncoding
                let format = source.pixelFormat.blurIntermediate(on: session.device)
                let pyramid = try session.pyramid(of: ClearGlassRecord.self, width: source.width, height: source.height, pixelFormat: format, levels: count, in: graph)
                try EffectLibrary.encode(BlurEffect.sourcePasses(source: source, origin: .zero, encoding: encoding, into: pyramid), into: &graph, label: "Effects.GlassFrost")
                return pyramid.texture
            }
        }
    }

    @MemberwiseInit(.public) public struct Lens: DrawnEffect {
        public var cornerRadius: CGFloat? = nil
        public var thickness: CGFloat = 14
        public var refractiveIndex: CGFloat? = nil
        public var dispersion: CGFloat = 1.2
        public var fresnelStrength: CGFloat = 0.65
        public var bandAngle: Angle = .degrees(35)
        public var bandWidth: CGFloat = 0.22
        public var tint: Color? = nil
        public var tintOpacity: CGFloat = 0.06
        public var rimColor: Color? = nil
        public var rimOpacity: CGFloat = 0.45
        public var continuousCorners: Bool = true
        public var material: OpticalMaterial = .bk7
        public var domeHeight: CGFloat = 0
        public var lighting: MaterialLighting = MaterialLighting(roughness: 0.24)
        public var transmission: Transmission = Transmission()

        public var drivers: EffectDriver { .hover }
        public var authoredColors: Set<Color> { .stated(tint, rimColor, transmission.recess).union(lighting.glassLightColors) }
        public var degradesOnReduceTransparency: Bool { true }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let place = context.interaction.location()
            let reflection = lighting.glassLighting(in: context)
            let record = LiquidLensRecord(
                lighting: reflection.record, transmission: transmission.record, center: SIMD2(Float(place.x), Float(place.y)), band: SIMD2(Float(bandAngle.radians), Float(max(0.02, bandWidth))),
                material: material, continuous: continuousCorners ? 1 : 0, radius: max(0, cornerRadius.map { Float($0) } ?? context.theme.cornerRadius), thickness: Float(max(0, thickness)),
                index: Self.indexOverride(refractiveIndex), dispersion: Float(max(0, dispersion)), fresnel: Float(max(0, fresnelStrength)), dome: Float(max(0, domeHeight)))
            let colors = context.glassColors(tint: tint, tintOpacity, rim: rimColor, rimOpacity) + [context.resolveRGBA(transmission.recess)]
            return EffectDraw(GlassFunction.lens, record, payload: reflection.lights, colors: colors, reach: .square(record.thickness + record.dome))
        }
    }

    @MemberwiseInit(.public) public struct Bevel: DrawnEffect {
        public var cornerRadius: CGFloat = 18
        public var bevelWidth: CGFloat = 2.5
        public var keyStrength: CGFloat = 1.0 / 3
        public var fillStrength: CGFloat = 0.5
        public var tint: Color? = nil
        public var tintOpacity: CGFloat = 0.06
        public var highlightColor: Color? = nil
        public var lighting: MaterialLighting = MaterialLighting()
        public var shade: Color = .black

        public var authoredColors: Set<Color> { .stated(tint, highlightColor, shade).union(lighting.lights.prefix(2).map(\.color)) }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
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
                width: Float(max(context.pixelLength, bevelWidth)))
            let colors = [
                context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1)), context.resolveColor(highlightColor, fallback: \.primaryInk), context.resolveRGBA(shade),
                key.color, fill.color
            ]
            return EffectDraw(GlassFunction.bevel, record, colors: colors)
        }
    }

    @MemberwiseInit(.public) public struct Relief: DrawnEffect {
        public var depth: CGFloat = 4
        public var smoothness: CGFloat = 1.5
        public var lightAngle: Angle = .degrees(-45)
        public var highlightColor: Color? = nil
        public var highlightOpacity: CGFloat = 0.4
        public var refractiveIndex: CGFloat = 1.5
        public var dispersion: CGFloat = 0
        public var height: Coverage? = nil

        public var drivers: EffectDriver { height?.drivers ?? [] }
        public var authoredColors: Set<Color> { .stated(highlightColor) }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = GlassReliefRecord(
                field: (height ?? .whole).record(at: context.time), depth: Float(max(depth, 0)), smoothness: Float(max(smoothness, context.pixelLength)), bearing: Float(lightAngle.radians),
                index: Float(max(refractiveIndex, 1)), dispersion: Float(max(dispersion, 0)), fromAlpha: height == nil ? 1 : 0)
            let ink = context.resolveColor(highlightColor, fallback: \.primaryInk, opacity: min(max(highlightOpacity, 0), 1))
            return EffectDraw(GlassFunction.relief, record, colors: [ink], images: [height?.picture(in: size)?.image], reach: .square(max(record.depth, record.smoothness)))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == GlassEffect.Clear { public static var clearGlass: Self { Self() } }
extension SurfaceEffect where Self == GlassEffect.Lens { public static var liquidLens: Self { Self() } }
extension SurfaceEffect where Self == GlassEffect.Bevel { public static var enclosureBevel: Self { Self() } }
extension SurfaceEffect where Self == GlassEffect.Relief { public static var reliefSurface: Self { Self() } }

extension DrawnEffect { internal static func indexOverride(_ value: CGFloat?) -> Float { value.map { Float($0) }.flatMap { $0.isFinite ? max(1, $0) : nil } ?? 0 } }

extension EffectContext {
    fileprivate func glassColors(tint: Color?, _ tintOpacity: CGFloat, rim: Color?, _ rimOpacity: CGFloat) -> [SIMD4<Float>] {
        [resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1)), resolveColor(rim, fallback: \.border, opacity: min(max(rimOpacity, 0), 1))]
    }
}

extension MaterialLighting {
    internal var glassLightColors: [Color] { lights.map(\.color) }

    internal func glassLighting(in context: EffectContext, overriding color: Color? = nil) -> (record: GlassLightingRecord, lights: Data) {
        let tint = color.map(context.resolveLinearSRGB)
        let emitters = lights.compactMap { light -> FinishLightRecord? in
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
