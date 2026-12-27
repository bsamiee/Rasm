public import CoreGraphics
internal import EffectsLayout
internal import Interface
internal import MemberwiseInit
internal import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum LiquidFunction: String, EffectFunction {
    case organicGlass = "organic_glass"
    case drops = "liquid_drops"
    case droplets = "glass_drops"
    case jelly
    case caustics

    var usage: Shader.UsageType { .layerEffect }
}

public enum LiquidDynamicsEffect: Sendable {
    @MemberwiseInit(.public) public struct OrganicGlass: DrawnEffect {
        public var morphSmoothness: CGFloat = 24
        public var dropletScale: CGFloat = 0.28
        public var shadowFeather: CGFloat = 12
        public var refractionPixels: CGFloat = 10
        public var glass: metal_lens_glass = metal_lens_glass(curve: dielectric_n_bk7.index, index: 1.42, spread: 0)
        public var tint: Color? = nil
        public var tintOpacity: CGFloat = 0.1
        public var drift: CGVector = CGVector(dx: 1.4, dy: 1.1)
        public var travel: CGFloat = 0.35
        public var footprint: CGFloat = 0.78
        public var corner: CGFloat = 0.32
        public var lighting: MaterialLighting = MaterialLighting(roughness: 0.26)

        public var drivers: EffectDriver { drift != .zero && travel != 0 ? [.clock, .hover] : .hover }
        public var authoredColors: Set<Color> { .stated(tint).union(lighting.glassLightColors) }
        public var degradesOnReduceTransparency: Bool { true }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let extent = SIMD2(Float(size.width), Float(size.height))
            let side = max(Float(context.pixelLength), min(extent.x, extent.y))
            let place = context.interaction.location()
            let turn = SIMD2(cos(context.phase(drift.dx)), sin(context.phase(drift.dy)))
            let orbit: SIMD2<Float> = turn * (0.5 * side * Float(max(travel, 0)))
            let pointed: SIMD2<Float> = (SIMD2(Float(place.x), Float(place.y)) - 0.5) * extent
            let depth = Float(max(refractionPixels, 0))
            let body = lighting.glass(in: context, lens: glass.held, reflectance: SIMD2(0.2, 0.8), transmission: .clear, thickness: depth, lift: depth, shadow: Float(max(0, shadowFeather)))
            let record = EffectsLayout.shader_organic_glass(
                glass: body.record, center: orbit * Float(1 - context.interaction.presence) + pointed, footprint: Float(min(max(footprint, 0), 1)), corner: Float(min(max(corner, 0), 1)),
                smoothness: Float(max(0, morphSmoothness)), droplet: Float(max(dropletScale, 0)) * 0.5 * side)
            let colors = [context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1)), .zero, .zero, context.theme.shadow]
            return EffectDraw(LiquidFunction.organicGlass, record, payload: body.lamps, colors: colors, reach: body.reach())
        }
    }

    @MemberwiseInit(.public) public struct OrbitingDrops: DrawnEffect {
        public var dropCount: Int = 3
        public var dropRadius: CGFloat = 18
        public var orbitRadius: CGFloat = 34
        public var morphSmoothness: CGFloat = 14
        public var rimColor: Color? = nil
        public var spacingDrift: Double = 0.15
        public var radiansPerSecond: Double = 0.9
        public var density: Varying = 1
        public var glass: metal_lens_glass = metal_lens_glass(curve: dielectric_water.index, index: 0, spread: 0)
        public var seed: UInt32 = 0
        public var lighting: MaterialLighting = MaterialLighting(roughness: 0.20)

        public var drivers: EffectDriver { (density.follows?.drivers ?? []).union(spacingDrift != 0 || radiansPerSecond != 0 ? .clock : []) }
        public var authoredColors: Set<Color> { .stated(rimColor).union(lighting.glassLightColors) }
        public var degradesOnReduceTransparency: Bool { true }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let pixel = Float(context.pixelLength)
            let side = max(pixel, Float(min(size.width, size.height)))
            let radius = min(Float(max(dropRadius, 0)), side * 0.25)
            let body = lighting.glass(in: context, lens: glass.held, transmission: .clear, thickness: radius, rim: pixel)
            let record = shader_liquid_drops(
                density: density.record(at: context.time), glass: body.record, phase: SIMD2(context.phase(spacingDrift), context.phase(radiansPerSecond)),
                count: UInt32(min(max(dropCount, 1), Int(shader_most_glass_drops))), seed: seed, radius: radius, orbit: min(Float(max(orbitRadius, 0)), side * 0.425),
                smoothness: Float(max(morphSmoothness, 0)))
            let bent = body.reach()
            let site = CGFloat(record.radius + record.smoothness + pixel)
            return EffectDraw(
                LiquidFunction.drops, record, payload: body.lamps, colors: [.zero, context.resolveColor(rimColor, fallback: \.border)], images: [density.follows?.picture(in: size)?.image],
                reach: CGSize(width: max(bent.width, site), height: max(bent.height, site)))
        }
    }

    @MemberwiseInit(.public) public struct Droplets: DrawnEffect {
        public var drops: Scatter = Scatter(spacing: 0.065, size: 0.006, density: 0.27, evenness: 0.3, levels: 3, growth: 1, life: 6)
        public var depth: Float = 1.4
        public var glass: metal_lens_glass = metal_lens_glass(curve: dielectric_water.index, index: 1.333, spread: 0)
        public var softness: Float = 0.15
        public var rimWidth: Float = 1
        public var rimColor: Color? = nil
        public var lighting: MaterialLighting = MaterialLighting(roughness: 0.20)

        public var drivers: EffectDriver { drops.drivers }
        public var authoredColors: Set<Color> { .stated(rimColor).union(lighting.glassLightColors) }
        public var degradesOnReduceTransparency: Bool { true }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let pixel = Float(context.pixelLength)
            let side = max(pixel, Float(min(size.width, size.height)))
            let population = drops.record(at: context.time)
            let scatter = population.elements
            let radius = max(pixel, scatter.size.value * scatter.size_spread.most * side)
            let deep = max(depth, 0)
            let body = lighting.glass(in: context, lens: glass.held, transmission: .clear, thickness: deep, lift: deep * scatter.size.value * side, rim: max(rimWidth, 0) * pixel)
            let record = shader_glass_drops(drops: population, glass: body.record, softness: min(max(softness, 0), 1))
            let spread: Float = (1 - scatter.evenness) * scatter.spacing * exp2(Float(scatter.levels) - 1) * side
            let siteReach = drops.needsLight ? (radius + spread) * Float(2).squareRoot() : 0
            return EffectDraw(
                LiquidFunction.droplets, record, payload: body.lamps, colors: [.zero, context.resolveColor(rimColor, fallback: \.border)], images: drops.pictures(in: size),
                reach: .square(max(deep * (radius + 4 * scatter.size.value * side), siteReach)))
        }
    }

    @MemberwiseInit(.public) public struct Jelly: DrawnEffect {
        public var thickness: CGFloat = 16
        public var squash: CGFloat = 0.08
        public var absorptionDensity: CGFloat = 0.0036
        public var tint: Color? = nil
        public var tintOpacity: CGFloat = 0.25
        public var specularColor: Color? = nil
        public var wavelength: CGFloat = 78.54
        public var swell: CGFloat = 0.06
        public var drift: CGVector = CGVector(dx: 3, dy: -2.4)
        public var edge: CGFloat = 2
        public var footprint: CGFloat = 0.72
        public var shadowOpacity: CGFloat = 0.22
        public var lighting: MaterialLighting = MaterialLighting(roughness: 0.28)
        public var glass: metal_lens_glass = metal_lens_glass(curve: dielectric_soda_lime_clear.index, index: 0, spread: 0)

        public var drivers: EffectDriver { swell != 0 && drift != .zero ? .clock : [] }
        public var authoredColors: Set<Color> { .stated(tint, specularColor).union(specularColor == nil ? lighting.glassLightColors : []) }
        public var degradesOnReduceTransparency: Bool { true }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let frequency: CGFloat = 2 * .pi / max(wavelength, 2 * context.pixelLength)
            let ink = EffectContext.convertLinearDisplayP3(context.resolveColor(tint, fallback: \.accent, opacity: min(max(tintOpacity, 0), 1)), to: .extendedLinearSRGB)
            let depth = Float(max(thickness, 0))
            let density = Float(max(0, absorptionDensity)) * ink.w
            let kept = simd_clamp(SIMD3(ink.x, ink.y, ink.z), .zero, .one)
            let clear = simd.exp((kept - 1) * density * depth)
            let edge = Float(max(edge, context.pixelLength))
            let body = lighting.glass(
                in: context, lens: glass.held, transmission: GlassEffect.Transmission(transmittance: clear, recessOpacity: 0), scattering: density, thickness: depth,
                shadow: max(1.4 * edge, 6 * Float(context.pixelLength)), overriding: specularColor)
            let record = EffectsLayout.shader_jelly(
                glass: body.record, phase: SIMD2(context.phase(drift.dx), context.phase(drift.dy)), frequency: Float(frequency), swell: Float(min(max(swell, 0), 1)),
                squash: Float(min(max(squash, -0.95), 0.95)), edge: edge, footprint: Float(min(max(footprint, 0), 1)))
            return EffectDraw(
                LiquidFunction.jelly, record, payload: body.lamps, colors: [.zero, .zero, .zero, SIMD4(0, 0, 0, Float(min(max(shadowOpacity, 0), 1)))], reach: body.reach(rising: depth * record.swell))
        }
    }

    @MemberwiseInit(.public) public struct Caustics: DrawnEffect {
        public var scale: CGFloat = 6
        public var amplitude: CGFloat = 6
        public var causticGain: CGFloat = 0.35
        public var speed: CGFloat = 0.8
        public var tint: Color? = nil
        public var direction: Angle = .degrees(23)
        public var frequencyRatios: SIMD4<Float> = SIMD4(1, 1.4, 1.96, 2.744)
        public var seed: UInt32 = 1
        public var turbulence: Float = 0.42
        public var dispersion: Float = 0.055
        public var directions: SIMD4<Double> = SIMD4(0, 0.43 * .pi, 0.83 * .pi, 1.48 * .pi)
        public var weights: SIMD4<Float> = SIMD4(repeating: 1)
        public var rates: SIMD4<Double> = SIMD4(1, 1.27, 0.74, 1.52)

        public var drivers: EffectDriver { amplitude != 0 && speed != 0 && weights != .zero && rates != .zero ? .clock : [] }
        public var authoredColors: Set<Color> { .stated(tint) }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let side = max(Float(context.pixelLength), Float(min(size.width, size.height)))
            let distance = Float(max(amplitude, 0))
            let fundamental = Float(max(scale, 0)) * 2 / side
            let wave = simd_clamp(fundamental * frequencyRatios, .zero, SIMD4(repeating: Float(1 / context.pixelLength)))
            let angles = directions + direction.radians
            let across = SIMD4(Float(cos(angles.x)), Float(cos(angles.y)), Float(cos(angles.z)), Float(cos(angles.w))) * wave
            let down = SIMD4(Float(sin(angles.x)), Float(sin(angles.y)), Float(sin(angles.z)), Float(sin(angles.w))) * wave
            let zero = SIMD4<Float>.zero
            let energy = simd_max(weights, zero).replacing(with: zero, where: wave .<= zero)
            let total = energy.sum()
            let share = total > 0 ? energy / total : .zero
            let reach = distance * share / simd_max(wave, SIMD4(repeating: .leastNormalMagnitude))
            let rate = rates * Double(speed)
            let offset = Double(seed &* 0x9E37_79B9) * 0x1p-32
            let turns = SIMD4(context.phase(rate.x), context.phase(rate.y), context.phase(rate.z), context.phase(rate.w)) / .pi
            let slope = Float.pi * simd_dot(wave * wave, reach)
            let contrast = Float(max(causticGain, 0))
            let focus = slope > 0 ? min(contrast / (1 + contrast) / slope, 1 + contrast) : 0
            let record = EffectsLayout.shader_caustics(
                across: across, down: down, phase: turns + Float(offset) * SIMD4(1, 1.37, 2.83, 5.51), distance: reach, focusing: focus, turbulence: max(0, turbulence),
                dispersion: dispersion.isFinite ? dispersion : 0, seed: seed)
            return EffectDraw(LiquidFunction.caustics, record, colors: [context.resolveRGBA(tint ?? .white)], reach: .square(distance))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == LiquidDynamicsEffect.OrganicGlass { public static var organicLiquidGlass: Self { Self() } }
extension SurfaceEffect where Self == LiquidDynamicsEffect.OrbitingDrops { public static var orbitingDrops: Self { Self() } }
extension SurfaceEffect where Self == LiquidDynamicsEffect.Droplets { public static var droplets: Self { Self() } }
extension SurfaceEffect where Self == LiquidDynamicsEffect.Jelly { public static var volumetricJelly: Self { Self() } }
extension SurfaceEffect where Self == LiquidDynamicsEffect.Caustics { public static var waterCaustics: Self { Self() } }

extension EffectContext { fileprivate func phase(_ radiansPerSecond: Double) -> Float { Float((time * radiansPerSecond).truncatingRemainder(dividingBy: 2 * .pi)) } }
