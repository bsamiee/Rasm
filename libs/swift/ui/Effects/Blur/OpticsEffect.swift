public import CoreGraphics
internal import Errors
internal import Motion
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum OpticsEffect: InlineSurfaceEffect {
    public enum ChromaticMode: UInt32, CaseIterable, Sendable { case radial, directional }

    case bokehDoF(
        circleOfConfusion: CGFloat = 10, blades: Int = 6, rotation: Angle = .zero, roundness: CGFloat = 0.15, obstruction: CGFloat = 0, squeeze: CGFloat = 1, fringe: CGFloat = 0.1,
        highlightBoost: CGFloat = 0.8)
    case velocityMotionBlur(velocity: CGVector = CGVector(dx: 16, dy: 0), shutter: CGFloat = 0.5)
    case anisotropicKuwahara(radius: CGFloat = 5, sharpness: CGFloat = 8)
    case adaptiveSharpen(strength: CGFloat = 0.75, radius: CGFloat = 1)
    case nonLocalMeansDenoise(sigma: CGFloat = 0.14, stepPixels: CGFloat = 1.5)
    case diffractionPSF(radius: CGFloat = 18, blades: Int = 6, threshold: CGFloat = 0.75, intensity: CGFloat = 0.9, rotation: Angle = .degrees(15))
    case chromaticFringe(separation: CGFloat = 4, angle: Angle = .zero, mode: ChromaticMode = .radial)

    public func inlinePass(in _: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let scale = budget.sampleScale
        let drag: CGVector? = hypot(context.interaction.velocity.dx, context.interaction.velocity.dy) > 1 ? context.interaction.velocity : nil
        return switch self {
        case .bokehDoF(let circleOfConfusion, let blades, let rotation, let roundness, let obstruction, let squeeze, let fringe, let highlightBoost):
            EffectShaderID.opticalBokehDoF.pass(
                SIMD4(max(0, circleOfConfusion) * scale, fringe.clamped(to: -0.5...0.5), max(0, highlightBoost), 0),
                SIMD4(Double(blades.clamped(to: 3...12)), rotation.radians, roundness.clamped(to: 0...1), obstruction.clamped(to: 0...0.85)), SIMD4(squeeze.clamped(to: 0.5...2), 0, 0, 0)
            ) { SIMD2(repeating: $0.x) }
        case .velocityMotionBlur(let velocity, let shutter):
            EffectShaderID.velocityMotionBlur.pass(SIMD4((drag ?? velocity).dx * scale, (drag ?? velocity).dy * scale, shutter.clamped(to: 0.1...2), 0)) { SIMD2($0.x, $0.y) * ($0.z * 0.5) }
        case .anisotropicKuwahara(let radius, let sharpness):
            EffectShaderID.anisotropicKuwahara.pass(SIMD4(radius.clamped(to: 0...12) * scale, sharpness.clamped(to: 1...16), 0, 0)) { SIMD2(repeating: $0.x) }
        case .adaptiveSharpen(let strength, let radius):
            EffectShaderID.adaptiveSharpen.pass(SIMD4(strength.clamped(to: 0...2) * scale, radius.clamped(to: 0.5...3), 0, 0)) { SIMD2(repeating: $0.y) }
        case .nonLocalMeansDenoise(let sigma, let stepPixels):
            EffectShaderID.nonLocalMeansDenoise.pass(SIMD4(max(0.02, sigma), stepPixels.clamped(to: 0.5...3), 0, 0)) { SIMD2(repeating: $0.y) }
        case .diffractionPSF(let radius, let blades, let threshold, let intensity, let rotation):
            EffectShaderID.diffractionPSF.pass(
                SIMD4(max(0, radius) * scale, Double(blades.clamped(to: 4...8)), threshold.clamped(to: 0.1...1.5), max(0, intensity)), SIMD4(rotation.radians, 0, 0, 0)
            ) { SIMD2(repeating: $0.x) }
        case .chromaticFringe(let separation, let angle, let mode):
            EffectShaderID.chromaticFringe.pass(SIMD4(separation * scale, angle.radians, 0, 0), mode: mode.rawValue) { SIMD2(repeating: $0.x * 1.682) }
        }
    }
}
