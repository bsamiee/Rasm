public import CoreGraphics
internal import Motion
internal import ShaderLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum SimulatedWarpEffect: InlineSurfaceEffect {
    public enum BrushMode: UInt32, Hashable, CaseIterable, Sendable {
        case push = 0
        case pinch = 1
        case twirl = 2
    }

    case liquify(center: UnitPoint = .center, radius: CGFloat = 64, strength: CGFloat = 0.85, mode: BrushMode = .push)
    case waveEquation(frequency: CGFloat = 4, speed: CGFloat = 5, amplitude: CGFloat = 8, damping: CGFloat = 1.8)
    case meshDeform(offset: CGSize = .zero, bulge: CGFloat = 0.15, twist: Angle = .degrees(12))

    public var requiresClock: Bool {
        switch self {
            case .waveEquation(_, let speed, _, _): speed != 0
            case .liquify, .meshDeform: false
        }
    }

    internal func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let scale = Float(budget.sampleScale)
        return switch self {
            case .liquify(let center, let radius, let strength, let mode):
                {
                    let activeCenter = context.interaction.isActive ? context.interaction.normalizedLocation : CGPoint(x: center.x, y: center.y)
                    let vel = context.interaction.velocity
                    let scaledVel = SIMD2(Float(vel.dx) * 0.03, Float(vel.dy) * 0.03)
                    let clampedRadius = max(1, radius)
                    let effStrength = Float(strength) * scale
                    let uniforms = rasm_effect_uniforms.make(
                        params0: SIMD4(Float(activeCenter.x), Float(activeCenter.y), scaledVel.x, scaledVel.y),
                        params1: SIMD4(Float(clampedRadius), effStrength, 0, 0),
                        mode: mode.rawValue,
                    )
                    let pad = min(max(abs(CGFloat(effStrength)) * 24, clampedRadius), max(size.width, size.height) * 0.5)
                    return .distortion(EffectShaderID.interactiveLiquify.shader(uniforms), maxSampleOffset: CGSize(width: pad, height: pad))
                }()
            case .waveEquation(let frequency, let speed, let amplitude, let damping):
                {
                    let effAmp = Float(amplitude) * scale
                    let uniforms = rasm_effect_uniforms.make(
                        params0: SIMD4(Float(max(1, frequency)), Float(speed), effAmp, Float(max(0, damping))),
                        time: Float(context.time),
                    )
                    let pad = abs(CGFloat(effAmp))
                    return .distortion(EffectShaderID.waveEquationWarp.shader(uniforms), maxSampleOffset: CGSize(width: pad, height: pad))
                }()
            case .meshDeform(let offset, let bulge, let twist):
                {
                    let uniforms = rasm_effect_uniforms.make(
                        params0: SIMD4(Float(offset.width), Float(offset.height), Float(bulge) * scale, Float(twist.radians) * scale)
                    )
                    let padX = abs(offset.width) * size.width + size.width * 0.25
                    let padY = abs(offset.height) * size.height + size.height * 0.25
                    return .distortion(EffectShaderID.meshDeformWarp.shader(uniforms), maxSampleOffset: CGSize(width: padX, height: padY))
                }()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == SimulatedWarpEffect {
    public static func simulatedWarp(_ effect: SimulatedWarpEffect) -> SimulatedWarpEffect { effect }
}
