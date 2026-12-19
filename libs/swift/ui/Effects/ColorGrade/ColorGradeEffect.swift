internal import Algorithms
public import Color
public import CoreGraphics
public import EffectsLayout
internal import Foundation
internal import ImagingLayout
internal import Interface
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum ColorFunction: String, CaseIterable, EffectFunction {
    case matrix = "color_matrix"
    case gamut = "gamut_grade"
    case primary = "primary_grade"
    case cube = "cube_grade"
    case mixer = "color_mixer"
    case shape = "tone_shape"
    case curves = "rgb_curves"
    case tone = "tone_map"
    case film = "film_stock"
    case clarity
    case blend = "solid_color"
    case gradient = "gradient_grade"
    case chromaKey = "chroma_key"
    case vignette
    case threshold = "threshold_matte"
    case contour = "contour_matte"

    var usage: Shader.UsageType { self == .clarity || self == .contour ? .layerEffect : .colorEffect }
}

// --- [MODELS] --------------------------------------------------------------------------

public enum ColorGradeEffect: DrawnEffect {
    public struct GradientRamp: Equatable, Sendable {
        fileprivate let stops: UInt32
        fileprivate let payload: Data

        public init(_ gradient: ColorGradient, maximumDeltaE: Double = PerceptualColor.jnd / 4) {
            let stops = gradient.sampledColors(maximumDeltaE: maximumDeltaE)
            let premultiplied = stops.map { stop in
                let alpha = Float(stop.color.alpha)
                return SIMD4(SIMD3<Float>(stop.color.linear(.sRGB)) * alpha, alpha)
            }
            self.stops = UInt32(stops.count)
            payload = Data(elements: premultiplied) + Data(elements: stops.map { Float($0.location) })
        }
    }

    public enum ThresholdMode: CaseIterable, Sendable {
        case threshold
        case edgeContour
    }

    public enum Transfer: CaseIterable, Sendable {
        case sRGB
        case linear
    }

    public enum ToneCurve: Equatable, Sendable {
        case aces
        case pbrNeutral
        case reinhard(preserveHue: Float = 0)
        case filmic(
            white: Float = 11.2, shoulderStrength: Float = 0.15, linearStrength: Float = 0.5, linearAngle: Float = 0.1, toeStrength: Float = 0.2, toeNumerator: Float = 0.02,
            toeDenominator: Float = 0.3, preserveHue: Float = 0, exposureEV: Float = 1)
        case bt2390(sourceNits: Float = 1_000, peakNits: Float = 203, whiteNits: Float = 203, black: Float = 0, knee: Float = 0.5)
    }

    public enum DynamicRange: Equatable, Sendable {
        case scene(Transfer)
        case display
    }

    case exposure(stops: Double = 0)
    case channelMixer(red: SIMD3<Float> = SIMD3(1, 0, 0), green: SIMD3<Float> = SIMD3(0, 1, 0), blue: SIMD3<Float> = SIMD3(0, 0, 1), offset: SIMD3<Float> = .zero, preserveLuminance: Bool = false)
    case wideGamut(gain: SIMD3<Float> = .one, gamma: CGFloat = 1, gamutCompress: CGFloat = 0.25, onset: CGFloat = 0.65)
    case cdlGrade(slope: SIMD3<Float> = .one, offset: SIMD3<Float> = .zero, power: SIMD3<Float> = .one, saturation: CGFloat = 1, space: CDLColorSpace = .agxLog)
    case colorLUT(ColorCube, space: CDLColorSpace = .signal)
    case colorMixer(
        targetHue: CGFloat = 0.6, saturationShift: CGFloat = 0, luminanceShift: CGFloat = 0, tintColor: Color? = nil, tintAmount: CGFloat = 0, transfer: Transfer = .sRGB, width: Angle = .degrees(90),
        softness: Angle = .degrees(90), chroma: ClosedRange<Float> = 0.005...0.2)
    case parametricCurves(shadowLift: CGFloat = 0, midtoneGamma: CGFloat = 1, highlightGain: CGFloat = 1, preserveHue: CGFloat = 0.35)
    case rgbCurves(red: [SIMD3<Float>] = [], green: [SIMD3<Float>] = [], blue: [SIMD3<Float>] = [], master: [SIMD3<Float>] = [], preserveHue: Float = 0)
    case toneMap(curve: ToneCurve = .aces, exposureEV: CGFloat = 0, mixAmount: CGFloat = 1, input: DynamicRange = .display, bias: Float = 0)
    case film(FilmStock)
    case clarity(
        radius: CGFloat = 8, clarity: CGFloat = 0.4, spatialSigma: Float = 0.55, rangeSigmaStops: Float = 0.75, shadows: ClosedRange<Float>? = -6 ... -2.5, highlights: ClosedRange<Float>? = 0.5...3)
    case blend(color: Color? = nil, opacity: CGFloat = 0.5, mode: ShaderBlendMode = .normal, seed: UInt32 = 1)
    case gradientMapping(GradientRamp, mixAmount: CGFloat = 1, lightness: ClosedRange<Float> = 0...1)
    case chromaKey(
        keyColor: Color? = nil, tolerance: CGFloat = 0.22, softness: CGFloat = 0.12, chroma: ClosedRange<Float> = 0.005...0.2, spill: CGFloat = 0.5, spillWidth: CGFloat = 0.08,
        spillSoftness: CGFloat = 0.12)
    case vignette(strength: CGFloat = 0.45, roundness: CGFloat = 1, center: UnitPoint = .center, reach: CGFloat = 2.2, color: Color = .black, highlights: CGFloat = 0)
    case threshold(mode: ThresholdMode = .threshold, threshold: CGFloat = 0.5, softness: CGFloat = 0.05, foreground: Color? = nil, background: Color? = nil, contourRadius: CGFloat = 1)

    public static func falseColorThermal(mixAmount: CGFloat = 1, lightness: ClosedRange<Float> = 0...1) -> Self { .gradientMapping(thermal, mixAmount: mixAmount, lightness: lightness) }

    public static func gradientMapping(_ gradient: ColorGradient, mixAmount: CGFloat = 1, lightness: ClosedRange<Float> = 0...1) -> Self {
        .gradientMapping(GradientRamp(gradient), mixAmount: mixAmount, lightness: lightness)
    }

    public static func whiteBalance(neutral: PerceptualColor) -> Self {
        let bradford = simd_double3x3(rows: [SIMD3(0.8951, 0.2664, -0.1614), SIMD3(-0.7502, 1.7135, 0.0367), SIMD3(0.0389, -0.0685, 1.0296)])
        let paper = PerceptualColor.white.xyz
        let source = neutral.xyz.y > 0 ? bradford * (neutral.xyz * (paper.y / neutral.xyz.y)) : .zero
        let balanced = {
            let scale = (bradford * paper) / source
            let inverse = bradford.inverse
            let adapted = [SIMD3<Double>(1, 0, 0), SIMD3<Double>(0, 1, 0), SIMD3<Double>(0, 0, 1)].map { basis in
                let xyz = PerceptualColor(gamut: .sRGB, linear: basis).xyz
                return SIMD3<Float>(PerceptualColor(xyz: inverse * (scale * (bradford * xyz))).linear(.sRGB))
            }
            let rows = simd_float3x3(columns: (adapted[0], adapted[1], adapted[2])).transpose.columns
            return Self.channelMixer(red: rows.0, green: rows.1, blue: rows.2)
        }
        return source.x > 0 && source.y > 0 && source.z > 0 ? balanced() : .channelMixer()
    }

    public var authoredColors: Set<Color> {
        switch self {
        case .colorMixer(_, _, _, let tint, _, _, _, _, _): Set([tint].compactMap(\.self))
        case .blend(let color, _, _, _): Set([color].compactMap(\.self))
        case .chromaKey(let key, _, _, _, _, _, _): [key ?? Self.greenScreen]
        case .vignette(_, _, _, _, let color, _): [color]
        case .threshold(_, _, _, let foreground, let background, _): Set([foreground, background].compactMap(\.self))
        case .exposure, .channelMixer, .wideGamut, .cdlGrade, .colorLUT, .parametricCurves, .rgbCurves, .toneMap, .film, .clarity, .gradientMapping: []
        }
    }

    private static let greenScreen = Color(.sRGB, red: 0, green: 1, blue: 0)
    private static let thermal: GradientRamp = {
        let colors: [SIMD3<Double>] = [SIMD3(0.05, 0.08, 0.35), SIMD3(0.10, 0.55, 0.78), SIMD3(0.95, 0.62, 0.12), SIMD3(1, 0.96, 0.85)]
        return GradientRamp(
            ColorGradient(
                stops: colors.enumerated().map { index, encoded in ColorGradient.Stop(color: PerceptualColor(gamut: .sRGB, encoded: encoded), location: Double(index) / Double(colors.count - 1)) },
                interpolation: .oklab))
    }()

    public func draw(in _: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let held: (CGFloat, ClosedRange<CGFloat>) -> Float = { value, range in Float(min(max(value, range.lowerBound), range.upperBound)) }
        switch self {
        case .exposure(let stops):
            let gain = Float(exp2(stops))
            return EffectDraw(ColorFunction.matrix, ColorMatrixRecord(red: SIMD4(gain, 0, 0, 0), green: SIMD4(0, gain, 0, 0), blue: SIMD4(0, 0, gain, 0)))
        case .channelMixer(let red, let green, let blue, let offset, let preserve):
            let weights = PerceptualColor.rec709LuminanceWeightsFloat
            let correction = preserve ? weights - (red * weights.x + green * weights.y + blue * weights.z) : .zero
            let black = preserve ? offset - SIMD3(repeating: simd_dot(weights, offset)) : offset
            return EffectDraw(ColorFunction.matrix, ColorMatrixRecord(red: SIMD4(red + correction, black.x), green: SIMD4(green + correction, black.y), blue: SIMD4(blue + correction, black.z)))
        case .wideGamut(let gain, let gamma, let gamutCompress, let onset):
            return EffectDraw(ColorFunction.gamut, GamutGradeRecord(gain: SIMD4(gain, 1), gamma: held(gamma, 0.25...4), compression: held(gamutCompress, 0...1), onset: held(onset, 0...0.999)))
        case .cdlGrade(let slope, let offset, let power, let saturation, let space):
            return slope == .one && offset == .zero && power == .one && saturation == 1
                ? .unchanged
                : EffectDraw(
                    ColorFunction.primary,
                    PrimaryGradeRecord(
                        slope: SIMD4(slope, 1), offset: SIMD4(offset, 0), power: SIMD4(pointwiseMax(power, SIMD3(repeating: .leastNonzeroMagnitude)), 1), saturation: held(saturation, 0...3),
                        space: space))
        case .colorLUT(let cube, let space):
            let minimum = cube.minimum
            let maximum = cube.maximum
            let record = CubeGradeRecord(
                interpolation: cube.interpolation, size: UInt32(cube.size), domainMinimum: .init(x: minimum.x, y: minimum.y, z: minimum.z),
                domainMaximum: .init(x: maximum.x, y: maximum.y, z: maximum.z), space: space)
            return EffectDraw(ColorFunction.cube, record, payload: cube.bytes)
        case .colorMixer(let targetHue, let saturationShift, let luminanceShift, let tintColor, let tintAmount, let transfer, let width, let softness, let chroma):
            let record = ColorMixerRecord(
                hue: Float(targetHue), saturation: held(saturationShift, -1...2), luminance: Float(luminanceShift), tint: tintColor == nil ? 0 : held(tintAmount, 0...1),
                width: Float(width.radians / (2 * .pi)), softness: Float(softness.radians / (2 * .pi)), chroma: SIMD2(chroma.lowerBound, chroma.upperBound), linear: transfer == .linear ? 1 : 0)
            return saturationShift == 0 && luminanceShift == 0 && record.tint == 0 ? .unchanged : EffectDraw(ColorFunction.mixer, record, colors: [tintColor.map(context.resolveRGBA) ?? .zero])
        case .parametricCurves(let shadowLift, let midtoneGamma, let highlightGain, let preserveHue):
            let record = ToneShapeRecord(lift: Float(shadowLift), gamma: held(midtoneGamma, 0.25...4), gain: held(highlightGain, 0.25...3), hueKept: held(preserveHue, 0...1))
            return shadowLift == 0 && midtoneGamma == 1 && highlightGain == 1 ? .unchanged : EffectDraw(ColorFunction.shape, record)
        case .rgbCurves(let red, let green, let blue, let master, let preserve):
            let rows = [red, green, blue, master].map { points in
                let knots = points.filter { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }.uniqued(on: \.x).sorted { lhs, rhs in lhs.x < rhs.x }
                return [SIMD4(Float(knots.count), 0, 0, 0)] + knots.map { SIMD4($0, 0) }
            }
            let starts = SIMD4<UInt32>(rows.dropLast().reductions(0) { total, row in total + UInt32(row.count) })
            return EffectDraw(ColorFunction.curves, CurveGradeRecord(rows: starts, preserve: min(max(preserve, 0), 1)), payload: Data(elements: rows.flatMap(\.self)))
        case .toneMap(let curve, let exposureEV, let amount, .scene(let transfer), let bias) where amount > 0:
            let draw = { (kind: FormationCurve, payload: Data, gain: Float) in
                let record = ToneMapRecord(exposure: exp2(held(exposureEV, -24...24)) * gain, amount: held(amount, 0...1), bias: bias * gain, curve: kind, linear: transfer == .linear ? 1 : 0)
                return EffectDraw(ColorFunction.tone, record, payload: payload)
            }
            switch curve {
            case .aces: return draw(.aces, Data(), 1)
            case .pbrNeutral: return draw(.pbrNeutral, Data(), 1)
            case .reinhard(let hue): return draw(.reinhard, Data(elements: [ToneCurveParameters(preserveHue: min(max(hue, 0), 1))]), 1)
            case .filmic(let white, let shoulder, let linear, let angle, let toe, let numerator, let denominator, let hue, let stops):
                let parameters = HableToneCurveParameters(
                    statistic: .init(), toneCurve: .init(preserveHue: min(max(hue, 0), 1)), white: max(white, .leastNormalMagnitude), a: shoulder, b: linear, c: angle, d: max(toe, .ulpOfOne),
                    e: numerator, f: max(denominator, .ulpOfOne))
                return draw(.filmic, Data(elements: [parameters]), exp2(stops))
            case .bt2390(let source, let peak, let white, let black, let knee):
                let limits = DynamicRangeParameters(white: white, peak: peak)
                let parameters = EETFParameters(source: source, peak: peak, black: min(max(black, 0), 1), kneeOffset: knee, signal: limits)
                return source > 0 && peak > 0 && white > 0 ? draw(.bt2390, Data(elements: [parameters]), 1) : .unchanged
            }
        case .toneMap: return .unchanged
        case .film(let stock): return EffectDraw(ColorFunction.film, stock.parameters)
        case .clarity(let radius, let clarity, let spatialSigma, let rangeSigma, let shadows, let highlights):
            let record = ClarityRecord(
                tone: SIMD4(shadows?.lowerBound ?? -.infinity, shadows?.upperBound ?? -.infinity, highlights?.lowerBound ?? .infinity, highlights?.upperBound ?? .infinity),
                radius: radius.isFinite ? Float(max(0, radius * budget.sampleScale)) : 0, amount: held(clarity, -1...2), spatial_sigma: spatialSigma > .ulpOfOne ? spatialSigma : .ulpOfOne,
                range_sigma: rangeSigma > .ulpOfOne ? rangeSigma : .ulpOfOne)
            return EffectDraw(ColorFunction.clarity, record, reach: CGSize(width: CGFloat(record.radius), height: CGFloat(record.radius)))
        case .blend(let color, let opacity, let mode, let seed):
            return EffectDraw(ColorFunction.blend, ColorBlendRecord(seed: seed, mode: mode), colors: [context.resolveColor(color, fallback: \.accent, opacity: min(max(opacity, 0), 1))])
        case .gradientMapping(let ramp, let mixAmount, let lightness):
            let span = lightness.upperBound - lightness.lowerBound
            return ramp.stops > 0 && mixAmount > 0 && span.isNormal && span > 0
                ? EffectDraw(
                    ColorFunction.gradient, GradientGradeRecord(amount: held(mixAmount, 0...1), stops: ramp.stops, lightness: SIMD2(lightness.lowerBound, lightness.upperBound)), payload: ramp.payload)
                : .unchanged
        case .chromaKey(let keyColor, let tolerance, let softness, let chroma, let spill, let spillWidth, let spillSoftness):
            let record = ChromaKeyRecord(
                tolerance: held(tolerance, 0...1), softness: held(softness, 0...1), chroma: SIMD2(chroma.lowerBound, chroma.upperBound), spill: held(spill, 0...1),
                spill_width: held(spillWidth, 0...1), spill_softness: held(spillSoftness, 0...1))
            return EffectDraw(ColorFunction.chromaKey, record, colors: [context.resolveRGBA(keyColor ?? Self.greenScreen)])
        case .vignette(let strength, let roundness, let center, let reach, let color, let highlights):
            let record = VignetteRecord(
                center: SIMD2(Float(center.x), Float(center.y)), strength: held(strength, 0...1), roundness: held(roundness, 0.25...2), reach: Float(max(0, reach)), highlights: held(highlights, 0...1)
            )
            return EffectDraw(ColorFunction.vignette, record, colors: [context.resolveRGBA(color)])
        case .threshold(let mode, let threshold, let softness, let foreground, let background, let contourRadius):
            let radius = mode == .edgeContour && contourRadius.isFinite && Float(contourRadius).isFinite ? Float(max(0, contourRadius)) : 0
            let record = MatteRecord(threshold: held(threshold, 0...1), softness: held(softness, 0...1), hasBackground: background == nil ? 0 : 1, contour_radius: radius)
            let support = CGFloat(radius) * context.pixelLength
            return EffectDraw(
                mode == .threshold ? ColorFunction.threshold : .contour, record,
                colors: [context.resolveColor(foreground, fallback: \.primaryInk), context.resolveColor(background, fallback: \.canvas)], reach: CGSize(width: support, height: support))
        }
    }
}
