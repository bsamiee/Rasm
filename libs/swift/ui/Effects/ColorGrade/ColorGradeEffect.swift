public import CoreGraphics
internal import EffectsLayout
internal import Interface
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum ColorFunction: EffectFunction {
    case gamut
    case primary
    case mixer(ColorGradeEffect.Transfer)
    case shape
    case tone(ColorGradeEffect.ToneCurve, ColorGradeEffect.Transfer)
    case clarity
    case blend(ShaderBlendMode)
    case thermal
    case chromaKey
    case vignette
    case matte(ColorGradeEffect.ThresholdMode)

    static let allCases: [Self] =
        [.gamut, .primary, .shape, .clarity, .thermal, .chromaKey, .vignette] + ColorGradeEffect.ThresholdMode.allCases.map(Self.matte)
        + ColorGradeEffect.Transfer.allCases.flatMap { transfer in [.mixer(transfer)] + ColorGradeEffect.ToneCurve.allCases.map { curve in .tone(curve, transfer) } }
        + (ShaderBlendMode.normal.rawValue...ShaderBlendMode.hardMix.rawValue).compactMap(ShaderBlendMode.init(rawValue:)).map(Self.blend)

    var name: String {
        switch self {
        case .gamut: "gamut_grade"
        case .primary: "primary_grade"
        case .mixer(let transfer): "\(transfer.prefix)color_mixer"
        case .shape: "tone_shape"
        case .tone(let curve, let transfer): "\(transfer.prefix)tone_\(curve.rawValue)"
        case .clarity: "clarity"
        case .blend(let mode): "blend_\(mode.rawValue)"
        case .thermal: "thermal"
        case .chromaKey: "chroma_key"
        case .vignette: "vignette"
        case .matte(.threshold): "threshold_matte"
        case .matte(.edgeContour): "contour_matte"
        }
    }

    var usage: Shader.UsageType {
        switch self {
        case .clarity: .layerEffect
        case .gamut, .primary, .mixer, .shape, .tone, .blend, .thermal, .chromaKey, .vignette, .matte: .colorEffect
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public enum ColorGradeEffect: DrawnEffect {
    public enum ToneCurve: String, CaseIterable, Sendable {
        case aces
        case pbrNeutral = "pbr_neutral"
        case reinhard
        case filmic
        case bt2390
    }

    public enum ThresholdMode: CaseIterable, Sendable {
        case threshold
        case edgeContour
    }

    public enum Transfer: CaseIterable, Sendable {
        case sRGB
        case linear

        fileprivate var prefix: String {
            switch self {
            case .sRGB: ""
            case .linear: "linear_"
            }
        }
    }

    case wideGamut(gain: SIMD3<Float> = .one, gamma: CGFloat = 1, gamutCompress: CGFloat = 0.25)
    case cdlGrade(slope: SIMD3<Float> = .one, offset: SIMD3<Float> = .zero, power: SIMD3<Float> = .one, saturation: CGFloat = 1)
    case colorMixer(targetHue: CGFloat = 0.6, saturationShift: CGFloat = 0.2, luminanceShift: CGFloat = 0, tintColor: Color? = nil, tintAmount: CGFloat = 0, transfer: Transfer = .sRGB)
    case parametricCurves(shadowLift: CGFloat = 0, midtoneGamma: CGFloat = 1, highlightGain: CGFloat = 1, preserveHue: CGFloat = 0.35)
    case toneMap(curve: ToneCurve = .aces, exposureEV: CGFloat = 0, mixAmount: CGFloat = 1, transfer: Transfer = .sRGB)
    case clarity(radius: CGFloat = 8, clarity: CGFloat = 0.4)
    case blend(color: Color? = nil, opacity: CGFloat = 0.5, mode: ShaderBlendMode = .normal, seed: UInt32 = 1)
    case falseColorThermal(mixAmount: CGFloat = 1)
    case chromaKey(keyColor: Color? = nil, tolerance: CGFloat = 0.22, softness: CGFloat = 0.12)
    case vignette(strength: CGFloat = 0.45, roundness: CGFloat = 1)
    case threshold(mode: ThresholdMode = .threshold, threshold: CGFloat = 0.5, softness: CGFloat = 0.05, foreground: Color? = nil, background: Color? = nil)

    public var authoredColors: Set<Color> {
        switch self {
        case .colorMixer(_, _, _, let tint, _, _): Set([tint].compactMap(\.self))
        case .blend(let color, _, _, _): Set([color].compactMap(\.self))
        case .chromaKey(let key, _, _): [key ?? Self.greenScreen]
        case .threshold(_, _, _, let foreground, let background): Set([foreground, background].compactMap(\.self))
        case .wideGamut, .cdlGrade, .parametricCurves, .toneMap, .clarity, .falseColorThermal, .vignette: []
        }
    }

    private static let greenScreen = Color(.sRGB, red: 0, green: 1, blue: 0)

    public func draw(in _: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let held: (CGFloat, ClosedRange<CGFloat>) -> Float = { value, range in Float(min(max(value, range.lowerBound), range.upperBound)) }
        switch self {
        case .wideGamut(let gain, let gamma, let gamutCompress):
            return EffectDraw(ColorFunction.gamut, GamutGradeRecord(gain: SIMD4(gain, 1), gamma: held(gamma, 0.25...4), compression: held(gamutCompress, 0...1)))
        case .cdlGrade(let slope, let offset, let power, let saturation):
            let record = PrimaryGradeRecord(slope: SIMD4(slope, 1), offset: SIMD4(offset, 0), power: SIMD4(pointwiseMax(power, SIMD3(repeating: 0.2)), 1), saturation: held(saturation, 0...3))
            return EffectDraw(ColorFunction.primary, record)
        case .colorMixer(let targetHue, let saturationShift, let luminanceShift, let tintColor, let tintAmount, let transfer):
            let record = ColorMixerRecord(hue: Float(targetHue), saturation: held(saturationShift, -1...2), luminance: held(luminanceShift, -1...2), tint: held(tintAmount, 0...1))
            return EffectDraw(ColorFunction.mixer(transfer), record, colors: [tintColor.map(context.resolveRGBA) ?? .zero])
        case .parametricCurves(let shadowLift, let midtoneGamma, let highlightGain, let preserveHue):
            let record = ToneShapeRecord(lift: Float(shadowLift), gamma: held(midtoneGamma, 0.25...4), gain: held(highlightGain, 0.25...3), hueKept: held(preserveHue, 0...1))
            return EffectDraw(ColorFunction.shape, record)
        case .toneMap(let curve, let exposureEV, let mixAmount, let transfer):
            return EffectDraw(ColorFunction.tone(curve, transfer), ToneMapRecord(exposure: exp2(held(exposureEV, -24...24)), amount: held(mixAmount, 0...1)))
        case .clarity(let radius, let clarity):
            let record = ClarityRecord(radius: Float(max(2, min(radius, 24) * budget.sampleScale)), amount: held(clarity, -1...2))
            return EffectDraw(ColorFunction.clarity, record, reach: CGSize(width: CGFloat(record.radius), height: CGFloat(record.radius)))
        case .blend(let color, let opacity, let mode, let seed):
            return EffectDraw(ColorFunction.blend(mode), ColorBlendRecord(seed: seed), colors: [context.resolveColor(color, fallback: \.accent, opacity: min(max(opacity, 0), 1))])
        case .falseColorThermal(let mixAmount): return EffectDraw(ColorFunction.thermal, ThermalRecord(amount: held(mixAmount, 0...1)))
        case .chromaKey(let keyColor, let tolerance, let softness):
            let record = ChromaKeyRecord(tolerance: Float(max(0.02, tolerance)), softness: Float(max(0.02, softness)))
            return EffectDraw(ColorFunction.chromaKey, record, colors: [context.resolveRGBA(keyColor ?? Self.greenScreen)])
        case .vignette(let strength, let roundness): return EffectDraw(ColorFunction.vignette, VignetteRecord(strength: held(strength, 0...1), roundness: held(roundness, 0.25...2)))
        case .threshold(let mode, let threshold, let softness, let foreground, let background):
            let record = MatteRecord(threshold: held(threshold, 0.01...0.99), softness: Float(max(0.01, softness)))
            return EffectDraw(ColorFunction.matte(mode), record, colors: [context.resolveColor(foreground, fallback: \.primaryInk), context.resolveColor(background, fallback: \.canvas)])
        }
    }
}
