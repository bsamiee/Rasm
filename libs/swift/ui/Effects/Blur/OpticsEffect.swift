public import CoreGraphics
internal import Interface
public import SwiftUI
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

public enum OpticsEffect: InlineSurfaceEffect {
    public enum ChromaticMode: UInt32, CaseIterable, Sendable {
        case radial
        case directional
    }

    public enum Velocity: Equatable, Sendable {
        case authored(CGVector)
        case drag
    }

    case bokehDoF(
        circleOfConfusion: CGFloat = 10, blades: Int = 6, rotation: Angle = .zero, roundness: CGFloat = 0.15, obstruction: CGFloat = 0, squeeze: CGFloat = 1, fringe: CGFloat = 0.1,
        highlightBoost: CGFloat = 0.8)
    case velocityMotionBlur(source: Velocity = .authored(CGVector(dx: 16, dy: 0)), shutter: Double = 0.5)
    case anisotropicKuwahara(radius: CGFloat = 5, sharpness: CGFloat = 8)
    case adaptiveSharpen(strength: CGFloat = 0.75, radius: CGFloat = 1)
    case nonLocalMeansDenoise(sigma: CGFloat = 0.14, stepPixels: CGFloat = 1.5)
    case diffractionPSF(radius: CGFloat = 18, blades: Int = 6, threshold: CGFloat = 0.75, intensity: CGFloat = 0.9, rotation: Angle = .degrees(15))
    case chromaticFringe(separation: CGFloat = 4, angle: Angle = .zero, mode: ChromaticMode = .radial)

    public var drivers: EffectDriver {
        switch self {
        case .velocityMotionBlur(.drag, _): .drag
        default: []
        }
    }

    public func inlinePass(in _: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let scale = budget.sampleScale
        return switch self {
        case .bokehDoF(let circleOfConfusion, let blades, let rotation, let roundness, let obstruction, let squeeze, let fringe, let highlightBoost):
            EffectShaderID.opticalBokehDoF.pass(
                SIMD4(max(0, circleOfConfusion) * scale, simd_clamp(fringe, -0.5, 0.5), max(0, highlightBoost), 0),
                SIMD4(Double(min(max(blades, 3), 12)), rotation.radians, simd_clamp(roundness, 0, 1), simd_clamp(obstruction, 0, 0.85)),
                SIMD4(simd_clamp(squeeze, 0.5, 2), Double(budget.maxBlurTaps + 5), 0, 0)
            ) { parameters in SIMD2(repeating: parameters.x) }
        case .velocityMotionBlur(let source, let shutter): Self.velocityPass(source, shutter: shutter, context: context, scale: scale)
        case .anisotropicKuwahara(let radius, let sharpness):
            EffectShaderID.anisotropicKuwahara.pass(SIMD4(simd_clamp(radius, 0, 12) * scale, simd_clamp(sharpness, 1, 16), 0, 0)) { parameters in
                SIMD2(repeating: parameters.x >= 0.75 ? max(parameters.x, 1.5) : 0)
            }
        case .adaptiveSharpen(let strength, let radius):
            EffectShaderID.adaptiveSharpen.pass(SIMD4(simd_clamp(strength, 0, 2) * scale, simd_clamp(radius, 0.5, 3), 0, 0)) { parameters in SIMD2(repeating: parameters.y) }
        case .nonLocalMeansDenoise(let sigma, let stepPixels):
            EffectShaderID.nonLocalMeansDenoise.pass(SIMD4(max(0.02, sigma), simd_clamp(stepPixels, 0.5, 3), 0, 0)) { parameters in SIMD2(repeating: parameters.y) }
        case .diffractionPSF(let radius, let blades, let threshold, let intensity, let rotation):
            EffectShaderID.diffractionPSF.pass(SIMD4(max(0, radius) * scale, Double(min(max(blades, 4), 8)), simd_clamp(threshold, 0.1, 1.5), max(0, intensity)), SIMD4(rotation.radians, 0, 0, 0)) {
                parameters in SIMD2(repeating: parameters.x)
            }
        case .chromaticFringe(let separation, let angle, let mode):
            EffectShaderID.chromaticFringe.pass(SIMD4(separation * scale, angle.radians, 0, 0), mode: mode.rawValue) { parameters in
                parameters.x * (mode == .radial ? .one : SIMD2(cos(parameters.y), sin(parameters.y)))
            }
        }
    }

    private static func velocityPass(_ source: Velocity, shutter: Double, context: EffectContext, scale: Double) -> InlinePass {
        let velocity =
            switch source {
            case .authored(let velocity): velocity
            case .drag: context.interaction.velocity
            }
        return EffectShaderID.velocityMotionBlur.pass(SIMD4(velocity.dx * scale, velocity.dy * scale, simd_clamp(shutter, 0, 2), 0)) { parameters in
            SIMD2(parameters.x, parameters.y) * (parameters.z * 0.5)
        }
    }
}
