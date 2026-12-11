internal import Appearance
public import CoreGraphics
internal import Motion
internal import ShaderLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum LiquidDynamicsEffect: InlineSurfaceEffect {
    case organicLiquidGlass(
        morphSmoothness: CGFloat = 24,
        dropletScale: CGFloat = 0.28,
        shadowFeather: CGFloat = 12,
        refractionPixels: CGFloat = 10,
        tint: Color? = nil,
        tintOpacity: CGFloat = 0.1,
    )
    case orbitingDrops(
        dropCount: Int = 3,
        dropRadius: CGFloat = 18,
        orbitRadius: CGFloat = 34,
        morphSmoothness: CGFloat = 14,
        rimColor: Color? = nil,
    )
    case volumetricJelly(
        thickness: CGFloat = 16,
        squash: CGFloat = 0.08,
        absorptionDensity: CGFloat = 0.08,
        tint: Color? = nil,
        tintOpacity: CGFloat = 0.25,
        specularColor: Color? = nil,
    )
    case waterCaustics(
        scale: CGFloat = 6,
        amplitude: CGFloat = 6,
        causticGain: CGFloat = 0.35,
        speed: CGFloat = 0.8,
        tint: Color? = nil,
    )

    public var requiresClock: Bool { true }

    public var degradesOnReduceTransparency: Bool {
        switch self {
            case .organicLiquidGlass, .orbitingDrops, .volumetricJelly: true
            case .waterCaustics: false
        }
    }

    internal func inlinePass(in _: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let scale = Float(budget.sampleScale)
        return switch self {
            case .organicLiquidGlass(let morphSmoothness, let dropletScale, let shadowFeather, let refractionPixels, let tint, let tintOpacity):
                {
                    let pointer = context.interaction.isActive ? context.interaction.normalizedLocation : .zero
                    let refract = Float(min(max(refractionPixels, 0), 24)) * scale
                    let uniforms = rasm_effect_uniforms.make(
                        primary: context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1)),
                        secondary: context.theme.shadow,
                        params0: SIMD4(Float(max(4, morphSmoothness)), Float(min(max(dropletScale, 0.12), 0.48)), Float(max(2, shadowFeather)), refract),
                        params1: SIMD4(Float(pointer.x), Float(pointer.y), 0, 0),
                        time: Float(context.time),
                    )
                    return .layer(EffectShaderID.organicLiquidGlass.shader(uniforms), maxSampleOffset: CGSize(width: CGFloat(refract), height: CGFloat(refract)))
                }()
            case .orbitingDrops(let dropCount, let dropRadius, let orbitRadius, let morphSmoothness, let rimColor):
                {
                    let clampedRadius = max(4, dropRadius)
                    let pad = clampedRadius * 0.55 * CGFloat(budget.sampleScale)
                    let uniforms = rasm_effect_uniforms.make(
                        primary: context.resolveColor(rimColor, fallback: \.border),
                        params0: SIMD4(Float(min(max(dropCount, 1), 6)), Float(clampedRadius), Float(max(0, orbitRadius)), Float(max(4, morphSmoothness))),
                        time: Float(context.time),
                    )
                    return .layer(EffectShaderID.orbitingRefractiveDrops.shader(uniforms), maxSampleOffset: CGSize(width: pad, height: pad))
                }()
            case .volumetricJelly(let thickness, let squash, let absorptionDensity, let tint, let tintOpacity, let specularColor):
                {
                    let effThickness = Float(min(max(thickness, 4), 48)) * scale
                    let uniforms = rasm_effect_uniforms.make(
                        primary: context.resolveColor(tint, fallback: \.accent, opacity: min(max(tintOpacity, 0), 1)),
                        secondary: context.resolveColor(specularColor, fallback: \.primaryInk),
                        params0: SIMD4(effThickness, Float(min(max(squash, -0.35), 0.35)), Float(min(max(absorptionDensity, 0.01), 0.25)), 0),
                        time: Float(context.time),
                    )
                    let pad = CGFloat(effThickness * 0.7)
                    return .layer(EffectShaderID.volumetricJellySDF.shader(uniforms), maxSampleOffset: CGSize(width: pad, height: pad))
                }()
            case .waterCaustics(let waveScale, let amplitude, let causticGain, let speed, let tint):
                {
                    let effectiveAmp = Float(min(max(amplitude, 0), 24)) * scale
                    let uniforms = rasm_effect_uniforms.make(
                        primary: context.resolveColor(tint, fallback: \.primaryInk),
                        params0: SIMD4(Float(max(1, waveScale)), effectiveAmp, Float(min(max(causticGain, 0), 2)), Float(speed)),
                        time: Float(context.time),
                    )
                    let pad = CGFloat(effectiveAmp) * 40.4
                    return .layer(EffectShaderID.waterCausticRefraction.shader(uniforms), maxSampleOffset: CGSize(width: pad, height: pad))
                }()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == LiquidDynamicsEffect {
    public static func liquid(_ effect: LiquidDynamicsEffect) -> LiquidDynamicsEffect { effect }
}
