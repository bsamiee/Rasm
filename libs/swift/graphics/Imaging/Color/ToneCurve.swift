internal import Darwin
public import ImagingLayout
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum ToneCurve: Equatable, Sendable {
    case aces
    case neutral
    case reinhard(white: Float = .infinity)
    case filmic(
        white: Float = 11.2, shoulder: Float = 0.15, linear: Float = 0.5, angle: Float = 0.1, toe: Float = 0.2, numerator: Float = 0.02, denominator: Float = 0.3)
    case sigmoid(contrast: Float = 1.5, skew: Float = 0, black: Float = 0.000152)
    case segmented(toeStrength: Float = 0.5, toeLength: Float = 0.5, shoulderStops: Float = 2, shoulderLength: Float = 0.5, shoulderAngle: Float = 1, gamma: Float = 1)
    case logarithmic(white: Float = 11.2, bias: Float = 0.85)

    fileprivate var lifts: Bool {
        switch self {
        case .sigmoid(_, _, let black): black > 0
        case .aces, .neutral, .reinhard, .filmic, .segmented, .logarithmic: false
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorStep {
    public static func tone(
        _ curve: ToneCurve, peak: Float = 1, middleGray: Float = 0.18, preserveHue: Float = 0, keepsNegatives: Bool = true, inverted: Bool = false, in space: imaging_working_space = .light
    ) -> Self {
        let display = Tone_curve_parameters(
            preserve_hue: min(max(preserveHue, 0), 1), peak: max(peak, .ulpOfOne), middle_gray: middleGray, mirrored: keepsNegatives && !curve.lifts ? 1 : 0, inverted: inverted ? 1 : 0)
        switch curve {
        case .aces: return Self(tone_curve_aces_fitted(display), in: space)
        case .neutral: return Self(display, in: space)
        case .reinhard(let white): return Self(tone_curve_reinhard(display, white), in: space)
        case .filmic(let white, let shoulder, let linear, let angle, let toe, let numerator, let denominator):
            let record = tone_curve_hable(display, shoulder, linear, angle, max(toe, .ulpOfOne), numerator, max(denominator, .ulpOfOne), max(white, .leastNormalMagnitude))
            return Self(record, in: space)
        case .sigmoid(let contrast, let skew, let black): return Self(Tone_curve_sigmoid_parameters(contrast: contrast, skew: skew, black: black, on: display), in: space)
        case .segmented(let strength, let toe, let stops, let shoulder, let angle, let gamma):
            let record = Tone_curve_segmented_parameters(toeStrength: strength, toeLength: toe, shoulderStops: stops, shoulderLength: shoulder, shoulderAngle: angle, gamma: gamma, on: display)
            return Self(record, in: space)
        case .logarithmic(let white, let bias): return Self(Tone_curve_logarithmic_parameters(statistic: .init(), tone_curve: display, white: white, bias: bias), in: space)
        }
    }
}

extension Tone_curve_sigmoid_parameters {
    fileprivate init(contrast: Float, skew: Float, black: Float, on display: Tone_curve_parameters) {
        let (gray, target, floor) = (Double(display.middle_gray), Double(display.peak), Double(black))
        let paper = pow(5, -Double(skew))
        let response = pow(gray / target, 1 / paper)
        let slope = Double(contrast) * (1 - gray) / (1 - response)
        let film = slope / paper
        let fog: Double = pow(floor / target, 1 / paper)
        let compression: Double = log1p(-fog) - log1p(-response)
        let shift: Double = log(gray / floor) / slope + compression / film
        self.init(tone_curve: display, offset: black > 0 ? Float(gray / expm1(shift)) : 0, exponent: Float(film), skew: Float(paper), shown_gray: display.middle_gray)
    }
}

extension Tone_curve_segmented_parameters {
    fileprivate init(toeStrength: Float, toeLength: Float, shoulderStops: Float, shoulderLength: Float, shoulderAngle: Float, gamma: Float, on display: Tone_curve_parameters) {
        let length: Float = min(max(toeLength, 0), 1)
        let strength: Float = min(max(toeStrength, 0), 1)
        let bend: Float = min(max(shoulderLength, 1e-5), 0.99999)
        let stops: Float = max(shoulderStops, 0)
        let toe: Float = 0.5 * pow(length, 2.2)
        let lift: Float = (1 - strength) * toe
        let shoulder: Float = toe + (1 - bend) * (1 - lift)
        let white: Float = toe - lift + exp2(stops)
        let overshoot: Float = min(max(shoulderAngle, 0), 1) * stops
        self.init(tone_curve: display, toe: SIMD2(toe, lift), shoulder: shoulder, end: white * (1 + 2 * overshoot), top: 1 + 0.5 * overshoot, gamma: gamma, white: white)
    }
}
