public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Interface
internal import simd
public import SwiftUI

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
        morphSmoothness: CGFloat = 24, dropletScale: CGFloat = 0.28, shadowFeather: CGFloat = 12, refractionPixels: CGFloat = 10,
        tint: Color? = nil, tintOpacity: CGFloat = 0.1, drift: CGVector = CGVector(dx: 1.4, dy: 1.1), travel: CGFloat = 0.35,
        footprint: CGFloat = 0.78, corner: CGFloat = 0.32, lighting: MaterialLighting = MaterialLighting(roughness: 0.26))
    case orbitingDrops(
        dropCount: Int = 3, dropRadius: CGFloat = 18, orbitRadius: CGFloat = 34, morphSmoothness: CGFloat = 14, rimColor: Color? = nil,
        spacingDrift: Double = 0.15, radiansPerSecond: Double = 0.9, density: Varying = 1, seed: UInt32 = 0, lighting: MaterialLighting = MaterialLighting(roughness: 0.20))
    case droplets(
        Scatter = Scatter(spacing: 0.065, size: 0.006, density: 0.27, evenness: 0.3, levels: 3, growth: 1, life: 6), depth: Float = 1.4, refractiveIndex: Float = 1.333,
        softness: Float = 0.15, rimWidth: Float = 1, rimColor: Color? = nil, lighting: MaterialLighting = MaterialLighting(roughness: 0.20))
    case volumetricJelly(
        thickness: CGFloat = 16, squash: CGFloat = 0.08, absorptionDensity: CGFloat = 0.08, tint: Color? = nil, tintOpacity: CGFloat = 0.25, specularColor: Color? = nil,
        wavelength: CGFloat = 78.54, swell: CGFloat = 0.06, drift: CGVector = CGVector(dx: 3, dy: -2.4), edge: CGFloat = 2, footprint: CGFloat = 0.72,
        lighting: MaterialLighting = MaterialLighting(roughness: 0.28))
    case waterCaustics(
        scale: CGFloat = 6, amplitude: CGFloat = 6, causticGain: CGFloat = 0.35, speed: CGFloat = 0.8, tint: Color? = nil,
        direction: Angle = .degrees(23), wavelengthRatio: CGFloat = 1.4, seed: UInt32 = 1)

    public var authoredColors: Set<Color> {
        let colors: [Color?] =
            switch self {
            case .organicLiquidGlass(_, _, _, _, let tint, _, _, _, _, _, let lighting), .orbitingDrops(_, _, _, _, let tint, _, _, _, _, let lighting):
                [tint, lighting.lights.first?.color]
            case .droplets(_, _, _, _, _, let tint, let lighting): [tint, lighting.lights.first?.color]
            case .volumetricJelly(_, _, _, let tint, _, let specular, _, _, _, _, _, let lighting):
                [tint, specular, lighting.lights.first?.color]
            case .waterCaustics(_, _, _, _, let tint, _, _, _): [tint]
            }
        return Set(colors.compactMap(\.self))
    }

    public var drivers: EffectDriver {
        switch self {
        case .organicLiquidGlass(_, _, _, _, _, _, let drift, let travel, _, _, _): drift != .zero && travel != 0 ? [.clock, .hover] : .hover
        case .orbitingDrops(_, _, _, _, _, let drift, let rate, let density, _, _):
            (density.follows?.drivers ?? []).union(drift != 0 || rate != 0 ? .clock : [])
        case .droplets(let drops, _, _, _, _, _, _): drops.drivers
        case .volumetricJelly(_, _, _, _, _, _, _, let swell, let drift, _, _, _): swell != 0 && drift != .zero ? .clock : []
        case .waterCaustics(_, let amplitude, _, let speed, _, _, _, _): amplitude != 0 && speed != 0 ? .clock : []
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
                context.interaction.isActive
                ? (SIMD2(Float(location.x), Float(location.y)) - 0.5) * extent
                : SIMD2(cos(phase(drift.dx)), sin(phase(drift.dy))) * (0.5 * side * Float(max(travel, 0)))
            let reflection = lighting.glassReflection(in: context)
            let record = OrganicGlassRecord(
                reflection: reflection.lobe, center: center, footprint: Float(min(max(footprint, 0), 1)), corner: Float(min(max(corner, 0), 1)), smoothness: Float(max(0, smoothness)),
                droplet: Float(max(droplet, 0)) * 0.5 * side, shadow: Float(max(0, shadow)), refraction: Float(max(refraction, 0)) * quality)
            let colors = [context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1)), context.theme.shadow, reflection.color]
            return EffectDraw(LiquidFunction.organicGlass, record, colors: colors, reach: GlassEffect.reach(record.refraction))
        case .orbitingDrops(let count, let radius, let orbit, let smoothness, let rimColor, let drift, let rate, let density, let seed, let lighting):
            let reflection = lighting.glassReflection(in: context)
            let record = LiquidDropsRecord(
                reflection: reflection.lobe, density: density.record(at: context.time), phase: SIMD2(phase(drift), phase(rate)), count: UInt32(min(max(count, 1), 32)), seed: seed,
                radius: min(Float(max(radius, 0)), side * 0.25), orbit: min(Float(max(orbit, 0)), side * 0.425), smoothness: Float(max(smoothness, 0)), refraction: quality)
            return EffectDraw(
                LiquidFunction.drops, record, colors: [context.resolveColor(rimColor, fallback: \.border), reflection.color], image: density.follows?.picture?.image,
                reach: GlassEffect.reach(max(record.radius * quality, record.radius + record.smoothness + Float(context.pixelLength))))
        case .droplets(let drops, let depth, let index, let softness, let rim, let tint, let lighting):
            let reflection = lighting.glassReflection(in: context)
            let record = GlassDropsRecord(
                drops: drops.record(at: context.time), reflection: reflection.lobe, depth: max(depth, 0) * quality, index: max(index, 1), softness: min(max(softness, 0), 1),
                rim: max(rim, 0))
            let scatter = record.drops.elements
            let radius = max(Float(context.pixelLength), scatter.size.value * exp2(max(scatter.growth, 0) * Float(scatter.levels)) * side)
            let siteReach = [drops.size, drops.density, drops.brightness].contains { $0.follows?.readsLayer == true }
                ? (radius + (1 - scatter.evenness) * scatter.spacing * exp2(Float(scatter.levels - 1)) * side) * Float(2).squareRoot() : 0
            return EffectDraw(
                LiquidFunction.droplets, record, colors: [context.resolveColor(tint, fallback: \.border), reflection.color], image: drops.picture,
                reach: GlassEffect.reach(max(record.depth * radius, siteReach)))
        case .volumetricJelly(
            let thickness, let squash, let absorption, let tint, let tintOpacity, let specular, let wavelength, let swell, let drift, let edge, let footprint, let lighting
        ):
            let reflection = lighting.glassReflection(in: context)
            let record = JellyRecord(
                reflection: reflection.lobe, phase: SIMD2(phase(drift.dx), phase(drift.dy)), frequency: Float(2 * .pi / max(wavelength, 2 * context.pixelLength)),
                swell: Float(min(max(swell, 0), 1)), thickness: Float(max(thickness, 0)) * quality, squash: Float(min(max(squash, -0.95), 0.95)), absorption: Float(max(0, absorption)),
                edge: Float(max(edge, context.pixelLength)), footprint: Float(min(max(footprint, 0), 1)))
            let colors = [context.resolveColor(tint, fallback: \.accent, opacity: min(max(tintOpacity, 0), 1)), specular.map(context.resolveRGBA) ?? reflection.color]
            return EffectDraw(LiquidFunction.jelly, record, colors: colors, reach: GlassEffect.reach(record.thickness + record.edge))
        case .waterCaustics(let waveScale, let amplitude, let gain, let speed, let tint, let angle, let ratio, let seed):
            let distance = Float(max(amplitude, 0)) * quality
            let fundamental = Float(max(waveScale, 0)) * 2 / side
            let ratios = SIMD4<Float>(1, Float(max(ratio, 1)), Float(pow(max(ratio, 1), 2)), Float(pow(max(ratio, 1), 3)))
            let wave = simd_min(fundamental * ratios, SIMD4(repeating: Float(0.66 / context.pixelLength)))
            let angles = SIMD4<Double>(0, .pi * 0.43, .pi * 0.83, .pi * 1.48) + angle.radians
            let across = SIMD4(Float(cos(angles.x)), Float(cos(angles.y)), Float(cos(angles.z)), Float(cos(angles.w))) * wave
            let down = SIMD4(Float(sin(angles.x)), Float(sin(angles.y)), Float(sin(angles.z)), Float(sin(angles.w))) * wave
            let energy = 1 / ratios
            let total = simd_dot(wave, energy)
            let scale = total > 0 ? distance / total : 0
            let reach = scale * energy
            let rate = Double(speed)
            let offset = Double(seed &* 0x9E37_79B9) * 0x1p-32
            let phases = SIMD4(phase(rate), phase(rate * 1.27), phase(rate * 0.74), phase(rate * 1.52)) / .pi
                + SIMD4(Float(offset), Float(1.37 * offset), Float(2.83 * offset), Float(5.51 * offset))
            let slope = Float.pi * simd_dot(wave * wave, reach)
            let contrast = Float(max(gain, 0))
            let focus = slope > 0 ? min(contrast / (1 + contrast) / slope, 1 + contrast) : 0
            let record = CausticsRecord(across: across, down: down, phase: phases, distance: reach, focusing: focus)
            return EffectDraw(LiquidFunction.caustics, record, colors: [context.resolveRGBA(tint ?? .white)], reach: GlassEffect.reach(distance))
        }
    }
}

extension Coverage {
    fileprivate var readsLayer: Bool {
        switch self {
        case .light: true
        case .inverse(let source): source.readsLayer
        case .constant, .linear, .roundedRectangle, .clouds, .clusters, .image: false
        }
    }
}
