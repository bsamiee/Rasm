public import CoreGraphics
internal import EffectsLayout
internal import Interface
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum OpticsFunction: String, EffectFunction {
    case bokeh = "bokeh_blur"
    case motion = "motion_blur"
    case kuwahara
    case sharpen
    case denoise
    case diffraction
    case fringe = "chromatic_fringe"

    var usage: Shader.UsageType { .layerEffect }
}

// --- [MODELS] --------------------------------------------------------------------------

public enum OpticsEffect: DrawnEffect {
    public enum ChromaticMode: CaseIterable, Sendable {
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
        case .velocityMotionBlur(.authored, _), .bokehDoF, .anisotropicKuwahara, .adaptiveSharpen, .nonLocalMeansDenoise, .diffractionPSF, .chromaticFringe: []
        }
    }

    public func draw(in _: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let scale = Float(budget.sampleScale)
        switch self {
        case .bokehDoF(let circleOfConfusion, let blades, let rotation, let roundness, let obstruction, let squeeze, let fringe, let highlightBoost):
            let iris = IrisParameters(
                blades: Int32(min(max(blades, 3), 12)), rotation: Float(rotation.radians), roundness: Float(min(max(roundness, 0), 1)), obstruction: Float(min(max(obstruction, 0), 0.85)),
                squeeze: Float(min(max(squeeze, 0.5), 2)), circumradius: 1)
            let record = BokehBlurRecord(
                iris: iris, radius: Float(max(0, circleOfConfusion)) * scale, fringe: Float(min(max(fringe, -0.5), 0.5)), highlights: Float(max(0, highlightBoost)), taps: Float(budget.maxBlurTaps + 5)
            )
            return EffectDraw(OpticsFunction.bokeh, record, reach: Self.square(record.radius))
        case .velocityMotionBlur(let source, let shutter):
            let velocity =
                switch source {
                case .authored(let velocity): velocity
                case .drag: context.interaction.velocity
                }
            let record = MotionBlurRecord(velocity: SIMD2(Float(velocity.dx), Float(velocity.dy)) * scale, shutter: Float(min(max(shutter, 0), 2)))
            let travel = record.velocity * (record.shutter * 0.5)
            return EffectDraw(OpticsFunction.motion, record, reach: CGSize(width: CGFloat(abs(travel.x)), height: CGFloat(abs(travel.y))))
        case .anisotropicKuwahara(let radius, let sharpness):
            let record = KuwaharaRecord(radius: Float(min(max(radius, 0), 12)) * scale, sharpness: Float(min(max(sharpness, 1), 16)))
            return EffectDraw(OpticsFunction.kuwahara, record, reach: Self.square(record.radius >= 0.75 ? max(record.radius, 1.5) : 0))
        case .adaptiveSharpen(let strength, let radius):
            let record = SharpenRecord(gain: Float(min(max(strength, 0), 2)) * scale, radius: Float(min(max(radius, 0.5), 3)))
            return EffectDraw(OpticsFunction.sharpen, record, reach: Self.square(record.radius))
        case .nonLocalMeansDenoise(let sigma, let stepPixels):
            let record = DenoiseRecord(sigma: Float(max(0.02, sigma)), step: Float(min(max(stepPixels, 0.5), 3)))
            return EffectDraw(OpticsFunction.denoise, record, reach: Self.square(record.step))
        case .diffractionPSF(let radius, let blades, let threshold, let intensity, let rotation):
            let record = DiffractionRecord(
                radius: Float(max(0, radius)) * scale, blades: Float(min(max(blades, 4), 8)), threshold: Float(min(max(threshold, 0.1), 1.5)), intensity: Float(max(0, intensity)),
                rotation: Float(rotation.radians))
            return EffectDraw(OpticsFunction.diffraction, record, reach: Self.square(record.radius))
        case .chromaticFringe(let separation, let angle, let mode):
            let axis = SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians)))
            let record = ChromaticFringeRecord(axis: axis, separation: Float(separation) * scale, radial: mode == .radial ? 1 : 0)
            let reach = abs(record.separation) * (mode == .radial ? SIMD2(repeating: 1) : SIMD2(abs(axis.x), abs(axis.y)))
            return EffectDraw(OpticsFunction.fringe, record, reach: CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y)))
        }
    }

    private static func square(_ side: Float) -> CGSize { CGSize(width: CGFloat(side), height: CGFloat(side)) }
}
