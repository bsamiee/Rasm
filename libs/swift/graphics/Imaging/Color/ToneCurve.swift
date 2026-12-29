internal import Containers
public import ImagingLayout
internal import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum ToneCurve: Equatable, Sendable {
    case aces
    case neutral
    case reinhard(white: Float = .infinity)
    case filmic(white: Float = 11.2, shoulder: Float = 0.15, linear: Float = 0.5, angle: Float = 0.1, toe: Float = 0.2, numerator: Float = 0.02, denominator: Float = 0.3)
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
        let display = imaging_tone_curve(preserve_hue: preserveHue, peak: peak, middle_gray: middleGray, mirrored: keepsNegatives && !curve.lifts ? 1 : 0, inverted: inverted ? 1 : 0)
        switch curve {
        case .aces: return Self(imaging_tone_curve_rational.acesFitted.with { fitted in fitted.tone_curve = display }, in: space)
        case .neutral: return Self(display, in: space)
        case .reinhard(let white): return Self(imaging_tone_curve_rational.reinhard.with { reinhard in (reinhard.tone_curve, reinhard.white) = (display, white) }, in: space)
        case .filmic(let white, let shoulder, let linear, let angle, let toe, let numerator, let denominator):
            let record = imaging_tone_curve_hable(display, shoulder, linear, angle, max(toe, .ulpOfOne), numerator, max(denominator, .ulpOfOne), white)
            return Self(record, in: space)
        case .sigmoid(let contrast, let skew, let black): return Self(imaging_tone_curve_sigmoid_of(display.held, contrast, skew, black), in: space)
        case .segmented(let strength, let toe, let stops, let shoulder, let angle, let gamma):
            return Self(imaging_tone_curve_segmented_of(display, strength, toe, stops, shoulder, angle, gamma), in: space)
        case .logarithmic(let white, let bias): return Self(imaging_tone_curve_logarithmic(statistic: .init(), tone_curve: display, white: white, bias: bias), in: space)
        }
    }
}
