internal import MemberwiseInit
internal import simd

// --- [VALUES] --------------------------------------------------------------------------

private let hueOffset = SIMD2<Double>(cos(2), -sin(2))
private let opponentToResponse = simd_double3x3(rows: [SIMD3(460, 451, 288), SIMD3(460, -891, -261), SIMD3(460, -220, -6300)])
private let uniformScale = (lightness: 0.007, colorfulness: 0.0228)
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

        fileprivate var magnitude: Double {
            switch self {
            case .lightness(let value), .brightness(let value): value
            }
        }
    }

    public enum Chroma: Codable, Hashable, Sendable {
        case chroma(Double)
        case colorfulness(Double)
        case saturation(Double)

        fileprivate var magnitude: Double {
            switch self {
            case .chroma(let value), .colorfulness(let value), .saturation(let value): value
            }
        }
    }

    public enum Hue: Codable, Hashable, Sendable {
        case angle(Double)
        case quadrature(Double)

        fileprivate var axis: SIMD2<Double>? {
            switch self {
            case .angle(let value): value.isFinite ? hueDirection(value) : nil
            case .quadrature(let value): value.isFinite ? hueDirection(hueAngle(ofQuadrature: value)) : nil
            }
        }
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
        let luminanceFourthRoot: Double
        let brightnessScale: Double
        let hueScale: Double
        let chromaScale: Double
        let gain: SIMD3<Double>
        let achromaticWhite: Double
        let surround: Double

        init(white: PerceptualColor, adapting: Double, background: Double, surround: Double, adaptation: Adaptation) {
            let (induction, impact): (Double, Double) =
                switch surround {
                case 0: (0.8, 0.525)
                case ..<0.2: (0.9, 0.59)
                default: (1, 0.69)
                }
            let stimulus = white.xyz * 100
            let cones = ChromaticAdaptation.cat16.toCones * stimulus
            let discount: Double =
                switch adaptation {
                case .discounted: 1
                case .partial: min(max(induction * (1 - exp((-adapting - 42) / 92) / 3.6), 0), 1)
                }
            let illumination = 5 * adapting
            let reciprocal = 1 / (illumination + 1)
            let decay = reciprocal * reciprocal * reciprocal * reciprocal
            let backgroundFactor = 0.725 * pow(max(background, 1e-12), -0.2)
            let root = illumination.isFinite ? cbrt(illumination) : cbrt(adapting) * cbrt(5)
            luminance = decay * adapting + 0.1 * (1 - decay) * (1 - decay) * root
            luminanceFourthRoot = luminance.squareRoot().squareRoot()
            gain = 1 + (stimulus.y / cones - 1) * discount
            exponent = impact * (1.48 + background.squareRoot())
            self.surround = impact
            self.induction = induction
            hueScale = (5e4 / 13) * induction * backgroundFactor * 0.25
            chromaScale = pow(1.64 - pow(0.29, background), 0.73)
            achromaticWhite = simd_dot(Self.compress(cones * gain, luminance: luminance), SIMD3(2, 1, 0.05))
            brightnessScale = 4 / impact * (backgroundFactor * achromaticWhite + 4)
        }

        static func compress(_ cones: SIMD3<Double>, luminance: Double) -> SIMD3<Double> {
            let scaled = pow(abs(cones) * (luminance / 100), SIMD3(repeating: 0.42))
            return sign(cones) * scaled * 400 / (scaled + 27.13)
        }

        func hueFactor(_ axis: SIMD2<Double>) -> Double { hueScale * (simd_dot(axis, hueOffset) + 3.8) }

        func eccentricity(_ axis: SIMD2<Double>) -> Double {
            let twiceCosine = 2 * axis.x
            let second = twiceCosine * axis - SIMD2(1, 0)
            let third = twiceCosine * second - axis
            let fourth = twiceCosine * third - second
            let cosines = SIMD4(axis.x, second.x, third.x, fourth.x)
            let sines = SIMD4(axis.y, second.y, third.y, fourth.y)
            return 43 * induction * (1 + simd_dot(cosines, SIMD4(-0.0582, -0.0258, -0.1347, 0.0289)) + simd_dot(sines, SIMD4(-0.1475, -0.0308, 0.0385, 0.0096)))
        }

        func expand(_ cones: SIMD3<Double>) -> PerceptualColor? {
            let magnitude = abs(cones)
            func stimulus() -> PerceptualColor? {
                let expanded = sign(cones) * pow(27.13 * magnitude / (400 - magnitude), SIMD3(repeating: 1 / 0.42)) * (100 / luminance)
                let xyz = ChromaticAdaptation.cat16.fromCones * (expanded / gain) / 100
                return all(abs(xyz) .<= .greatestFiniteMagnitude) ? PerceptualColor(xyz: xyz) : nil
            }
            return all(magnitude .< 400) ? stimulus() : nil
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
        self.white = Self.stimulus(white)
        self.adapting = adapting > 0 && adapting.isFinite ? adapting : 1
        self.background = background.isFinite ? min(max(background, 0), 1) : 0.2
        self.surround = surround >= 0 && surround.isFinite ? surround : 0
        self.glare = glare.isFinite ? min(max(glare, 0), 1) : 0
        self.adaptation = adaptation
        response = Response(white: self.white, adapting: self.adapting, background: self.background, surround: self.surround, adaptation: adaptation)
    }

    public init(white: PerceptualColor = .white, luminance: Double, ambient: Double, background: PerceptualColor, glare: Double = 0, adaptation: Adaptation = .partial) {
        let relative = background.luminance / Self.stimulus(white).luminance
        self.init(white: white, adapting: luminance * relative, background: relative, surround: ambient / luminance, glare: glare, adaptation: adaptation)
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self = try Self(
            white: values.decode(PerceptualColor.self, forKey: .white), adapting: values.decode(Double.self, forKey: .adapting), background: values.decode(Double.self, forKey: .background),
            surround: values.decode(Double.self, forKey: .surround), glare: values.decode(Double.self, forKey: .glare), adaptation: values.decode(Adaptation.self, forKey: .adaptation))
    }

    public func surrounded(by backdrop: PerceptualColor) -> Self {
        let relative = withGlare(backdrop).luminance / white.luminance
        return Self(white: white, adapting: background > 0 ? adapting / background * relative : adapting, background: relative, surround: surround, glare: glare, adaptation: adaptation)
    }

    private static func stimulus(_ white: PerceptualColor) -> PerceptualColor {
        let cones = ChromaticAdaptation.cat16.toCones * (white.xyz * 100)
        return white.xyz.y > 0 && all(cones .> 0) && all(cones .<= .greatestFiniteMagnitude) ? white : .white
    }

    // --- [APPEARANCE] ------------------------------------------------------------------

    func project(_ color: PerceptualColor, model: Model = .cam16) -> (lightness: Double, axis: SIMD2<Double>, brightness: Double, chroma: Double, colorfulness: Double, saturation: Double) {
        let cones = Response.compress(ChromaticAdaptation.cat16.toCones * (color.xyz * 100) * response.gain, luminance: response.luminance)
        let opponent = SIMD2(cones.x + (cones.z - 12 * cones.y) / 11, (cones.x + cones.y - 2 * cones.z) / 9)
        let radius = hypot(opponent.x, opponent.y)
        let axis = radius == 0 ? SIMD2(1, 0) : opponent / radius
        let relative = signedPower(simd_dot(cones, SIMD3(2, 1, 0.05)) / response.achromaticWhite, response.exponent)
        let lightness = 100 * relative
        switch model {
        case .cam16:
            let total = simd_dot(cones, SIMD3(1, 1, 1.05)) + 0.305
            let root = copysign(abs(relative).squareRoot(), relative)
            let strength = signedPower(total == 0 ? 0 : response.hueFactor(axis) * radius / total, 0.9) * response.chromaScale
            let chroma = strength * root
            let saturation = strength / response.brightnessScale
            return (
                lightness, axis, response.brightnessScale * root * response.luminanceFourthRoot, chroma, chroma * response.luminanceFourthRoot, 100 * copysign(abs(saturation).squareRoot(), saturation)
            )
        case .hellwig2022:
            let colorfulness = response.eccentricity(axis) * radius
            let brightness = 2 / response.surround * relative * response.achromaticWhite
            return (lightness, axis, brightness, 35 * colorfulness / response.achromaticWhite, colorfulness, brightness == 0 ? 0 : 100 * colorfulness / brightness)
        }
    }

    public func correlates(of color: PerceptualColor, model: Model = .cam16) -> Correlates {
        let stimulus = project(color, model: model)
        let hue = normalizedAngle(atan2(stimulus.axis.y, stimulus.axis.x) * 180 / .pi)
        return Correlates(
            lightness: stimulus.lightness, brightness: stimulus.brightness, chroma: stimulus.chroma, colorfulness: stimulus.colorfulness, saturation: stimulus.saturation, hue: hue,
            hueQuadrature: quadrature(of: hue))
    }

    public func color(_ lightness: Lightness, _ chroma: Chroma, _ hue: Hue, model: Model = .cam16, in gamut: Gamut? = nil) -> PerceptualColor? {
        hue.axis.flatMap { axis in inverted(lightness, chroma, axis: axis, model: model, in: gamut) }
    }

    public func ucs(of color: PerceptualColor) -> SIMD3<Double> {
        let stimulus = project(color)
        let scaled = (1 + 100 * uniformScale.lightness) * stimulus.lightness / (1 + uniformScale.lightness * stimulus.lightness)
        let radius = log1p(uniformScale.colorfulness * stimulus.colorfulness) / uniformScale.colorfulness
        return SIMD3(scaled, radius * stimulus.axis.x, radius * stimulus.axis.y)
    }

    public func color(ucs: SIMD3<Double>, in gamut: Gamut? = nil) -> PerceptualColor? {
        let lightness = ucs.x / (1 + uniformScale.lightness * (100 - ucs.x))
        let radius = hypot(ucs.y, ucs.z)
        let scaled = uniformScale.colorfulness * radius
        let colorfulness = scaled == 0 ? radius : expm1(scaled) / uniformScale.colorfulness
        let axis = radius == 0 ? SIMD2(1, 0) : SIMD2(ucs.y, ucs.z) / radius
        return inverted(.lightness(lightness), .colorfulness(colorfulness), axis: axis, in: gamut)
    }

    func inverted(_ lightness: Lightness, _ chroma: Chroma, axis: SIMD2<Double>, model: Model = .cam16, in gamut: Gamut?) -> PerceptualColor? {
        switch (lightness.magnitude, chroma.magnitude) {
        case (0, 0): return .black
        case (let level, let strength) where level > 0 && level.isFinite && (0..<Double.infinity).contains(strength): break
        default: return nil
        }
        let relative: Double
        switch (lightness, model) {
        case (.lightness(let value), _): relative = value / 100
        case (.brightness(let value), .cam16):
            let root = value / (response.brightnessScale * response.luminanceFourthRoot)
            relative = root * root
        case (.brightness(let value), .hellwig2022): relative = value * response.surround / (2 * response.achromaticWhite)
        }
        let achromatic = response.achromaticWhite * pow(relative, 1 / response.exponent)
        func fitted(_ strength: Double, radius: (Double) -> Double?) -> PerceptualColor? {
            func color(_ value: Double) -> PerceptualColor? {
                let distance = achromatic > 0 ? radius(value) : nil
                return distance.flatMap { magnitude in
                    let opponent = axis * magnitude
                    return response.expand(opponentToResponse * SIMD3(achromatic, opponent.x, opponent.y) / 1403)
                }
            }
            switch gamut {
            case nil: return color(strength)
            case let gamut?:
                lazy var neutral = color(0)
                let reachable = firstAccepted(from: strength, to: 0) { value in
                    value == 0 ? neutral : color(value)
                } where: { candidate in
                    candidate?.inGamut(gamut) == true
                }
                return (reachable ?? neutral)?.gamutMapped(to: gamut)
            }
        }
        switch model {
        case .cam16:
            let root = relative.squareRoot()
            let strength: Double =
                switch chroma {
                case .chroma(let value): value / root
                case .colorfulness(let value): value / (response.luminanceFourthRoot * root)
                case .saturation(let value): value * value * response.brightnessScale / 10_000
                }
            let factor = 23 * response.hueFactor(axis)
            let slope = simd_dot(axis, SIMD2(11, 108))
            return fitted(strength) { value in
                let t = pow(value / response.chromaScale, 10.0 / 9)
                let divisor = factor.addingProduct(t, slope)
                return divisor > 0 && divisor.isFinite ? 23 * (achromatic + 0.305) * t / divisor : nil
            }
        case .hellwig2022:
            let colorfulness: Double =
                switch chroma {
                case .chroma(let value): value * response.achromaticWhite / 35
                case .colorfulness(let value): value
                case .saturation(let value): value * relative * response.achromaticWhite / (50 * response.surround)
                }
            let eccentricity = response.eccentricity(axis)
            return fitted(colorfulness) { $0 / eccentricity }
        }
    }

    // --- [GLARE] -----------------------------------------------------------------------

    private var glareTerms: (veil: Double, scale: Double)? { glare > 0 ? (glare * white.alpha, 1 + glare) : nil }

    public func withGlare(_ color: PerceptualColor) -> PerceptualColor {
        glareTerms.map { veil, scale in
            let total = color.alpha + veil
            let xyz = total > 0 ? (color.xyz * color.alpha).addingProduct(white.xyz, veil) / total : .zero
            return PerceptualColor(xyz: xyz, alpha: total / scale, headroom: color.headroom)
        } ?? color
    }

    public func withoutGlare(_ color: PerceptualColor) -> PerceptualColor {
        glareTerms.map { veil, scale in
            let residual = color.alpha == (1 + veil) / scale ? 1 : (-veil).addingProduct(scale, color.alpha)
            let visible = color.alpha > veil / scale && residual > 0
            let xyz = visible ? color.xyz.addingProduct(color.xyz - white.xyz, veil / residual) : .zero
            return PerceptualColor(xyz: xyz, alpha: visible ? residual : 0, headroom: color.headroom)
        } ?? color
    }

    public func corresponding(_ color: PerceptualColor) -> PerceptualColor {
        let display = Self.sRGB
        return (glare, white.xyz, white.alpha) == (display.glare, display.white.xyz, display.white.alpha) ? color : display.withoutGlare(withGlare(color))
    }

    // --- [DISTINCTION] -----------------------------------------------------------------

    public func distance(from source: PerceptualColor, to target: PerceptualColor, method: PerceptualColor.Difference = .ok) -> Double {
        withGlare(source).deltaE(to: withGlare(target), method: method)
    }

    public func step(from source: PerceptualColor, toward target: PerceptualColor, by step: Double, premultiplied: Bool = true) -> PerceptualColor {
        let (start, end) = (withGlare(source), withGlare(target))
        let separation = start.deltaE(to: end)
        let ratio = separation > 0 ? step / separation : 0
        return switch ratio {
        case 1...: target
        case let share where share > 0: withoutGlare(start.mixed(with: end, ratio: share, premultiplied: premultiplied))
        default: source
        }
    }

    public func overlay(_ ink: PerceptualColor, over surfaces: [PerceptualColor], minimumDistance: Double) -> PerceptualColor {
        let layers = surfaces.map { surface in (surface: surface, seen: withGlare(surface).oklab) }
        return firstAccepted(from: 0, to: 1, along: ink.withAlpha) { overlay in
            layers.allSatisfy { layer in simd_distance(layer.seen, withGlare(overlay.composited(over: layer.surface)).oklab) >= minimumDistance }
        } ?? ink.withAlpha(1)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func signedPower(_ base: Double, _ exponent: Double) -> Double { copysign(pow(abs(base), exponent), base) }

private func quadrature(of hue: Double) -> Double {
    let angle = hue <= uniqueHues[0].angle ? hue + 360 : hue
    let index = min(uniqueHues.lastIndex { unique in unique.angle < angle } ?? 0, uniqueHues.count - 2)
    let (lower, upper) = (uniqueHues[index], uniqueHues[index + 1])
    let distances = SIMD2(angle - lower.angle, upper.angle - angle) / SIMD2(lower.eccentricity, upper.eccentricity)
    return 100 * (Double(index) + distances.x / distances.sum())
}

private func hueAngle(ofQuadrature quadrature: Double) -> Double {
    let turns = normalizedAngle(quadrature, turn: 400) / 100
    let index = min(Int(turns), uniqueHues.count - 2)
    let (lower, upper) = (uniqueHues[index], uniqueHues[index + 1])
    let share = turns - Double(index)
    let weights = SIMD2((1 - share) * upper.eccentricity, share * lower.eccentricity)
    return simd_dot(weights, SIMD2(lower.angle, upper.angle)) / weights.sum()
}
