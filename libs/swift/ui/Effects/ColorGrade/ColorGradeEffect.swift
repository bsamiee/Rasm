public import CoreGraphics
internal import Errors
public import MetalPipeline
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum ColorGradeEffect: InlineSurfaceEffect {
    public enum ToneCurve: UInt32, CaseIterable, Sendable { case aces, pbrNeutral, reinhard, filmic, bt2390 }

    public enum ThresholdMode: UInt32, CaseIterable, Sendable { case threshold, edgeContour }

    case wideGamut(gain: SIMD3<Float> = .one, gamma: CGFloat = 1, gamutCompress: CGFloat = 0.25)
    case cdlGrade(slope: SIMD3<Float> = .one, offset: SIMD3<Float> = .zero, power: SIMD3<Float> = .one, saturation: CGFloat = 1)
    case colorMixer(targetHue: CGFloat = 0.6, saturationShift: CGFloat = 0.2, luminanceShift: CGFloat = 0, tintColor: Color? = nil, tintAmount: CGFloat = 0)
    case parametricCurves(shadowLift: CGFloat = 0, midtoneGamma: CGFloat = 1, highlightGain: CGFloat = 1, preserveHue: CGFloat = 0.35)
    case toneMap(curve: ToneCurve = .aces, exposureEV: CGFloat = 0, mixAmount: CGFloat = 1)
    case clarity(radius: CGFloat = 8, clarity: CGFloat = 0.4)
    case blend(color: Color? = nil, opacity: CGFloat = 0.5, mode: ShaderBlendMode = .normal, seed: UInt32 = 1)
    case falseColorThermal(mixAmount: CGFloat = 1)
    case chromaKey(keyColor: Color? = nil, tolerance: CGFloat = 0.22, softness: CGFloat = 0.12)
    case vignette(strength: CGFloat = 0.45, roundness: CGFloat = 1)
    case threshold(mode: ThresholdMode = .threshold, threshold: CGFloat = 0.5, softness: CGFloat = 0.05, foreground: Color? = nil, background: Color? = nil)

    public func inlinePass(in _: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        switch self {
        case .wideGamut(let gain, let gamma, let gamutCompress):
            EffectShaderID.wideGamutColorSpace.pass(SIMD4(gamma.clamped(to: 0.25...4), gamutCompress.clamped(to: 0...1), 0, 0), primary: SIMD4(gain, 1))
        case .cdlGrade(let slope, let offset, let power, let saturation):
            EffectShaderID.primaryCDLGrade.pass(SIMD4(SIMD3<Double>(pointwiseMax(power, SIMD3(repeating: 0.2))), saturation.clamped(to: 0...3)), primary: SIMD4(slope, 1), secondary: SIMD4(offset, 0))
        case .colorMixer(let targetHue, let saturationShift, let luminanceShift, let tintColor, let tintAmount):
            EffectShaderID.perceptualColorMixer.pass(SIMD4(targetHue, saturationShift, luminanceShift, tintAmount), primary: tintColor.map(context.resolveRGBA) ?? .zero)
        case .parametricCurves(let shadowLift, let midtoneGamma, let highlightGain, let preserveHue):
            EffectShaderID.parametricCurvesLUT.pass(SIMD4(shadowLift, midtoneGamma.clamped(to: 0.25...4), highlightGain.clamped(to: 0.25...3), preserveHue.clamped(to: 0...1)))
        case .toneMap(let curve, let exposureEV, let mixAmount): EffectShaderID.hdrToneMap.pass(SIMD4(exp2(exposureEV), mixAmount.clamped(to: 0...1), 0, 0), mode: curve.rawValue)
        case .clarity(let radius, let clarity):
            EffectShaderID.localToneClarity.pass(SIMD4(max(2, min(radius, 24) * budget.sampleScale), clarity.clamped(to: -1...2), 0, 0), reach: { SIMD2(repeating: $0.x) })
        case .blend(let color, let opacity, let mode, let seed):
            EffectShaderID.w3cCompositeBlend.pass(primary: context.resolveColor(color, fallback: \.accent, opacity: opacity.clamped(to: 0...1)), mode: UInt32(mode.rawValue), seed: seed)
        case .falseColorThermal(let mixAmount): EffectShaderID.falseColorThermal.pass(SIMD4(mixAmount.clamped(to: 0...1), 0, 0, 0))
        case .chromaKey(let keyColor, let tolerance, let softness):
            EffectShaderID.chromaKeyMatte.pass(SIMD4(max(0.02, tolerance), max(0.02, softness), 0, 0), primary: keyColor.map(context.resolveRGBA) ?? SIMD4(0, 1, 0, 1))
        case .vignette(let strength, let roundness): EffectShaderID.lensVignette.pass(SIMD4(strength.clamped(to: 0...1), roundness.clamped(to: 0.25...2), 0, 0))
        case .threshold(let mode, let threshold, let softness, let foreground, let background):
            EffectShaderID.thresholdEdgeMatte.pass(
                SIMD4(threshold.clamped(to: 0.01...0.99), max(0.01, softness), 0, 0), primary: context.resolveColor(foreground, fallback: \.primaryInk),
                secondary: context.resolveColor(background, fallback: \.canvas), mode: mode.rawValue)
        }
    }
}
