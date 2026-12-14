public import CoreGraphics
internal import EffectsLayout
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum LiquidFunction: String, EffectFunction {
    case organicGlass = "organic_glass"
    case drops = "liquid_drops"
    case jelly
    case caustics

    var usage: Shader.UsageType { .layerEffect }
}

// --- [MODELS] --------------------------------------------------------------------------

public enum LiquidDynamicsEffect: DrawnEffect {
    case organicLiquidGlass(morphSmoothness: CGFloat = 24, dropletScale: CGFloat = 0.28, shadowFeather: CGFloat = 12, refractionPixels: CGFloat = 10, tint: Color? = nil, tintOpacity: CGFloat = 0.1)
    case orbitingDrops(dropCount: Int = 3, dropRadius: CGFloat = 18, orbitRadius: CGFloat = 34, morphSmoothness: CGFloat = 14, rimColor: Color? = nil)
    case volumetricJelly(thickness: CGFloat = 16, squash: CGFloat = 0.08, absorptionDensity: CGFloat = 0.08, tint: Color? = nil, tintOpacity: CGFloat = 0.25, specularColor: Color? = nil)
    case waterCaustics(scale: CGFloat = 6, amplitude: CGFloat = 6, causticGain: CGFloat = 0.35, speed: CGFloat = 0.8, tint: Color? = nil)

    public var authoredColors: Set<Color> {
        let colors: [Color?] =
            switch self {
            case .organicLiquidGlass(_, _, _, _, let tint, _), .orbitingDrops(_, _, _, _, let tint), .waterCaustics(_, _, _, _, let tint): [tint]
            case .volumetricJelly(_, _, _, let tint, _, let specular): [tint, specular]
            }
        return Set(colors.compactMap(\.self))
    }

    public var drivers: EffectDriver {
        switch self {
        case .organicLiquidGlass: [.clock, .hover]
        case .orbitingDrops, .volumetricJelly, .waterCaustics: .clock
        }
    }

    public var degradesOnReduceTransparency: Bool {
        switch self {
        case .organicLiquidGlass, .orbitingDrops, .volumetricJelly: true
        case .waterCaustics: false
        }
    }

    public func draw(in _: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let scale = Float(budget.sampleScale)
        let time = Float(context.time)
        switch self {
        case .organicLiquidGlass(let smoothness, let droplet, let shadow, let refraction, let tint, let tintOpacity):
            let pointer = context.interaction.normalizedLocation
            let record = OrganicGlassRecord(
                pointer: SIMD2(Float(pointer.x), Float(pointer.y)), pointed: context.interaction.isActive ? 1 : 0, time: time, smoothness: Float(max(8, smoothness)),
                droplet: Float(min(max(droplet, 0.12), 0.48)), shadow: Float(max(4, shadow)), refraction: Float(min(max(refraction, 0), 24)) * scale)
            let colors = [context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1)), context.theme.shadow]
            return EffectDraw(LiquidFunction.organicGlass, record, colors: colors, reach: Self.square(record.refraction))
        case .orbitingDrops(let count, let radius, let orbit, let smoothness, let rimColor):
            let record = LiquidDropsRecord(
                count: UInt32(min(max(count, 1), 6)), time: time, radius: Float(max(4, radius)), orbit: Float(max(0, orbit)), smoothness: Float(max(6, smoothness)), refraction: scale)
            return EffectDraw(LiquidFunction.drops, record, colors: [context.resolveColor(rimColor, fallback: \.border)], reach: Self.square(record.radius * 0.55 * scale))
        case .volumetricJelly(let thickness, let squash, let absorption, let tint, let tintOpacity, let specular):
            let record = JellyRecord(
                time: time, thickness: max(Float(min(max(thickness, 4), 48)) * scale, 4), squash: Float(min(max(squash, -0.35), 0.35)), absorption: Float(min(max(absorption, 0.01), 0.25)))
            let colors = [context.resolveColor(tint, fallback: \.accent, opacity: min(max(tintOpacity, 0), 1)), context.resolveColor(specular, fallback: \.primaryInk)]
            return EffectDraw(LiquidFunction.jelly, record, colors: colors, reach: Self.square(record.thickness * 0.7))
        case .waterCaustics(let waveScale, let amplitude, let gain, let speed, let tint):
            let record = CausticsRecord(drift: time * Float(speed), scale: Float(max(1, waveScale)), amplitude: Float(min(max(amplitude, 0), 24)) * scale, gain: Float(min(max(gain, 0), 2)))
            return EffectDraw(LiquidFunction.caustics, record, colors: [context.resolveColor(tint, fallback: \.primaryInk)], reach: Self.square(record.amplitude * 40.4))
        }
    }

    private static func square(_ side: Float) -> CGSize { CGSize(width: CGFloat(side), height: CGFloat(side)) }
}
