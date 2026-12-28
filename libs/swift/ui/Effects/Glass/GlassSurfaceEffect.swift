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
    case panel = "glass_panel"
    case relief = "glass_relief"
    case fluted = "fluted_glass"

    var usage: Shader.UsageType { .layerEffect }
}

public enum GlassEffect: Sendable {
    public enum Refraction: Equatable, Sendable {
        case dome(bend: CGFloat = 0.12, height: CGFloat? = nil, glass: metal_lens_glass = metal_lens_glass(curve: dielectric_n_bk7.index, index: 0, spread: 2.5))
        case rim(pull: CGFloat = 60, depth: CGFloat = 20, glass: metal_lens_glass = metal_lens_glass(curve: dielectric_n_bk7.index, index: 0, spread: 0))
    }

    @MemberwiseInit(.public) public struct Transmission: Equatable, Sendable {
        public var transmittance: SIMD3<Float> = SIMD3(0.86, 0.90, 0.95)
        public var recess: Color = .black
        public var recessOpacity: Float = 1

        internal static let clear = Self(transmittance: SIMD3(repeating: 1), recessOpacity: 0)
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
            let optics: (glass: metal_lens_glass, thickness: Float, pull: Float?, dome: Float) =
                switch refraction {
                case .dome(let bend, let height, let glass): (glass.held, min(abs(Float(bend)) * halfLength, halfSide), nil, max(0, height.map { Float($0) } ?? (halfSide * abs(Float(bend)) * 4)))
                case .rim(let pull, let depth, let glass): (glass.held, min(Float(max(0, depth)), halfSide), Float(max(0, pull)), 0)
                }
            let lift = optics.glass.steepest > 0 ? min(optics.pull ?? 0, halfSide - optics.thickness / 2) / optics.glass.steepest : 0
            let body = lighting.glass(
                in: context, lens: optics.glass, reflectance: SIMD2(0, Float(max(0, specularStrength))), transmission: transmission, thickness: optics.thickness, lift: lift,
                frost: context.reduceTransparency ? 0 : Float(max(0, frost)), rim: Float(max(0, rimWidth)))
            let record = shader_glass_panel(
                glass: body.record, radii: cornerRadii ?? SIMD4(repeating: context.theme.cornerRadius), center: SIMD2(repeating: 0.5), bezel: SIMD2(optics.pull == nil ? 0 : optics.thickness, 0),
                dome: optics.dome, feather: Float(max(0, feather)), band: .zero, continuous: continuousCorners ? 1 : 0)
            return body.panel(record, in: context, tint: tint, tintOpacity, rim: rimColor, rimOpacity)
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
                let pyramid = try session.pyramid(of: shader_glass_panel.self, width: source.width, height: source.height, pixelFormat: format, levels: count, in: graph)
                try EffectLibrary.encode(BlurEffect.sourcePasses(source: source, origin: .zero, encoding: encoding, into: pyramid), into: &graph, label: "Effects.GlassFrost")
                return pyramid.texture
            }
        }
    }

    @MemberwiseInit(.public) public struct Lens: DrawnEffect {
        public var cornerRadius: CGFloat? = nil
        public var thickness: CGFloat = 14
        public var glass: metal_lens_glass = metal_lens_glass(curve: dielectric_n_bk7.index, index: 0, spread: 1.2)
        public var fresnelStrength: CGFloat = 0.65
        public var bandAngle: Angle = .degrees(35)
        public var bandWidth: CGFloat = 0.22
        public var tint: Color? = nil
        public var tintOpacity: CGFloat = 0.06
        public var rimColor: Color? = nil
        public var rimOpacity: CGFloat = 0.45
        public var continuousCorners: Bool = true
        public var domeHeight: CGFloat = 0
        public var lighting: MaterialLighting = MaterialLighting(roughness: 0.24)
        public var transmission: Transmission = Transmission()

        public var drivers: EffectDriver { .hover }
        public var authoredColors: Set<Color> { .stated(tint, rimColor, transmission.recess).union(lighting.glassLightColors) }
        public var degradesOnReduceTransparency: Bool { true }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let place = context.interaction.location()
            let shoulder = Float(max(0, min(size.width, size.height))) / 8
            let body = lighting.glass(
                in: context, lens: glass.held, reflectance: SIMD2(0, Float(max(0, fresnelStrength))), transmission: transmission, thickness: Float(max(0, thickness)),
                rim: 1.5 * Float(context.pixelLength))
            let record = shader_glass_panel(
                glass: body.record, radii: SIMD4(repeating: max(0, cornerRadius.map { Float($0) } ?? context.theme.cornerRadius)), center: SIMD2(Float(place.x), Float(place.y)),
                bezel: SIMD2(shoulder, 1), dome: Float(max(0, domeHeight)), feather: 0, band: SIMD2(Float(bandAngle.radians), Float(max(0.02, bandWidth))), continuous: continuousCorners ? 1 : 0)
            return body.panel(record, in: context, tint: tint, tintOpacity, rim: rimColor, rimOpacity)
        }
    }

    @MemberwiseInit(.public) public struct Bevel: DrawnEffect {
        public var cornerRadius: CGFloat = 18
        public var bevelWidth: CGFloat = 2.5
        public var bevelShare: CGFloat = 0
        public var keyStrength: CGFloat = 1.0 / 3
        public var fillStrength: CGFloat = 0.5
        public var tint: Color? = nil
        public var tintOpacity: CGFloat = 0.06
        public var highlightColor: Color? = nil
        public var lighting: MaterialLighting = MaterialLighting()
        public var shade: Color = .black

        public var authoredColors: Set<Color> { .stated(tint, highlightColor, shade).union(lighting.glassLightColors) }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let width = Float(max(context.pixelLength, bevelWidth))
            let strengths = [keyStrength, fillStrength]
            var lit = lighting
            lit.lights =
                zip(lighting.lights, strengths).map { light, strength in
                    MaterialLighting.Light(direction: light.direction, intensity: light.intensity * Float(max(0, strength)), color: light.color, angularRadius: light.angularRadius)
                } + lighting.lights.dropFirst(strengths.count)
            let body = lit.glass(
                in: context, lens: metal_lens_glass(curve: dielectric_n_bk7.index, index: 0, spread: 0), transmission: .init(transmittance: .one, recess: shade), thickness: width, rim: width)
            let record = shader_glass_panel(
                glass: body.record, radii: SIMD4(repeating: Float(max(0, cornerRadius))), center: SIMD2(repeating: 0.5), bezel: SIMD2(width, Float(min(max(bevelShare, 0), 1))), dome: 0, feather: 0,
                band: .zero, continuous: 1)
            return body.panel(record, in: context, tint: tint, tintOpacity, rim: highlightColor, keyStrength, fallback: \.primaryInk)
        }
    }

    @MemberwiseInit(.public) public struct Relief: DrawnEffect {
        public var depth: CGFloat = 4
        public var smoothness: CGFloat = 1.5
        public var glass: metal_lens_glass = metal_lens_glass(curve: dielectric_n_bk7.index, index: 1.5, spread: 0)
        public var roughness: Float = 0.33
        public var lightAngle: Angle = .degrees(-45)
        public var highlightColor: Color? = nil
        public var highlightOpacity: CGFloat = 0.4
        public var height: Coverage? = nil

        public var drivers: EffectDriver { height?.drivers ?? [] }
        public var authoredColors: Set<Color> { .stated(highlightColor) }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let lamp = MaterialLighting.Light(
                direction: SIMD3(Float(cos(lightAngle.radians)), Float(sin(lightAngle.radians)), 0.72), intensity: Float(max(highlightOpacity, 0)),
                color: EffectContext.color(inLinearDisplayP3: context.resolveColor(highlightColor, fallback: \.primaryInk)))
            let thickness = Float(max(depth, 0))
            let body = MaterialLighting(roughness: roughness, lights: [lamp]).glass(in: context, lens: glass.held, transmission: .clear, thickness: thickness, lift: thickness)
            let record = shader_glass_relief(
                field: (height ?? .whole).record(at: context.time), glass: body.record, smoothness: Float(max(smoothness, context.pixelLength)), from_alpha: height == nil ? 1 : 0)
            return body.draw(GlassFunction.relief, record, images: [height?.picture(in: size)?.image], reach: body.reach(minimum: record.smoothness))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == GlassEffect.Clear { public static var clearGlass: Self { Self() } }
extension SurfaceEffect where Self == GlassEffect.Lens { public static var liquidLens: Self { Self() } }
extension SurfaceEffect where Self == GlassEffect.Bevel { public static var enclosureBevel: Self { Self() } }
extension SurfaceEffect where Self == GlassEffect.Relief { public static var reliefSurface: Self { Self() } }

extension metal_lens_glass {
    internal var held: Self { Self(curve: curve, index: index.isFinite && index > 0 ? max(1, index) : 0, spread: spread.isFinite ? max(0, spread) : 0) }

    fileprivate var steepest: Float {
        let blue = curve.index(at: visible_light.shortest)
        let strongest = (index > 0 ? index : blue) + spread * (blue - curve.index(at: visible_light.longest))
        return max(strongest * strongest - 1, 0).squareRoot()
    }
}

extension metal_refractive_index {
    fileprivate func index(at wavelength: Float) -> Float {
        let squared = wavelength * wavelength
        let strengths = SIMD4(strengths.x, strengths.y, strengths.z, strengths.w)
        let resonances = SIMD4(resonances.x, resonances.y, resonances.z, resonances.w)
        return (1 + (strengths * squared / (squared - resonances)).sum()).squareRoot() + (cauchy.x + cauchy.y / squared) / squared
    }
}

internal func identical<Value: BitwiseCopyable>(_ left: Value, _ right: Value) -> Bool { withUnsafeBytes(of: left) { lhs in withUnsafeBytes(of: right) { rhs in unsafe lhs.elementsEqual(rhs) } } }

extension metal_lens_glass { public static func == (left: Self, right: Self) -> Bool { identical(left, right) } }

extension MaterialLighting {
    internal var glassLightColors: [Color] { lights.map(\.color) + [sky, horizon, strip] }

    internal func illumination(in context: EffectContext, reflectance: SIMD2<Float> = SIMD2(0, 1), overriding color: Color? = nil) -> (record: shader_illumination, lamps: Data) {
        let tint = color.map(context.resolveLinearSRGB)
        let lamps = lights.compactMap { light -> shader_finish_light? in
            switch light.bearing() {
            case let direction where direction.z > 0 && light.intensity.isFinite && light.intensity > 0:
                return tint.map { tint in shader_finish_light(direction: direction, color: SIMD4(tint.x, tint.y, tint.z, 0) * (light.intensity * tint.w)) } ?? light.record(in: context)
            default: return nil
            }
        }.prefix(Int(shader_most_lamps))
        let key = lamps.first?.direction ?? .zero
        let edge = SIMD2(key.x, key.y)
        let length = simd_length(edge)
        let record = shader_illumination(
            studio: studio(in: context), roughness: min(max(0.05, roughness), 1), lamps: UInt32(lamps.count), reflectance: pointwiseMax(reflectance, .zero),
            bearing: length > 0 ? edge / length : .zero, shade: 0.35)
        return (record, Data(elements: Array(lamps)))
    }

    internal func glass(
        in context: EffectContext, lens: metal_lens_glass, reflectance: SIMD2<Float> = SIMD2(0, 1), transmission: GlassEffect.Transmission, scattering: Float = 0, thickness: Float, lift: Float = 0,
        frost: Float = 0, rim: Float = 0, shadow: Float = 0, opacity: Float = 1, overriding color: Color? = nil
    ) -> GlassBody {
        let room = illumination(in: context, reflectance: reflectance, overriding: color)
        let clear = simd_clamp(transmission.transmittance, .zero, .one)
        let record = shader_glass(
            room: room.record, lens: lens, transmittance: .init(clear), scattering: scattering, thickness: thickness, lift: lift, frost: frost, rim: rim,
            recess: min(max(transmission.recessOpacity, 0), 1), shadow: shadow, opacity: opacity)
        return GlassBody(record: record, lamps: room.lamps, recess: record.recess > 0 ? context.resolveRGBA(transmission.recess) : .zero)
    }
}

internal struct GlassBody {
    internal let record: shader_glass
    internal let lamps: Data

    fileprivate let recess: SIMD4<Float>

    internal func reach(height: Float? = nil, minimum: Float = 0, spread: (Float) -> Float = { _ in 0 }) -> CGSize {
        let shift = (height ?? record.thickness) * record.lens.steepest + record.lift * Float(shader_widest_glass_exit)
        return .square(max(minimum, shift + max(record.frost, spread(shift))))
    }

    internal func draw(
        _ function: some EffectFunction, _ surface: some BitwiseCopyable, tint: SIMD4<Float> = .zero, rim: SIMD4<Float> = .zero, shadow: SIMD4<Float> = .zero, images: [Image?] = [],
        reach: CGSize? = nil
    ) -> EffectDraw { EffectDraw(function, surface, payload: lamps, colors: [tint, rim, recess, shadow], images: images, reach: reach ?? self.reach()) }

    fileprivate func panel(
        _ panel: shader_glass_panel, in context: EffectContext, tint: Color?, _ tintOpacity: CGFloat, rim: Color?, _ rimOpacity: CGFloat, fallback: KeyPath<ThemeUniforms, SIMD4<Float>> = \.border
    ) -> EffectDraw {
        draw(
            GlassFunction.panel, panel, tint: context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1)),
            rim: context.resolveColor(rim, fallback: fallback, opacity: min(max(rimOpacity, 0), 1)), reach: reach(height: record.thickness + panel.dome))
    }
}
