public import CoreGraphics
internal import ShaderLayout
internal import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum FilmEffect: InlineSurfaceEffect {
    case grain(amount: CGFloat = 0.18, grainSize: CGFloat = 1.5, chromatic: CGFloat = 0.25, seed: UInt32 = 1, animated: Bool = true)
    case damage(gateWeave: CGFloat = 1.5, flicker: CGFloat = 0.1, scratches: CGFloat = 0.3, seed: UInt32 = 7)
    case crtRaster(curvature: CGFloat = 0.14, scanlineStrength: CGFloat = 0.35, maskStrength: CGFloat = 0.45, scanlineCount: CGFloat = 240)
    case vhsStatic(tracking: CGFloat = 1.0, chromaBleed: CGFloat = 5, snowAmount: CGFloat = 0.35, seed: UInt32 = 3)
    case blockGlitch(blockSize: CGFloat = 20, displacement: CGFloat = 18, density: CGFloat = 0.16, seed: UInt32 = 13)
    case jpegDegrade(quality: CGFloat = 0.25)

    public var requiresClock: Bool {
        switch self {
            case .grain(_, _, _, _, let animated): animated
            case .damage, .vhsStatic, .blockGlitch: true
            case .crtRaster, .jpegDegrade: false
        }
    }

    internal func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let scale = Float(budget.sampleScale)
        return switch self {
            case .grain(let amount, let grainSize, let chromatic, let seed, let animated):
                {
                    let uniforms = rasm_effect_uniforms.make(
                        params0: SIMD4(Float(min(max(amount, 0), 0.5)), Float(max(1, grainSize)), Float(min(max(chromatic, 0), 1)), 0),
                        seed: seed,
                        time: animated ? Float(context.time) : 0,
                    )
                    return .color(EffectShaderID.photographicFilmGrain.shader(uniforms))
                }()
            case .damage(let gateWeave, let flicker, let scratches, let seed):
                {
                    let weave = Float(max(0, gateWeave)) * scale
                    let uniforms = rasm_effect_uniforms.make(
                        params0: SIMD4(weave, Float(min(max(flicker, 0), 0.5)), Float(min(max(scratches, 0), 1)), 0),
                        seed: seed,
                        time: Float(context.time),
                    )
                    let pad = CGFloat(weave)
                    return .layer(EffectShaderID.filmDamageFlicker.shader(uniforms), maxSampleOffset: CGSize(width: pad, height: pad * 0.5))
                }()
            case .crtRaster(let curvature, let scanlineStrength, let maskStrength, let scanlineCount):
                {
                    let clampedCurve = min(max(curvature, 0), 0.5)
                    let uniforms = rasm_effect_uniforms.make(
                        params0: SIMD4(Float(clampedCurve), Float(min(max(scanlineStrength, 0), 1)), Float(min(max(maskStrength, 0), 1)), Float(max(60, scanlineCount)))
                    )
                    return .layer(EffectShaderID.crtRasterPhosphor.shader(uniforms), maxSampleOffset: CGSize(width: size.width * clampedCurve, height: size.height * clampedCurve))
                }()
            case .vhsStatic(let tracking, let chromaBleed, let snowAmount, let seed):
                {
                    let clampedTracking = max(0, tracking)
                    let bleed = Float(min(max(chromaBleed, 0), 16)) * scale
                    let uniforms = rasm_effect_uniforms.make(
                        params0: SIMD4(Float(clampedTracking), bleed, Float(min(max(snowAmount, 0), 1)), 0),
                        seed: seed,
                        time: Float(context.time),
                    )
                    let padX = CGFloat(Float(clampedTracking) * 21.0 + 0.4 + bleed)
                    return .layer(EffectShaderID.analogVHSStatic.shader(uniforms), maxSampleOffset: CGSize(width: padX, height: 0))
                }()
            case .blockGlitch(let blockSize, let displacement, let density, let seed):
                {
                    let shift = Float(abs(displacement)) * scale
                    let uniforms = rasm_effect_uniforms.make(
                        params0: SIMD4(Float(max(4, blockSize)), shift, Float(min(max(density, 0), 1)), 0),
                        seed: seed,
                        time: Float(context.time),
                    )
                    return .layer(EffectShaderID.digitalBlockGlitch.shader(uniforms), maxSampleOffset: CGSize(width: CGFloat(shift * 1.3), height: 0))
                }()
            case .jpegDegrade(let quality):
                {
                    let uniforms = rasm_effect_uniforms.make(params0: SIMD4(Float(min(max(quality, 0.05), 1.0)), 0, 0, 0))
                    return .layer(EffectShaderID.jpegCodecDegrade.shader(uniforms), maxSampleOffset: CGSize(width: 16, height: 16))
                }()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == FilmEffect {
    public static func film(_ effect: FilmEffect) -> FilmEffect { effect }
}
