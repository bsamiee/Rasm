internal import Foundation
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public enum CAMModel: String, CaseIterable, Codable, Hashable, Sendable {
    case cam16
    case hellwig2022
}

public enum AdaptationMode: String, CaseIterable, Codable, Hashable, Sendable {
    case discounted
    case partial
}

public enum SurroundKind: String, CaseIterable, Codable, Hashable, Sendable {
    case dark
    case dim
    case average

    fileprivate var coefficients: (f: Double, c: Double, nc: Double) {
        switch self {
            case .dark: (0.8, 0.525, 0.8)
            case .dim: (0.9, 0.59, 0.9)
            case .average: (1.0, 0.69, 1.0)
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let cat16Matrix = simd_double3x3(
    rows: [
        SIMD3(0.401288, 0.650173, -0.051461),
        SIMD3(-0.250268, 1.204414, 0.045854),
        SIMD3(-0.002079, 0.048952, 0.953127),
    ]
)

private let cat16InverseMatrix = simd_double3x3(
    rows: [
        SIMD3(1.8620678550872327, -1.0112546305316843, 0.14918677544445175),
        SIMD3(0.38752654323613717, 0.6214474419314753, -0.008973985167612518),
        SIMD3(-0.015841498849333856, -0.03412293802851557, 1.0499644368778496),
    ]
)

private let m1Matrix = simd_double3x3(
    rows: [
        SIMD3(460.0, 451.0, 288.0),
        SIMD3(460.0, -891.0, -261.0),
        SIMD3(460.0, -220.0, -6300.0),
    ]
)

private let hueQuadratureTable: [(angle: Double, eccentricity: Double, stop: Double)] = [
    (20.14, 0.8, 0.0),
    (90.0, 0.7, 100.0),
    (164.25, 1.0, 200.0),
    (237.53, 1.2, 300.0),
    (380.14, 0.8, 400.0),
]

// --- [MODELS] --------------------------------------------------------------------------

public struct CAMCorrelates: Codable, Hashable, Sendable {
    public let j: Double
    public let c: Double
    public let h: Double
    public let s: Double
    public let q: Double
    public let m: Double
    public let hueQuadrature: Double

    public init(j: Double, c: Double, h: Double, s: Double, q: Double, m: Double, hueQuadrature: Double) {
        self.j = j
        self.c = c
        self.h = h
        self.s = s
        self.q = q
        self.m = m
        self.hueQuadrature = hueQuadrature
    }
}

public struct CAMInput: Codable, Hashable, Sendable {
    public enum Lightness: Hashable, Codable, Sendable {
        case j(Double)
        case q(Double)
    }

    public enum Chroma: Hashable, Codable, Sendable {
        case c(Double)
        case m(Double)
        case s(Double)
    }

    public enum Hue: Hashable, Codable, Sendable {
        case h(Double)
        case quadrature(Double)
    }

    public let lightness: Lightness
    public let chroma: Chroma
    public let hue: Hue

    public init(lightness: Lightness, chroma: Chroma, hue: Hue) {
        self.lightness = lightness
        self.chroma = chroma
        self.hue = hue
    }

    public init(j: Double, m: Double, h: Double) {
        self.init(lightness: .j(j), chroma: .m(m), hue: .h(h))
    }
}

public struct ViewingConditions: Codable, Hashable, Sendable {
    // --- [PRESETS]

    public static let srgb = Self(
        white: .white,
        luminance: 80.0,
        surround: (64.0 * 0.2) / .pi,
        glare: 0.01,
        background: PerceptualColor(gamut: .sRGB, linear: SIMD3(0.2, 0.2, 0.2)),
    )

    // --- [PROPERTIES]

    public let white: PerceptualColor
    public let adapting: Double
    public let background: Double
    public let surround: Double
    public let glare: Double
    public let adaptation: AdaptationMode
    private let environment: CAMEnvironment

    private enum CodingKeys: String, CodingKey {
        case white, adapting, background, surround, glare, adaptation
    }

    public init(
        white: PerceptualColor,
        adapting: Double,
        background: Double,
        surround: Double,
        glare: Double,
        adaptation: AdaptationMode = .partial,
    ) {
        self.white = white
        self.adapting = adapting > 0 && adapting.isFinite ? adapting : 1.0
        self.background = background.isFinite ? min(max(background, 0), 1) : 0.2
        self.surround = surround >= 0 && surround.isFinite ? surround : 0.0
        self.glare = glare.isFinite ? min(max(glare, 0), 1) : 0.0
        self.adaptation = adaptation
        self.environment = CAMEnvironment(
            white: self.white,
            adapting: self.adapting,
            background: self.background,
            surround: self.surround,
            adaptation: self.adaptation,
        )
    }

    public init(
        white: PerceptualColor,
        luminance: Double,
        surround: Double,
        glare: Double,
        background: PerceptualColor,
        adaptation: AdaptationMode = .partial,
    ) {
        let relative = background.luminance / max(white.luminance, 1e-12)
        self.init(
            white: white,
            adapting: luminance * relative,
            background: relative,
            surround: surround / max(luminance, 1e-12),
            glare: glare,
            adaptation: adaptation,
        )
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            white: values.decode(PerceptualColor.self, forKey: .white),
            adapting: values.decode(Double.self, forKey: .adapting),
            background: values.decode(Double.self, forKey: .background),
            surround: values.decode(Double.self, forKey: .surround),
            glare: values.decode(Double.self, forKey: .glare),
            adaptation: values.decode(AdaptationMode.self, forKey: .adaptation),
        )
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        (lhs.white, lhs.adapting, lhs.background, lhs.surround, lhs.glare, lhs.adaptation) == (rhs.white, rhs.adapting, rhs.background, rhs.surround, rhs.glare, rhs.adaptation)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(white)
        hasher.combine(adapting)
        hasher.combine(background)
        hasher.combine(surround)
        hasher.combine(glare)
        hasher.combine(adaptation)
    }

    // --- [CORRELATES]

    public func correlates(of color: PerceptualColor, model: CAMModel = .cam16) -> CAMCorrelates {
        let xyz100 = color.xyz * 100.0
        return switch model {
            case .cam16: environment.forwardCAM16(xyz100)
            case .hellwig2022: environment.forwardHellwig2022(xyz100)
        }
    }

    public func color(from input: CAMInput, model: CAMModel = .cam16) -> PerceptualColor {
        let xyz100: SIMD3<Double> =
            switch model {
                case .cam16: environment.inverseCAM16(input)
                case .hellwig2022: environment.inverseHellwig2022(input)
            }
        return PerceptualColor(xyz: xyz100 / 100.0, alpha: 1.0)
    }

    // --- [UNIFORM]

    public func ucs(of color: PerceptualColor) -> SIMD3<Double> {
        let cam = correlates(of: color)
        let c1 = 0.007
        let c2 = 0.0228
        let jPrime = (1.0 + 100.0 * c1) * cam.j / (1.0 + c1 * cam.j)
        let mPrime = log(1.0 + c2 * cam.m) / c2
        let radians = cam.h * .pi / 180.0
        return SIMD3(jPrime, mPrime * cos(radians), mPrime * sin(radians))
    }

    public func difference(_ lhs: PerceptualColor, _ rhs: PerceptualColor) -> Double {
        simd_distance(ucs(of: lhs), ucs(of: rhs))
    }

    public var sight: SightModel {
        SightModel(conditions: self)
    }
}

public struct SightModel: Sendable {
    public static let reference = Self(conditions: .srgb)

    public let white: PerceptualColor
    public let glare: Double

    public init(conditions: ViewingConditions) {
        self.white = conditions.white
        self.glare = conditions.glare
    }

    public func seen(_ color: PerceptualColor) -> PerceptualColor {
        veil(color, ratio: glare / (1.0 + glare))
    }

    public func unseen(_ color: PerceptualColor) -> PerceptualColor {
        veil(color, ratio: -glare)
    }

    public func view(_ color: PerceptualColor) -> PerceptualColor {
        Self.reference.unseen(seen(color))
    }

    public func distance(
        from source: PerceptualColor,
        to target: PerceptualColor,
        method: ColorDifferenceMethod = .ok,
    ) -> Double {
        seen(source).deltaE(to: seen(target), method: method)
    }

    public func toward(_ source: PerceptualColor, _ target: PerceptualColor, step: Double) -> PerceptualColor {
        let separation = distance(from: source, to: target)
        let ratio = separation > 0 ? min(max(step / separation, 0), 1) : 0
        return unseen(seen(source).mixed(with: seen(target), ratio: ratio))
    }

    public func wash(
        _ ink: PerceptualColor,
        minimumDistance: Double,
        over grounds: [PerceptualColor],
    ) -> PerceptualColor {
        let seenGrounds = grounds.map { ground in (ground: ground, seen: seen(ground)) }
        return PerceptualColor.solve(
            curve: { alpha in ink.withAlpha(alpha) },
            accepts: { washed in
                seenGrounds.allSatisfy { pair in
                    pair.seen.deltaE(to: seen(washed.composited(over: pair.ground)), method: .ok) >= minimumDistance
                }
            },
            from: 0.0,
            to: 1.0,
        ) ?? ink.withAlpha(1.0)
    }

    private func veil(_ color: PerceptualColor, ratio: Double) -> PerceptualColor {
        guard color.alpha >= 1.0, white.alpha >= 1.0 else {
            let mixedAlpha = color.alpha + (white.alpha - color.alpha) * ratio
            let sum = color.xyz * color.alpha + (white.xyz * white.alpha - color.xyz * color.alpha) * ratio
            return PerceptualColor(xyz: mixedAlpha > 0 ? sum / mixedAlpha : sum, alpha: mixedAlpha)
        }
        let keep = 1.0 - ratio
        return PerceptualColor(xyz: color.xyz * keep + white.xyz * ratio, alpha: 1.0)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private struct CAMEnvironment: Sendable {
    let c: Double
    let nc: Double
    let fl: Double
    let flRoot: Double
    let chromaFactor: Double
    let z: Double
    let nbb: Double
    let ncb: Double
    let dRgb: SIMD3<Double>
    let dRgbInv: SIMD3<Double>
    let whiteResponse: Double
    let achromaticWhite: Double

    init(white: PerceptualColor, adapting: Double, background: Double, surround: Double, adaptation: AdaptationMode) {
        let xyzW = white.xyz * 100.0
        let la = adapting
        let yw = xyzW.y
        let yb = background * yw
        let surroundKind: SurroundKind =
            switch surround {
                case 0: .dark
                case ..<0.2: .dim
                default: .average
            }
        let coeff = surroundKind.coefficients
        self.c = coeff.c
        self.nc = coeff.nc
        let k = 1.0 / (5.0 * la + 1.0)
        let k4 = k * k * k * k
        let flValue = k4 * la + 0.1 * (1.0 - k4) * (1.0 - k4) * cbrt(5.0 * la)
        self.fl = flValue
        self.flRoot = pow(flValue, 0.25)
        let nValue = yb / max(yw, 1e-12)
        self.chromaFactor = pow(1.64 - pow(0.29, nValue), 0.73)
        self.z = 1.48 + sqrt(nValue)
        let nbbValue = 0.725 * pow(max(nValue, 1e-12), -0.2)
        self.nbb = nbbValue
        self.ncb = nbbValue
        let rgbW = cat16Matrix * xyzW
        let d: Double =
            switch adaptation {
                case .discounted: 1.0
                case .partial: max(min(coeff.f * (1.0 - (1.0 / 3.6) * exp((-la - 42.0) / 92.0)), 1.0), 0.0)
            }
        let dRgbValue = SIMD3(
            1.0 + (yw / rgbW.x - 1.0) * d,
            1.0 + (yw / rgbW.y - 1.0) * d,
            1.0 + (yw / rgbW.z - 1.0) * d,
        )
        self.dRgb = dRgbValue
        self.dRgbInv = 1.0 / dRgbValue
        let rgbAW = adaptCAM(rgbW * dRgbValue, fl: flValue)
        self.whiteResponse = 2.0 * rgbAW.x + rgbAW.y + 0.05 * rgbAW.z
        self.achromaticWhite = nbbValue * whiteResponse
    }

    func forwardCAM16(_ xyz100: SIMD3<Double>) -> CAMCorrelates {
        let rgbA = adaptCAM((cat16Matrix * xyz100) * dRgb, fl: fl)
        let a = rgbA.x + (-12.0 * rgbA.y + rgbA.z) / 11.0
        let b = (rgbA.x + rgbA.y - 2.0 * rgbA.z) / 9.0
        let tau = 2.0 * Double.pi
        let hRad = atan2(b, a).truncatingRemainder(dividingBy: tau)
        let normalizedRad = hRad < 0 ? hRad + tau : hRad
        let et = 0.25 * (cos(normalizedRad + 2.0) + 3.8)
        let denom = rgbA.x + rgbA.y + 1.05 * rgbA.z + 0.305
        let t = denom == 0 ? 0.0 : (5e4 / 13.0) * nc * ncb * et * hypot(a, b) / denom
        let alpha = signedPow(t, 0.9) * chromaFactor
        let achromatic = nbb * (2.0 * rgbA.x + rgbA.y + 0.05 * rgbA.z)
        let jRoot = signedPow(achromatic / achromaticWhite, 0.5 * c * z)
        let j = 100.0 * signedPow(jRoot, 2.0)
        let q = (4.0 / c) * jRoot * (achromaticWhite + 4.0) * flRoot
        let chroma = alpha * jRoot
        let colorfulness = chroma * flRoot
        let h = constrainAngle(normalizedRad * 180.0 / .pi)
        let saturation = 50.0 * signedPow((c * alpha) / (achromaticWhite + 4.0), 0.5)
        return CAMCorrelates(
            j: j,
            c: chroma,
            h: h,
            s: saturation,
            q: q,
            m: colorfulness,
            hueQuadrature: computeHueQuadrature(h),
        )
    }

    func inverseCAM16(_ input: CAMInput) -> SIMD3<Double> {
        let isBlack: Bool =
            switch input.lightness {
                case .j(let j): j == 0.0
                case .q(let q): q == 0.0
            }
        guard !isBlack else { return .zero }
        let hDeg: Double =
            switch input.hue {
                case .h(let h): constrainAngle(h)
                case .quadrature(let q): inverseHueQuadrature(q)
            }
        let hRad = hDeg * .pi / 180.0
        let cosH = cos(hRad)
        let sinH = sin(hRad)
        let jRoot: Double =
            switch input.lightness {
                case .j(let j): signedPow(j, 0.5) * 0.1
                case .q(let q): (0.25 * c * q) / ((achromaticWhite + 4.0) * flRoot)
            }
        guard jRoot > 0 else { return .zero }
        let alpha: Double =
            switch input.chroma {
                case .c(let chroma): chroma / jRoot
                case .m(let colorfulness): colorfulness / flRoot / jRoot
                case .s(let saturation): (0.0004 * saturation * saturation * (achromaticWhite + 4.0)) / c
            }
        let t = signedPow(alpha / chromaFactor, 10.0 / 9.0)
        let et = 0.25 * (cos(hRad + 2.0) + 3.8)
        let achromatic = achromaticWhite * signedPow(jRoot, 2.0 / c / z)
        let p1 = (5e4 / 13.0) * nc * ncb * et
        let p2 = achromatic / nbb
        let denom = 23.0 * p1 + t * (11.0 * cosH + 108.0 * sinH)
        let r = denom == 0 ? 0.0 : 23.0 * (p2 + 0.305) * t / denom
        let rgbC = unadaptCAM((m1Matrix * SIMD3(p2, r * cosH, r * sinH)) / 1403.0, fl: fl)
        return cat16InverseMatrix * (rgbC * dRgbInv)
    }

    func forwardHellwig2022(_ xyz100: SIMD3<Double>) -> CAMCorrelates {
        let rgbA = adaptCAM((cat16Matrix * xyz100) * dRgb, fl: fl)
        let a = rgbA.x - 12.0 * rgbA.y / 11.0 + rgbA.z / 11.0
        let b = (rgbA.x + rgbA.y - 2.0 * rgbA.z) / 9.0
        let hr = atan2(b, a)
        let j = 100.0 * signedPow((2.0 * rgbA.x + rgbA.y + 0.05 * rgbA.z) / whiteResponse, c * z)
        let m = 43.0 * nc * hellwigEccentricity(hr) * hypot(a, b)
        let h = constrainAngle(hr * 180.0 / .pi)
        let q = (2.0 / c) * (j / 100.0) * whiteResponse
        let chroma = 35.0 * m / whiteResponse
        let saturation = q == 0 ? 0.0 : 100.0 * m / q
        return CAMCorrelates(
            j: j,
            c: chroma,
            h: h,
            s: saturation,
            q: q,
            m: m,
            hueQuadrature: computeHueQuadrature(h),
        )
    }

    func inverseHellwig2022(_ input: CAMInput) -> SIMD3<Double> {
        let j: Double =
            switch input.lightness {
                case .j(let j): j
                case .q(let q): 100.0 * q * c / (2.0 * whiteResponse)
            }
        let m: Double =
            switch input.chroma {
                case .m(let colorfulness): colorfulness
                case .c(let chroma): chroma * whiteResponse / 35.0
                case .s(let saturation): saturation * (2.0 / c) * (j / 100.0) * whiteResponse / 100.0
            }
        let h: Double =
            switch input.hue {
                case .h(let angle): constrainAngle(angle)
                case .quadrature(let q): inverseHueQuadrature(q)
            }
        let hr = h * .pi / 180.0
        let achromatic = whiteResponse * signedPow(j / 100.0, 1.0 / (c * z))
        let r = m / (43.0 * nc * hellwigEccentricity(hr))
        let rgbA = (m1Matrix * SIMD3(achromatic, r * cos(hr), r * sin(hr))) / 1403.0
        let rgb = unadaptCAM(rgbA, fl: fl) * dRgbInv
        return cat16InverseMatrix * rgb
    }
}

private func signedPow(_ base: Double, _ exponent: Double) -> Double {
    let magnitude = pow(abs(base), exponent)
    return base < 0 ? -magnitude : magnitude
}

private func adaptCAM(_ coords: SIMD3<Double>, fl: Double) -> SIMD3<Double> {
    func channel(_ value: Double) -> Double {
        let x = pow(fl * abs(value) * 0.01, 0.42)
        let signedX = value < 0 ? -x : x
        return (400.0 * signedX) / (x + 27.13)
    }
    return SIMD3(channel(coords.x), channel(coords.y), channel(coords.z))
}

private func unadaptCAM(_ adapted: SIMD3<Double>, fl: Double) -> SIMD3<Double> {
    let constant = (100.0 / fl) * pow(27.13, 1.0 / 0.42)
    func channel(_ value: Double) -> Double {
        let absVal = abs(value)
        let mag = constant * pow(absVal / (400.0 - absVal), 1.0 / 0.42)
        return value < 0 ? -mag : mag
    }
    return SIMD3(channel(adapted.x), channel(adapted.y), channel(adapted.z))
}

private func hellwigEccentricity(_ hRad: Double) -> Double {
    -0.0582 * cos(hRad)
        - 0.0258 * cos(2.0 * hRad)
        - 0.1347 * cos(3.0 * hRad)
        + 0.0289 * cos(4.0 * hRad)
        - 0.1475 * sin(hRad)
        - 0.0308 * sin(2.0 * hRad)
        + 0.0385 * sin(3.0 * hRad)
        + 0.0096 * sin(4.0 * hRad)
        + 1.0
}

private func computeHueQuadrature(_ h: Double) -> Double {
    let wrapped = constrainAngle(h)
    let hp = wrapped <= hueQuadratureTable[0].angle ? wrapped + 360.0 : wrapped
    let index = max(0, min(hueQuadratureTable.count - 2, (hueQuadratureTable.lastIndex { entry in entry.angle < hp } ?? 0)))
    let lower = hueQuadratureTable[index]
    let upper = hueQuadratureTable[index + 1]
    let t = (hp - lower.angle) / lower.eccentricity
    return lower.stop + (100.0 * t) / (t + (upper.angle - hp) / upper.eccentricity)
}

private func inverseHueQuadrature(_ quadrature: Double) -> Double {
    let wrapped = (quadrature.truncatingRemainder(dividingBy: 400.0) + 400.0).truncatingRemainder(dividingBy: 400.0)
    let index = min(hueQuadratureTable.count - 2, Int(floor(0.01 * wrapped)))
    let hp = wrapped.truncatingRemainder(dividingBy: 100.0)
    let lower = hueQuadratureTable[index]
    let upper = hueQuadratureTable[index + 1]
    return constrainAngle(
        (hp * (upper.eccentricity * lower.angle - lower.eccentricity * upper.angle) - 100.0 * lower.angle * upper.eccentricity)
            / (hp * (upper.eccentricity - lower.eccentricity) - 100.0 * upper.eccentricity)
    )
}
