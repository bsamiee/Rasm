public import CoreGraphics
internal import EffectsLayout
internal import Interface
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

// --- [MODELS] --------------------------------------------------------------------------

public enum LiquidDynamicsEffect: DrawnEffect {
    case organicLiquidGlass(
        morphSmoothness: CGFloat = 24, dropletScale: CGFloat = 0.28, shadowFeather: CGFloat = 12, refractionPixels: CGFloat = 10, tint: Color? = nil, tintOpacity: CGFloat = 0.1,
        drift: CGVector = CGVector(dx: 1.4, dy: 1.1), travel: CGFloat = 0.35, footprint: CGFloat = 0.78, corner: CGFloat = 0.32, lighting: MaterialLighting = MaterialLighting(roughness: 0.26))
    case orbitingDrops(
        dropCount: Int = 3, dropRadius: CGFloat = 18, orbitRadius: CGFloat = 34, morphSmoothness: CGFloat = 14, rimColor: Color? = nil, spacingDrift: Double = 0.15, radiansPerSecond: Double = 0.9,
        density: Varying = 1, seed: UInt32 = 0, lighting: MaterialLighting = MaterialLighting(roughness: 0.20))
    case droplets(
        Scatter = Scatter(spacing: 0.065, size: 0.006, density: 0.27, evenness: 0.3, levels: 3, growth: 1, life: 6), depth: Float = 1.4, refractiveIndex: Float = 1.333, softness: Float = 0.15,
        rimWidth: Float = 1, rimColor: Color? = nil, lighting: MaterialLighting = MaterialLighting(roughness: 0.20))
    case volumetricJelly(
        thickness: CGFloat = 16, squash: CGFloat = 0.08, absorptionDensity: CGFloat = 0.0036, tint: Color? = nil, tintOpacity: CGFloat = 0.25, specularColor: Color? = nil, wavelength: CGFloat = 78.54,
        swell: CGFloat = 0.06, drift: CGVector = CGVector(dx: 3, dy: -2.4), edge: CGFloat = 2, footprint: CGFloat = 0.72, lighting: MaterialLighting = MaterialLighting(roughness: 0.28),
        material: OpticalMaterial = .crown, refractiveIndex: CGFloat? = nil, dispersion: CGFloat = 0)
    case waterCaustics(
        scale: CGFloat = 6, amplitude: CGFloat = 6, causticGain: CGFloat = 0.35, speed: CGFloat = 0.8, tint: Color? = nil, direction: Angle = .degrees(23),
        frequencyRatios: SIMD4<Float> = SIMD4(1, 1.4, 1.96, 2.744), seed: UInt32 = 1, turbulence: Float = 0.42, dispersion: Float = 0.055,
        directions: SIMD4<Double> = SIMD4(0, .pi * 0.43, .pi * 0.83, .pi * 1.48), weights: SIMD4<Float> = SIMD4(repeating: 1), rates: SIMD4<Double> = SIMD4(1, 1.27, 0.74, 1.52))

    public var authoredColors: Set<Color> {
        let colors: [Color?] =
            switch self {
            case .organicLiquidGlass(_, _, _, _, let tint, _, _, _, _, _, let lighting), .orbitingDrops(_, _, _, _, let tint, _, _, _, _, let lighting),
                .droplets(_, _, _, _, _, let tint, let lighting):
                [tint] + lighting.glassLightColors.map(Optional.some)
            case .volumetricJelly(_, _, _, let tint, _, let specular, _, _, _, _, _, let lighting, _, _, _): [tint] + (specular.map { [$0] } ?? lighting.glassLightColors).map(Optional.some)
            case .waterCaustics(_, _, _, _, let tint, _, _, _, _, _, _, _, _): [tint]
            }
        return Set(colors.compactMap(\.self))
    }

    public var drivers: EffectDriver {
        switch self {
        case .organicLiquidGlass(_, _, _, _, _, _, let drift, let travel, _, _, _): drift != .zero && travel != 0 ? [.clock, .hover] : .hover
        case .orbitingDrops(_, _, _, _, _, let drift, let rate, let density, _, _): (density.follows?.drivers ?? []).union(drift != 0 || rate != 0 ? .clock : [])
        case .droplets(let drops, _, _, _, _, _, _): drops.drivers
        case .volumetricJelly(_, _, _, _, _, _, _, let swell, let drift, _, _, _, _, _, _): swell != 0 && drift != .zero ? .clock : []
        case .waterCaustics(_, let amplitude, _, let speed, _, _, _, _, _, _, _, let weights, let rates): amplitude != 0 && speed != 0 && weights != .zero && rates != .zero ? .clock : []
        }
    }

    public var degradesOnReduceTransparency: Bool {
        switch self {
        case .organicLiquidGlass, .orbitingDrops, .droplets, .volumetricJelly: true
        case .waterCaustics: false
        }
    }

    public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let quality = Float(budget.sampleScale)
        let extent = SIMD2(Float(size.width), Float(size.height))
        let side = max(Float(context.pixelLength), min(extent.x, extent.y))
        func phase(_ rate: Double) -> Float { Float((context.time * rate).truncatingRemainder(dividingBy: 2 * .pi)) }
        switch self {
        case .organicLiquidGlass(let smoothness, let droplet, let shadow, let refraction, let tint, let tintOpacity, let drift, let travel, let footprint, let corner, let lighting):
            let location = context.interaction.normalizedLocation
            let center =
                context.interaction.isActive ? (SIMD2(Float(location.x), Float(location.y)) - 0.5) * extent : SIMD2(cos(phase(drift.dx)), sin(phase(drift.dy))) * (0.5 * side * Float(max(travel, 0)))
            let reflection = lighting.glassLighting(in: context)
            let record = OrganicGlassRecord(
                lighting: reflection.record, center: center, footprint: Float(min(max(footprint, 0), 1)), corner: Float(min(max(corner, 0), 1)), smoothness: Float(max(0, smoothness)),
                droplet: Float(max(droplet, 0)) * 0.5 * side, shadow: Float(max(0, shadow)), refraction: Float(max(refraction, 0)) * quality)
            let colors = [context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1)), context.theme.shadow]
            return EffectDraw(LiquidFunction.organicGlass, record, payload: reflection.lights, colors: colors, reach: GlassEffect.reach(record.refraction))
        case .orbitingDrops(let count, let radius, let orbit, let smoothness, let rimColor, let drift, let rate, let density, let seed, let lighting):
            let reflection = lighting.glassLighting(in: context)
            let record = LiquidDropsRecord(
                lighting: reflection.record, density: density.record(at: context.time), phase: SIMD2(phase(drift), phase(rate)), count: UInt32(min(max(count, 1), 32)), seed: seed,
                radius: min(Float(max(radius, 0)), side * 0.25), orbit: min(Float(max(orbit, 0)), side * 0.425), smoothness: Float(max(smoothness, 0)), refraction: quality)
            return EffectDraw(
                LiquidFunction.drops, record, payload: reflection.lights, colors: [context.resolveColor(rimColor, fallback: \.border)], images: [density.follows?.picture?.image],
                reach: GlassEffect.reach(max(record.radius * quality, record.radius + record.smoothness + Float(context.pixelLength))))
        case .droplets(let drops, let depth, let index, let softness, let rim, let tint, let lighting):
            let reflection = lighting.glassLighting(in: context)
            let record = GlassDropsRecord(
                drops: drops.record(at: context.time), lighting: reflection.record, depth: max(depth, 0) * quality, index: max(index, 1), softness: min(max(softness, 0), 1), rim: max(rim, 0))
            let scatter = record.drops.elements
            let radius = max(Float(context.pixelLength), scatter.size.value * exp2(max(scatter.growth, 0) * Float(scatter.levels)) * side)
            let siteReach = drops.needsLight ? (radius + (1 - scatter.evenness) * scatter.spacing * exp2(Float(scatter.levels - 1)) * side) * Float(2).squareRoot() : 0
            return EffectDraw(
                LiquidFunction.droplets, record, payload: reflection.lights, colors: [context.resolveColor(tint, fallback: \.border)], images: drops.pictures,
                reach: GlassEffect.reach(max(record.depth * radius, siteReach)))
        case .volumetricJelly(
            let thickness, let squash, let absorption, let tint, let tintOpacity, let specular, let wavelength, let swell, let drift, let edge, let footprint, let lighting, let material, let index,
            let dispersion):
            let reflection = lighting.glassLighting(in: context, overriding: specular)
            let record = JellyRecord(
                lighting: reflection.record, phase: SIMD2(phase(drift.dx), phase(drift.dy)), frequency: Float(2 * .pi / max(wavelength, 2 * context.pixelLength)), swell: Float(min(max(swell, 0), 1)),
                thickness: Float(max(thickness, 0)) * quality, squash: Float(min(max(squash, -0.95), 0.95)), absorption: Float(max(0, absorption)), edge: Float(max(edge, context.pixelLength)),
                footprint: Float(min(max(footprint, 0), 1)), index: GlassEffect.indexOverride(index), dispersion: Float(max(dispersion, 0)), material: material)
            let tint = context.resolveColor(tint, fallback: \.accent, opacity: min(max(tintOpacity, 0), 1))
            let reach = record.thickness * (1 + record.swell)
            return EffectDraw(LiquidFunction.jelly, record, payload: reflection.lights, colors: [tint], reach: GlassEffect.reach(reach))
        case .waterCaustics(let waveScale, let amplitude, let gain, let speed, let tint, let angle, let ratios, let seed, let turbulence, let dispersion, let directions, let weights, let rates):
            let distance = Float(max(amplitude, 0)) * quality
            let fundamental = Float(max(waveScale, 0)) * 2 / side
            let wave = simd_clamp(fundamental * ratios, .zero, SIMD4(repeating: Float(1 / context.pixelLength)))
            let angles = directions + angle.radians
            let across = SIMD4(Float(cos(angles.x)), Float(cos(angles.y)), Float(cos(angles.z)), Float(cos(angles.w))) * wave
            let down = SIMD4(Float(sin(angles.x)), Float(sin(angles.y)), Float(sin(angles.z)), Float(sin(angles.w))) * wave
            let zero = SIMD4<Float>.zero
            let energy = simd_max(weights, zero).replacing(with: zero, where: wave .<= zero)
            let total = energy.sum()
            let share = total > 0 ? energy / total : .zero
            let reach = distance * share / simd_max(wave, SIMD4(repeating: .leastNormalMagnitude))
            let rate = rates * Double(speed)
            let offset = Double(seed &* 0x9E37_79B9) * 0x1p-32
            let phases = SIMD4(phase(rate.x), phase(rate.y), phase(rate.z), phase(rate.w)) / .pi + Float(offset) * SIMD4(1, 1.37, 2.83, 5.51)
            let slope = Float.pi * simd_dot(wave * wave, reach)
            let contrast = Float(max(gain, 0))
            let focus = slope > 0 ? min(contrast / (1 + contrast) / slope, 1 + contrast) : 0
            let record = CausticsRecord(
                across: across, down: down, phase: phases, distance: reach, focusing: focus, turbulence: max(0, turbulence), dispersion: dispersion.isFinite ? dispersion : 0, seed: seed)
            return EffectDraw(LiquidFunction.caustics, record, colors: [context.resolveRGBA(tint ?? .white)], reach: GlassEffect.reach(distance))
        }
    }
}
