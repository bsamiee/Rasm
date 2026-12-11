public import CoreGraphics
internal import Motion
internal import ShaderLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum OpticsEffect: InlineSurfaceEffect {
    public enum ChromaticMode: UInt32, Hashable, CaseIterable, Sendable {
        case radial = 0
        case directional = 1
    }

    case bokehDoF(
        circleOfConfusion: CGFloat = 10,
        blades: Int = 6,
        rotation: Angle = .zero,
        roundness: CGFloat = 0.15,
        obstruction: CGFloat = 0,
        squeeze: CGFloat = 1.0,
        fringe: CGFloat = 0.1,
        highlightBoost: CGFloat = 0.8,
    )
    case velocityMotionBlur(velocity: CGVector = CGVector(dx: 16, dy: 0), shutter: CGFloat = 0.5)
    case anisotropicKuwahara(radius: CGFloat = 5, sharpness: CGFloat = 8)
    case adaptiveSharpen(strength: CGFloat = 0.75, radius: CGFloat = 1.0)
    case nonLocalMeansDenoise(sigma: CGFloat = 0.14, stepPixels: CGFloat = 1.5)
    case diffractionPSF(radius: CGFloat = 18, blades: Int = 6, threshold: CGFloat = 0.75, intensity: CGFloat = 0.9, rotation: Angle = .degrees(15))
    case chromaticFringe(separation: CGFloat = 4, angle: Angle = .zero, mode: ChromaticMode = .radial)

    internal func inlinePass(in _: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let scale = Float(budget.sampleScale)
        return switch self {
            case .bokehDoF(let coc, let blades, let rotation, let roundness, let obstruction, let squeeze, let fringe, let highlightBoost):
                {
                    let effectiveCoC = Float(max(0, coc)) * scale
                    let uniforms = rasm_effect_uniforms.make(
                        params0: SIMD4(effectiveCoC, Float(min(max(fringe, -0.5), 0.5)), Float(max(0, highlightBoost)), 0),
                        params1: SIMD4(Float(min(max(blades, 3), 12)), Float(rotation.radians), Float(min(max(roundness, 0), 1)), Float(min(max(obstruction, 0), 0.85))),
                        params2: SIMD4(Float(min(max(squeeze, 0.5), 2.0)), 0, 0, 0),
                    )
                    return .layer(EffectShaderID.opticalBokehDoF.shader(uniforms), maxSampleOffset: CGSize(width: CGFloat(effectiveCoC), height: CGFloat(effectiveCoC)))
                }()
            case .velocityMotionBlur(let velocity, let shutter):
                {
                    let clampedShutter = min(max(shutter, 0.1), 2.0)
                    let interaction = context.interaction.velocity
                    let resolved = hypot(interaction.dx, interaction.dy) > 1 ? interaction : velocity
                    let vx = Float(resolved.dx) * scale
                    let vy = Float(resolved.dy) * scale
                    let uniforms = rasm_effect_uniforms.make(params0: SIMD4(vx, vy, Float(clampedShutter), 0))
                    let pad = CGSize(width: CGFloat(abs(vx) * Float(clampedShutter) * 0.5), height: CGFloat(abs(vy) * Float(clampedShutter) * 0.5))
                    return .layer(EffectShaderID.velocityMotionBlur.shader(uniforms), maxSampleOffset: pad)
                }()
            case .anisotropicKuwahara(let radius, let sharpness):
                EffectShaderID.anisotropicKuwahara.scaledPass(
                    scale: min(max(radius, 0), 12),
                    budget: budget,
                    p1: min(max(sharpness, 1), 16),
                )
            case .adaptiveSharpen(let strength, let radius):
                {
                    let r = Float(min(max(radius, 0.5), 3.0))
                    let uniforms = rasm_effect_uniforms.make(params0: SIMD4(Float(min(max(strength, 0), 2.0)) * scale, r, 0, 0))
                    return .layer(EffectShaderID.adaptiveSharpen.shader(uniforms), maxSampleOffset: CGSize(width: CGFloat(r), height: CGFloat(r)))
                }()
            case .nonLocalMeansDenoise(let sigma, let stepPixels):
                {
                    let step = Float(min(max(stepPixels, 0.5), 3.0))
                    let uniforms = rasm_effect_uniforms.make(params0: SIMD4(Float(max(0.02, sigma)), step, 0, 0))
                    return .layer(EffectShaderID.nonLocalMeansDenoise.shader(uniforms), maxSampleOffset: CGSize(width: CGFloat(step), height: CGFloat(step)))
                }()
            case .diffractionPSF(let radius, let blades, let threshold, let intensity, let rotation):
                {
                    let effective = Float(max(0, radius)) * scale
                    let uniforms = rasm_effect_uniforms.make(
                        params0: SIMD4(effective, Float(min(max(blades, 4), 8)), Float(min(max(threshold, 0.1), 1.5)), Float(max(0, intensity))),
                        params1: SIMD4(Float(rotation.radians), 0, 0, 0),
                    )
                    return .layer(EffectShaderID.diffractionPSF.shader(uniforms), maxSampleOffset: CGSize(width: CGFloat(effective), height: CGFloat(effective)))
                }()
            case .chromaticFringe(let separation, let angle, let mode):
                {
                    let effective = Float(separation) * scale
                    let uniforms = rasm_effect_uniforms.make(params0: SIMD4(effective, Float(angle.radians), 0, 0), mode: mode.rawValue)
                    let pad = abs(CGFloat(effective)) * 1.682
                    return .layer(EffectShaderID.chromaticFringe.shader(uniforms), maxSampleOffset: CGSize(width: pad, height: pad))
                }()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == OpticsEffect {
    public static func optics(_ effect: OpticsEffect) -> OpticsEffect { effect }
}
