public import CoreGraphics
internal import Darwin
internal import ShaderLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum ColorGradeEffect: InlineSurfaceEffect {
    public enum ToneCurve: UInt32, Hashable, CaseIterable, Sendable {
        case aces = 0
        case pbrNeutral = 1
        case reinhard = 2
        case filmic = 3
        case bt2390 = 4

        var shaderMode: UInt32 { min(rawValue, 2) }
    }

    case wideGamut(gain: SIMD3<Float> = SIMD3(1, 1, 1), gamma: CGFloat = 1.0, gamutCompress: CGFloat = 0.25)
    case cdlGrade(slope: SIMD3<Float> = SIMD3(1, 1, 1), offset: SIMD3<Float> = .zero, power: SIMD3<Float> = SIMD3(1, 1, 1), saturation: CGFloat = 1.0)
    case colorMixer(targetHue: CGFloat = 0.6, saturationShift: CGFloat = 0.2, luminanceShift: CGFloat = 0, tintColor: Color? = nil, tintAmount: CGFloat = 0)
    case parametricCurves(shadowLift: CGFloat = 0, midtoneGamma: CGFloat = 1.0, highlightGain: CGFloat = 1.0, preserveHue: CGFloat = 0.35)
    case toneMap(curve: ToneCurve = .aces, exposureEV: CGFloat = 0, mixAmount: CGFloat = 1.0)
    case clarity(radius: CGFloat = 8, clarity: CGFloat = 0.4)

    internal func inlinePass(in _: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        switch self {
            case .wideGamut(let gain, let gamma, let gamutCompress):
                let uniforms = rasm_effect_uniforms.make(
                    primary: SIMD4(gain.x, gain.y, gain.z, 1),
                    params0: SIMD4(Float(min(max(gamma, 0.25), 4.0)), Float(min(max(gamutCompress, 0), 1)), 0, 0),
                )
                return .color(EffectShaderID.wideGamutColorSpace.shader(uniforms))
            case .cdlGrade(let slope, let offset, let power, let saturation):
                let clampedPower = pointwiseMax(power, SIMD3(repeating: 0.2))
                let uniforms = rasm_effect_uniforms.make(
                    primary: SIMD4(slope.x, slope.y, slope.z, 1),
                    secondary: SIMD4(offset.x, offset.y, offset.z, 0),
                    params0: SIMD4(clampedPower.x, clampedPower.y, clampedPower.z, Float(min(max(saturation, 0), 3))),
                )
                return .color(EffectShaderID.primaryCDLGrade.shader(uniforms))
            case .colorMixer(let targetHue, let saturationShift, let luminanceShift, let tintColor, let tintAmount):
                let uniforms = rasm_effect_uniforms.make(
                    primary: tintColor.map(context.resolveRGBA) ?? .zero,
                    params0: SIMD4(Float(targetHue), Float(saturationShift), Float(luminanceShift), Float(tintAmount)),
                )
                return .color(EffectShaderID.perceptualColorMixer.shader(uniforms))
            case .parametricCurves(let shadowLift, let midtoneGamma, let highlightGain, let preserveHue):
                let uniforms = rasm_effect_uniforms.make(
                    params0: SIMD4(Float(shadowLift), Float(min(max(midtoneGamma, 0.25), 4)), Float(min(max(highlightGain, 0.25), 3)), Float(min(max(preserveHue, 0), 1)))
                )
                return .color(EffectShaderID.parametricCurvesLUT.shader(uniforms))
            case .toneMap(let curve, let exposureEV, let mixAmount):
                let uniforms = rasm_effect_uniforms.make(
                    params0: SIMD4(exp2(Float(exposureEV)), Float(min(max(mixAmount, 0), 1)), 0, 0),
                    mode: curve.shaderMode,
                )
                return .color(EffectShaderID.hdrToneMap.shader(uniforms))
            case .clarity(let radius, let clarity):
                return EffectShaderID.localToneClarity.scaledPass(
                    scale: min(max(radius, 2), 24),
                    budget: budget,
                    p1: min(max(clarity, -1), 2),
                )
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == ColorGradeEffect {
    public static func colorGrade(_ effect: ColorGradeEffect) -> ColorGradeEffect { effect }
}
