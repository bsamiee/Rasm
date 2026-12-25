internal import Encoding
internal import Foundation
internal import MemberwiseInit
internal import simd

// --- [VALUES] --------------------------------------------------------------------------

private let cat16 = simd_double3x3(rows: [SIMD3(0.401288, 0.650173, -0.051461), SIMD3(-0.250268, 1.204414, 0.045854), SIMD3(-0.002079, 0.048952, 0.953127)])
private let cat16Inverse = cat16.inverse
private let opponentToResponse = simd_double3x3(rows: [SIMD3(460, 451, 288), SIMD3(460, -891, -261), SIMD3(460, -220, -6300)])
private let uniqueHues: [(angle: Double, eccentricity: Double)] = [(20.14, 0.8), (90, 0.7), (164.25, 1), (237.53, 1.2), (380.14, 0.8)]

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewingConditions: Codable, Hashable, Sendable {
    public enum Model: String, CaseIterable, Codable, Hashable, Sendable {
        case cam16
        case hellwig2022
    }

    public enum Adaptation: String, CaseIterable, Codable, Hashable, Sendable {
        case discounted
        case partial
    }

    @MemberwiseInit(.public) public struct Correlates: Codable, Hashable, Sendable {
        public let lightness: Double
        public let brightness: Double
        public let chroma: Double
        public let colorfulness: Double
        public let saturation: Double
        public let hue: Double
        public let hueQuadrature: Double
    }

    public enum Lightness: Codable, Hashable, Sendable {
        case lightness(Double)
        case brightness(Double)
    }

    public enum Chroma: Codable, Hashable, Sendable {
        case chroma(Double)
        case colorfulness(Double)
        case saturation(Double)
    }

    public enum Hue: Codable, Hashable, Sendable {
        case angle(Double)
        case quadrature(Double)
    }

    private enum CodingKeys: String, CodingKey {
        case white
        case adapting
        case background
        case surround
        case glare
        case adaptation
    }

    private struct Response: Hashable, Sendable {
        let exponent: Double
        let induction: Double
        let luminance: Double
        let background: Double
        let chroma: Double
        let gain: SIMD3<Double>
        let achromaticWhite: Double
        let surround: Double

        init(white: PerceptualColor, adapting: Double, background: Double, surround: Double, adaptation: Adaptation) {
            let (degree, impact, induction): (Double, Double, Double) =
                switch surround {
                case 0: (0.8, 0.525, 0.8)
                case ..<0.2: (0.9, 0.59, 0.9)
                default: (1, 0.69, 1)
                }
            let stimulus = white.xyz * 100
            let cones = cat16 * stimulus
            let discount: Double =
                switch adaptation {
                case .discounted: 1
                case .partial: min(max(degree * (1 - exp((-adapting - 42) / 92) / 3.6), 0), 1)
                }
            let decay = pow(1 / (5 * adapting + 1), 4)
            luminance = decay * adapting + 0.1 * (1 - decay) * (1 - decay) * cbrt(5 * adapting)
            gain = 1 + (stimulus.y / cones - 1) * discount
            exponent = impact * (1.48 + sqrt(background))
            self.surround = impact
            self.induction = induction
            self.background = 0.725 * pow(max(background, 1e-12), -0.2)
            chroma = pow(1.64 - pow(0.29, background), 0.73)
            achromaticWhite = simd_dot(Self.compress(cones * gain, luminance: luminance), SIMD3(2, 1, 0.05))
        }

        static func compress(_ cones: SIMD3<Double>, luminance: Double) -> SIMD3<Double> {
            let scaled = pow(abs(cones) * (luminance / 100), SIMD3(repeating: 0.42))
            return sign(cones) * scaled * 400 / (scaled + 27.13)
        }

        static func expand(_ response: SIMD3<Double>, luminance: Double) -> SIMD3<Double> {
            let magnitude = abs(response)
            return sign(response) * pow(27.13 * magnitude / (400 - magnitude), SIMD3(repeating: 1 / 0.42)) * (100 / luminance)
        }

        var brightnessWhite: Double { background * achromaticWhite + 4 }

        func hueFactor(_ radians: Double) -> Double { (5e4 / 13) * induction * background * 0.25 * (cos(radians + 2) + 3.8) }

        func eccentricity(_ radians: Double) -> Double {
            let cosines = -0.0582 * cos(radians) - 0.0258 * cos(2 * radians) - 0.1347 * cos(3 * radians) + 0.0289 * cos(4 * radians)
            let sines = -0.1475 * sin(radians) - 0.0308 * sin(2 * radians) + 0.0385 * sin(3 * radians) + 0.0096 * sin(4 * radians)
            return 43 * induction * (cosines + sines + 1)
        }
    }

    public static let sRGB = Self(luminance: 80, ambient: 12.8 / .pi, background: PerceptualColor(gamut: .sRGB, linear: SIMD3(repeating: 0.2)), glare: 0.01)

    public let white: PerceptualColor
    public let adapting: Double
    public let background: Double
    public let surround: Double
    public let glare: Double
    public let adaptation: Adaptation
    private let response: Response

    public init(white: PerceptualColor = .white, adapting: Double, background: Double, surround: Double, glare: Double = 0, adaptation: Adaptation = .partial) {
        self.white = simd_reduce_min(cat16 * white.xyz) > 0 ? white : .white
        self.adapting = adapting > 0 && adapting.isFinite ? adapting : 1
        self.background = background.isFinite ? min(max(background, 0), 1) : 0.2
        self.surround = surround >= 0 && surround.isFinite ? surround : 0
        self.glare = glare.isFinite ? min(max(glare, 0), 1) : 0
        self.adaptation = adaptation
        response = Response(white: self.white, adapting: self.adapting, background: self.background, surround: self.surround, adaptation: adaptation)
    }

    public init(white: PerceptualColor = .white, luminance: Double, ambient: Double, background: PerceptualColor, glare: Double = 0, adaptation: Adaptation = .partial) {
        let relative = background.luminance / (white.luminance > 0 ? white.luminance : 1)
        self.init(white: white, adapting: luminance * relative, background: relative, surround: ambient / luminance, glare: glare, adaptation: adaptation)
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self = try Self(
            white: values.decode(PerceptualColor.self, forKey: .white), adapting: values.decode(Double.self, forKey: .adapting), background: values.decode(Double.self, forKey: .background),
            surround: values.decode(Double.self, forKey: .surround), glare: values.decode(Double.self, forKey: .glare), adaptation: values.decode(Adaptation.self, forKey: .adaptation))
    }

    public func surrounded(by backdrop: PerceptualColor) -> Self {
        let relative = veiled(backdrop).luminance / white.luminance
        return Self(white: white, adapting: background > 0 ? adapting / background * relative : adapting, background: relative, surround: surround, glare: glare, adaptation: adaptation)
    }

    // --- [APPEARANCE]

    public func correlates(of color: PerceptualColor, model: Model = .cam16) -> Correlates {
        let cones = Response.compress(cat16 * (color.xyz * 100) * response.gain, luminance: response.luminance)
        let opponent = SIMD2(cones.x + (cones.z - 12 * cones.y) / 11, (cones.x + cones.y - 2 * cones.z) / 9)
        let radians = atan2(opponent.y, opponent.x)
        let hue = normalizedAngle(radians * 180 / .pi)
        let lightness = signedPower(simd_dot(cones, SIMD3(2, 1, 0.05)) / response.achromaticWhite, response.exponent)
        switch model {
        case .cam16:
            let total = simd_dot(cones, SIMD3(1, 1, 1.05)) + 0.305
            let strength = signedPower(total == 0 ? 0 : response.hueFactor(radians) * simd_length(opponent) / total, 0.9) * response.chroma
            let root = signedPower(lightness, 0.5)
            let luminance = pow(response.luminance, 0.25)
            return Correlates(
                lightness: 100 * lightness, brightness: 4 / response.surround * root * response.brightnessWhite * luminance, chroma: strength * root, colorfulness: strength * root * luminance,
                saturation: 50 * signedPower(response.surround * strength / response.brightnessWhite, 0.5), hue: hue, hueQuadrature: quadrature(of: hue))
        case .hellwig2022:
            let colorfulness = response.eccentricity(radians) * simd_length(opponent)
            let brightness = 2 / response.surround * lightness * response.achromaticWhite
            return Correlates(
                lightness: 100 * lightness, brightness: brightness, chroma: 35 * colorfulness / response.achromaticWhite, colorfulness: colorfulness,
                saturation: brightness == 0 ? 0 : 100 * colorfulness / brightness, hue: hue, hueQuadrature: quadrature(of: hue))
        }
    }

    public func color(_ lightness: Lightness, _ chroma: Chroma, _ hue: Hue, model: Model = .cam16) -> PerceptualColor {
        let luminance = pow(response.luminance, 0.25)
        let relative: Double =
            switch (lightness, model) {
            case (.lightness(let value), _): value / 100
            case (.brightness(let value), .cam16): signedPower(value * response.surround / (4 * response.brightnessWhite * luminance), 2)
            case (.brightness(let value), .hellwig2022): value * response.surround / (2 * response.achromaticWhite)
            }
        let degrees: Double =
            switch hue {
            case .angle(let value): value
            case .quadrature(let value): angle(ofQuadrature: value)
            }
        let radians = degrees * .pi / 180
        let axis = SIMD2(cos(radians), sin(radians))
        let achromatic = response.achromaticWhite * signedPower(relative, 1 / response.exponent)
        let magnitude: Double =
            switch model {
            case .cam16:
                {
                    let root = relative.squareRoot()
                    let strength: Double =
                        switch chroma {
                        case .chroma(let value): value / root
                        case .colorfulness(let value): value / (luminance * root)
                        case .saturation(let value): value * value * response.brightnessWhite / (2500 * response.surround)
                        }
                    let t = signedPower(strength / response.chroma, 10.0 / 9)
                    return 23 * (achromatic + 0.305) * t / (23 * response.hueFactor(radians) + t * simd_dot(axis, SIMD2(11, 108)))
                }()
            case .hellwig2022:
                {
                    let colorfulness: Double =
                        switch chroma {
                        case .chroma(let value): value * response.achromaticWhite / 35
                        case .colorfulness(let value): value
                        case .saturation(let value): value * relative * response.achromaticWhite / (50 * response.surround)
                        }
                    return colorfulness / response.eccentricity(radians)
                }()
            }
        let cones = opponentToResponse * SIMD3(achromatic, magnitude * axis.x, magnitude * axis.y) / 1403
        return relative > 0 ? PerceptualColor(xyz: cat16Inverse * (Response.expand(cones, luminance: response.luminance) / response.gain) / 100) : .black
    }

    public func ucs(of color: PerceptualColor) -> SIMD3<Double> {
        let appearance = correlates(of: color)
        let colorfulness = log(1 + 0.0228 * appearance.colorfulness) / 0.0228
        let radians = appearance.hue * .pi / 180
        return SIMD3(1.7 * appearance.lightness / (1 + 0.007 * appearance.lightness), colorfulness * cos(radians), colorfulness * sin(radians))
    }

    // --- [GLARE]

    public func veiled(_ color: PerceptualColor) -> PerceptualColor { veil(color, ratio: glare / (1 + glare)) }

    public func unveiled(_ color: PerceptualColor) -> PerceptualColor { veil(color, ratio: -glare) }

    public func corresponding(_ color: PerceptualColor) -> PerceptualColor { Self.sRGB.unveiled(veiled(color)) }

    private func veil(_ color: PerceptualColor, ratio: Double) -> PerceptualColor {
        let weights = (color: color.alpha * (1 - ratio), white: white.alpha * ratio)
        let opacity = weights.color + weights.white
        let premultiplied = color.xyz * weights.color + white.xyz * weights.white
        return ratio == 0 ? color : PerceptualColor(xyz: opacity > 0 ? premultiplied / opacity : premultiplied, alpha: opacity, headroom: color.headroom)
    }

    // --- [DISTINCTION]

    public func distance(from source: PerceptualColor, to target: PerceptualColor, method: PerceptualColor.Difference = .ok) -> Double { veiled(source).deltaE(to: veiled(target), method: method) }

    public func step(from source: PerceptualColor, toward target: PerceptualColor, by step: Double) -> PerceptualColor {
        let separation = distance(from: source, to: target)
        return unveiled(veiled(source).mixed(with: veiled(target), ratio: separation > 0 ? step / separation : 0))
    }

    public func wash(_ ink: PerceptualColor, over grounds: [PerceptualColor], minimumDistance: Double) -> PerceptualColor {
        let layers = grounds.map { ground in (ground: ground, seen: veiled(ground)) }
        return firstAccepted(from: 0, to: 1, along: ink.withAlpha) { wash in layers.allSatisfy { layer in layer.seen.deltaE(to: veiled(wash.composited(over: layer.ground))) >= minimumDistance } }
            ?? ink.withAlpha(1)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func signedPower(_ base: Double, _ exponent: Double) -> Double { copysign(pow(abs(base), exponent), base) }

private func quadrature(of hue: Double) -> Double {
    let angle = hue <= uniqueHues[0].angle ? hue + 360 : hue
    let index = min(uniqueHues.lastIndex { unique in unique.angle < angle } ?? 0, uniqueHues.count - 2)
    let (lower, upper) = (uniqueHues[index], uniqueHues[index + 1])
    let travelled = (angle - lower.angle) / lower.eccentricity
    return 100 * (Double(index) + travelled / (travelled + (upper.angle - angle) / upper.eccentricity))
}

private func angle(ofQuadrature quadrature: Double) -> Double {
    let turns = quadrature.isFinite ? normalizedAngle(quadrature * 0.9) / 90 : 0
    let index = min(Int(turns), uniqueHues.count - 2)
    let (lower, upper) = (uniqueHues[index], uniqueHues[index + 1])
    let share = turns - Double(index)
    return (share * (upper.eccentricity * lower.angle - lower.eccentricity * upper.angle) - lower.angle * upper.eccentricity) / (share * (upper.eccentricity - lower.eccentricity) - upper.eccentricity)
}
