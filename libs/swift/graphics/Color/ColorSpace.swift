internal import Algorithms
public import CoreGraphics
internal import Encoding
internal import Foundation
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public enum ColorGamut: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
    case sRGB
    case displayP3
    case rec2020
    case a98RGB
    case proPhoto

    public static let d65Gamuts: [Self] = [.sRGB, .displayP3, .rec2020, .a98RGB]
}

public enum SchemeContrast: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
    case standard
    case high
}

public enum ContrastAlgorithm: String, CaseIterable, Codable, Hashable, Sendable {
    case wcag21
    case apca
}

public enum ColorDifferenceMethod: String, CaseIterable, Codable, Hashable, Sendable {
    case ok
    case cie76
    case cie2000
}

public enum HueInterpolation: String, CaseIterable, Codable, Hashable, Sendable {
    case shorter
    case longer
    case increasing
    case decreasing
    case unconstrained
}

public enum MixColorSpace: String, CaseIterable, Codable, Hashable, Sendable {
    case oklab
    case oklch
    case xyzD65
    case sRGBLinear
    case displayP3Linear
}

public enum LightnessPreference: String, CaseIterable, Codable, Hashable, Sendable {
    case darker
    case lighter
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let powerlessThreshold: Double = 1e-5
private let bisectionSteps: Int = 24
private let wcagLuminanceOffset: Double = 0.05
private let wcagForegroundCrossover = sqrt(wcagLuminanceOffset * (1 + wcagLuminanceOffset)) - wcagLuminanceOffset

let d65WhiteXYZ = SIMD3<Double>(0.9504559270516716, 1.0, 1.0890577507598784)
private let d50WhiteXYZ = SIMD3<Double>(0.9642956764295677, 1.0, 0.8251046025104602)
let extendedLinearDisplayP3Space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
let extendedLinearSRGBSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
private let rec2020Transfer = (alpha: 1.09929682680944, beta: 0.018053968510807)

private let xyzToOklabLMS = simd_double3x3(rows: [
    SIMD3(0.819022437996703, 0.3619062600528904, -0.1288737815209879), SIMD3(0.0329836539323885, 0.9292868615863434, 0.0361446663506424),
    SIMD3(0.0481771893596242, 0.2642395317527308, 0.6335478284694309)
])

private let oklabLMSToXYZ = xyzToOklabLMS.inverse

private let oklabLMSToLab = simd_double3x3(rows: [
    SIMD3(0.210454268309314, 0.7936177747023054, -0.0040720430116193), SIMD3(1.9779985324311684, -2.42859224204858, 0.450593709617411),
    SIMD3(0.0259040424655478, 0.7827717124575296, -0.8086757549230774)
])

private let oklabToLMS = oklabLMSToLab.inverse

private let bradfordD65ToD50 = simd_double3x3(rows: [
    SIMD3(1.0479298208405488, 0.022946793341019088, -0.05019222954313557), SIMD3(0.029627815688159344, 0.990434484573249, -0.01707382502938514),
    SIMD3(-0.009243058152591178, 0.015055144896577895, 0.7518742899580008)
])

private let bradfordD50ToD65 = bradfordD65ToD50.inverse

// --- [MODELS] --------------------------------------------------------------------------

public struct ContrastRequirement: Codable, Hashable, Sendable {
    // --- [PRESETS]

    public static let body = Self(wcag21: 7.0, apca: 75.0)
    public static let text = Self(wcag21: 4.5, apca: 60.0)
    public static let large = Self(wcag21: 3.0, apca: 45.0)
    public static let ui = Self(wcag21: 3.0, apca: 30.0)

    // --- [VALUES]

    public let wcag21: Double?
    public let apca: Double?

    public init(wcag21: Double? = nil, apca: Double? = nil) {
        self.wcag21 = wcag21
        self.apca = apca
    }

    var checks: [(algorithm: ContrastAlgorithm, minimum: Double)] {
        let values: [(ContrastAlgorithm, Double?)] = [(.wcag21, wcag21), (.apca, apca)]
        return values.compactMap { algorithm, minimum in minimum.flatMap { value in value > 0 || !value.isFinite ? (algorithm, value) : nil } }
    }

    public func promoted(for contrast: SchemeContrast) -> Self {
        switch (contrast, self) {
        case (.high, .ui): .large
        case (.high, .large): .text
        case (.high, .text): .body
        default: self
        }
    }
}

public enum ContrastSolution: Hashable, Sendable {
    case solved(PerceptualColor)
    case closest(PerceptualColor, margin: Double)

    public var color: PerceptualColor {
        switch self {
        case .solved(let color), .closest(let color, _): color
        }
    }
}

public struct OKLCHColor: Codable, Hashable, Sendable {
    public let lightness: Double
    public let chroma: Double
    public let hue: Double?
    public let alpha: Double

    public init(lightness: Double, chroma: Double, hue: Double?, alpha: Double = 1.0) {
        self.lightness = lightness.isFinite ? lightness : 0
        self.chroma = chroma.isFinite ? max(0, chroma) : 0
        self.hue = hue.flatMap { angle in angle.isFinite ? constrainAngle(angle) : nil }
        self.alpha = alpha.isFinite ? min(max(alpha, 0), 1) : 1
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        self = try DecodingError.converting(at: decoder.codingPath) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            return try Self(
                lightness: fields.decode(Double.self, forKey: .lightness), chroma: fields.decode(Double.self, forKey: .chroma), hue: fields.decodeIfPresent(Double.self, forKey: .hue),
                alpha: fields.decode(Double.self, forKey: .alpha))
        }
    }
}

public struct PerceptualColor: Codable, Hashable, Sendable {
    // --- [STANDARDS]

    public static let jnd: Double = 0.02
    public static let black = Self(gamut: .sRGB, linear: SIMD3(0, 0, 0))
    public static let white = Self(gamut: .sRGB, linear: SIMD3(1, 1, 1))
    public static let clear = Self(gamut: .sRGB, linear: SIMD3(0, 0, 0), alpha: 0)

    // --- [STORAGE]

    public let xyz: SIMD3<Double>
    public let alpha: Double
    public let headroom: Double?

    public init(xyz: SIMD3<Double>, alpha: Double = 1.0, headroom: Double? = nil) {
        self.xyz = SIMD3(xyz.x.isFinite ? xyz.x : 0, xyz.y.isFinite ? xyz.y : 0, xyz.z.isFinite ? xyz.z : 0)
        self.alpha = alpha.isFinite ? min(max(alpha, 0), 1) : 1
        self.headroom = headroom.flatMap { value in (1...Double(Float.greatestFiniteMagnitude)).contains(value) ? value : nil }
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        self = try DecodingError.converting(at: decoder.codingPath) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            return try Self(xyz: fields.decode(SIMD3<Double>.self, forKey: .xyz), alpha: fields.decode(Double.self, forKey: .alpha), headroom: fields.decodeIfPresent(Double.self, forKey: .headroom))
        }
    }

    public init(oklab: SIMD3<Double>, alpha: Double = 1.0, headroom: Double? = nil) {
        let lmsRoot = oklabToLMS * oklab
        let lms = lmsRoot * lmsRoot * lmsRoot
        self.init(xyz: oklabLMSToXYZ * lms, alpha: alpha, headroom: headroom)
    }

    public init(oklch: OKLCHColor, headroom: Double? = nil) {
        let hueRadians = (oklch.hue ?? 0) * .pi / 180.0
        let a = oklch.chroma * cos(hueRadians)
        let b = oklch.chroma * sin(hueRadians)
        self.init(oklab: SIMD3(oklch.lightness, a, b), alpha: oklch.alpha, headroom: headroom)
    }

    public init(oklchLightness: Double, chroma: Double, hue: Double?, alpha: Double = 1.0, headroom: Double? = nil) {
        self.init(oklch: OKLCHColor(lightness: oklchLightness, chroma: chroma, hue: hue, alpha: alpha), headroom: headroom)
    }

    public init(gamut: ColorGamut, linear: SIMD3<Double>, alpha: Double = 1.0, headroom: Double? = nil) { self.init(xyz: gamut.toXYZMatrix * linear, alpha: alpha, headroom: headroom) }

    public init(gamut: ColorGamut, encoded: SIMD3<Double>, alpha: Double = 1.0, headroom: Double? = nil) {
        self.init(gamut: gamut, linear: gamut.decodeTransfer(encoded), alpha: alpha, headroom: headroom)
    }

    public init?(cgColor: CGColor) {
        let sourceHeadroom = Double(cgColor.contentHeadroom)
        let converted = extendedLinearDisplayP3Space.flatMap { space in cgColor.converted(to: space, intent: .relativeColorimetric, options: nil) }
        switch converted?.components {
        case let components? where components.count == 4:
            self.init(gamut: .displayP3, linear: SIMD3(Double(components[0]), Double(components[1]), Double(components[2])), alpha: cgColor.alpha, headroom: sourceHeadroom)
        default: return nil
        }
    }

    public init?(hex: String) {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        let digits: String? =
            switch body.count {
            case 3: body.map { char in "\(char)\(char)" }.joined() + "FF"
            case 4: body.map { char in "\(char)\(char)" }.joined()
            case 6: body + "FF"
            case 8: body
            default: nil
            }
        let packed = digits.flatMap { hex in hex.allSatisfy { char in char.isASCII && char.isHexDigit } ? UInt32(hex, radix: 16) : nil }
        switch packed {
        case let value?:
            func normalizedByte(at shift: Int) -> Double { Double(UInt8(truncatingIfNeeded: value >> shift)) / Double(UInt8.max) }
            self.init(gamut: .sRGB, encoded: SIMD3(normalizedByte(at: 24), normalizedByte(at: 16), normalizedByte(at: 8)), alpha: normalizedByte(at: 0))
        case nil: return nil
        }
    }

    // --- [CONVERSIONS]

    public static let rec709LuminanceWeights = SIMD3<Double>(0.2126, 0.7152, 0.0722)
    public static let rec709LuminanceWeightsFloat = SIMD3<Float>(0.2126, 0.7152, 0.0722)

    public var luminance: Double { max(xyz.y, 0) }

    public static func relativeLuminance(linearSRGB: SIMD3<Double>) -> Double { simd_dot(linearSRGB, rec709LuminanceWeights) }

    public static func prefersLightForeground(linearSRGB: SIMD3<Double>) -> Bool { relativeLuminance(linearSRGB: simd_clamp(linearSRGB, .zero, .one)) <= wcagForegroundCrossover }

    public var oklab: SIMD3<Double> {
        let lms = xyzToOklabLMS * xyz
        let lmsRoot = SIMD3(cbrt(lms.x), cbrt(lms.y), cbrt(lms.z))
        return oklabLMSToLab * lmsRoot
    }

    public var oklch: OKLCHColor {
        let lab = oklab
        let chroma = hypot(lab.y, lab.z)
        let isAchromatic = chroma <= powerlessThreshold
        let unwrappedHue = atan2(lab.z, lab.y) * 180.0 / .pi
        return OKLCHColor(lightness: lab.x, chroma: isAchromatic ? 0 : chroma, hue: isAchromatic ? nil : constrainAngle(unwrappedHue), alpha: alpha)
    }

    public func linear(_ gamut: ColorGamut) -> SIMD3<Double> { gamut.fromXYZMatrix * xyz }

    public func encoded(_ gamut: ColorGamut) -> SIMD3<Double> { gamut.encodeTransfer(linear(gamut)) }

    public var linearDisplayP3SIMD4: SIMD4<Float> {
        let p3 = linear(.displayP3)
        return SIMD4(Float(p3.x), Float(p3.y), Float(p3.z), Float(alpha))
    }

    public var cgColor: CGColor {
        func extendedColor(_ space: CGColorSpace?, gamut: ColorGamut) -> CGColor? {
            space.flatMap { space in
                let rgb = linear(gamut)
                return CGColor(headroom: Float(headroom ?? 0), colorSpace: space, red: rgb.x, green: rgb.y, blue: rgb.z, alpha: alpha)
            }
        }
        return extendedColor(extendedLinearDisplayP3Space, gamut: .displayP3) ?? extendedColor(extendedLinearSRGBSpace, gamut: .sRGB)
            ?? {
                let srgb = ColorGamut.sRGB.encodeTransfer(sdrLinearSRGB)
                return CGColor(red: srgb.x, green: srgb.y, blue: srgb.z, alpha: alpha)
            }()
    }

    public var hexString: String {
        let clamped = ColorGamut.sRGB.encodeTransfer(sdrLinearSRGB)
        let r = hexByte(clamped.x)
        let g = hexByte(clamped.y)
        let b = hexByte(clamped.z)
        let clampedOpacity: Double = min(max(alpha, 0.0), 1.0)
        let opacityByte = Int((clampedOpacity * 255.0).rounded())
        return opacityByte == 255 ? "#\(r)\(g)\(b)" : "#\(r)\(g)\(b)\(hexByte(Double(opacityByte) / 255.0))"
    }

    // --- [GAMUT]

    public func inGamut(_ gamut: ColorGamut, epsilon: Double = 1e-6) -> Bool {
        let rgb = linear(gamut)
        let lower = -epsilon
        let upper = 1.0 + epsilon
        return rgb.x >= lower && rgb.x <= upper && rgb.y >= lower && rgb.y <= upper && rgb.z >= lower && rgb.z <= upper
    }

    public var gamut: ColorGamut? { ColorGamut.allCases.first { candidate in inGamut(candidate) } }

    public func gamutMapped(to gamut: ColorGamut) -> Self { inGamut(gamut, epsilon: 0) ? self : withOKLCH(in: gamut) }

    // --- [MIXING]

    public func withAlpha(_ opacity: Double) -> Self { Self(xyz: xyz, alpha: opacity, headroom: headroom) }

    public func withOKLCH(lightness: ((Double) -> Double)? = nil, chroma: ((Double) -> Double)? = nil, hue: ((Double?) -> Double?)? = nil, in gamut: ColorGamut? = nil) -> Self {
        switch (lightness, chroma, hue, gamut) {
        case (nil, nil, nil, nil): return self
        default: ()
        }
        let lch = oklch
        let targetGamut = gamut ?? self.gamut ?? .sRGB
        let targetLightness = lightness?(lch.lightness) ?? lch.lightness
        let targetChroma = chroma?(lch.chroma) ?? lch.chroma
        let targetL = targetLightness.isFinite ? min(max(targetLightness, 0.0), 1.0) : 0.0
        let resolvedHue: Double? = hue.map { transform in transform(lch.hue) } ?? lch.hue
        let targetH: Double? = targetChroma.isFinite && targetChroma > powerlessThreshold ? resolvedHue.flatMap { angle in angle.isFinite ? constrainAngle(angle) : nil } : nil
        let targetC = targetH == nil ? 0.0 : targetChroma
        let candidate = Self(oklchLightness: targetL, chroma: targetC, hue: targetH, alpha: alpha, headroom: headroom)
        let fitting = candidate.inGamut(targetGamut, epsilon: 0) ? candidate : nil
        return fitting
            ?? {
                let mappedC = targetH.map { targetGamut.bisectChroma(lightness: targetL, hue: $0, high: targetC) } ?? 0
                let mapped = Self(oklchLightness: targetL, chroma: mappedC, hue: targetH, alpha: alpha)
                return Self(gamut: targetGamut, linear: simd_clamp(mapped.linear(targetGamut), .zero, .one), alpha: alpha, headroom: headroom)
            }()
    }

    public func composited(over backdrop: Self? = nil) -> Self {
        backdrop.map { base in
            let transmitted = base.alpha * (1 - alpha)
            let coverage = base.alpha == 1 ? 1 : alpha + transmitted
            return switch (alpha, transmitted) {
            case (0, 0): .clear
            case (_, 0): self
            case (0, _): base
            default: Self(xyz: (xyz * alpha + base.xyz * transmitted) / coverage, alpha: coverage, headroom: combinedHeadroom(with: base))
            }
        } ?? withAlpha(1)
    }

    public func mixed(with other: Self, ratio: Double = 0.5, in space: MixColorSpace = .oklab, hue hueMode: HueInterpolation = .shorter, premultiplied: Bool = true) -> Self {
        let t = ratio.isNaN ? 0 : min(max(ratio, 0), 1)
        let mixedAlpha = alpha + (other.alpha - alpha) * t
        let metadata = combinedHeadroom(with: other, weightedByAlpha: premultiplied)
        func blendLinear(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> SIMD3<Double> {
            let weights = premultiplied ? ((1 - t) * alpha, t * other.alpha) : (1 - t, t)
            let sum = a * weights.0 + b * weights.1
            return premultiplied && mixedAlpha > 0 ? sum / mixedAlpha : sum
        }
        return switch (t, space) {
        case (0, _): self
        case (1, _): other
        case (_, .xyzD65), (_, .sRGBLinear), (_, .displayP3Linear): Self(xyz: blendLinear(xyz, other.xyz), alpha: mixedAlpha, headroom: metadata)
        case (_, .oklab): Self(oklab: blendLinear(oklab, other.oklab), alpha: mixedAlpha, headroom: metadata)
        case (_, .oklch):
            {
                let start = oklch
                let end = other.oklch
                let channels = blendLinear(SIMD3(start.lightness, start.chroma, 0), SIMD3(end.lightness, end.chroma, 0))
                return Self(oklchLightness: channels.x, chroma: channels.y, hue: interpolateHue(start.hue, end.hue, ratio: t, mode: hueMode), alpha: mixedAlpha, headroom: metadata)
            }()
        }
    }

    // --- [MEASUREMENTS]

    public func deltaE(to other: Self, method: ColorDifferenceMethod = .ok) -> Double {
        switch method {
        case .ok: simd_distance(oklab, other.oklab)
        case .cie76: simd_distance(cieLab, other.cieLab)
        case .cie2000: deltaE2000(to: other)
        }
    }

    public func contrast(against background: Self, backing: Self? = nil, algorithm: ContrastAlgorithm = .wcag21, view: (Self) -> Self = \.self) -> Double? {
        ContrastEvaluation(backdrops: [background], backing: backing, view: view).minimum(algorithm, for: self, view: view)
    }

    public func margin(against backdrops: [Self], requirement: ContrastRequirement, backing: Self? = nil, view: (Self) -> Self = \.self) -> Double {
        ContrastEvaluation(backdrops: backdrops, backing: backing, view: view).margin(for: self, requirement: requirement, view: view)
    }

    public func meetsMinimum(against backdrops: [Self], requirement: ContrastRequirement, backing: Self? = nil, view: (Self) -> Self = \.self) -> Bool {
        margin(against: backdrops, requirement: requirement, backing: backing, view: view) >= 1
    }

    // --- [SOLVING]

    package static func solve(curve: (Double) -> Self, accepts: (Self) -> Bool, from start: Double, to end: Double, steps: Int = bisectionSteps) -> Self? {
        switch curve(start) {
        case let initial where accepts(initial): return initial
        default:
            let endpoint = curve(end)
            return accepts(endpoint)
                ? (0..<steps).reduce((pass: end, fail: start, best: endpoint)) { state, _ in
                    let middle = (state.pass + state.fail) / 2.0
                    let probe = curve(middle)
                    return accepts(probe) ? (pass: middle, fail: state.fail, best: probe) : (pass: state.pass, fail: middle, best: state.best)
                }.best : nil
        }
    }

    public func withContrast(
        against backdrops: [Self], requirement: ContrastRequirement, gamut: ColorGamut? = nil, prefer: LightnessPreference? = nil, backing: Self? = nil, view: (Self) -> Self = \.self
    ) -> ContrastSolution {
        let targetGamut = gamut ?? self.gamut ?? .sRGB
        let evaluation = ContrastEvaluation(backdrops: backdrops, backing: backing, view: view)
        switch gamut {
        case nil where evaluation.margin(for: self, requirement: requirement, view: view) >= 1: return .solved(self)
        default: ()
        }
        let initial = gamutMapped(to: targetGamut)
        let start = min(max(initial.oklch.lightness, 0), 1)
        let destinations: [Double] =
            switch prefer {
            case nil: [0, 1]
            case .darker: [0]
            case .lighter: [1]
            }
        return evaluation.solve(from: start, towards: destinations, landmarks: evaluation.lightnesses, requirement: requirement, view: view) { lightness in
            lightness == start ? initial : withOKLCH(lightness: { _ in lightness }, in: targetGamut)
        }
    }

    // --- [INTERNALS]

    private func combinedHeadroom(with other: Self, weightedByAlpha: Bool = true) -> Double? {
        switch (weightedByAlpha, alpha, other.alpha, headroom, other.headroom) {
        case (true, 0, 0, _, _): nil
        case (true, 0, _, _, let otherHeadroom): otherHeadroom
        case (true, _, 0, let headroom, _): headroom
        case (_, _, _, let headroom?, let otherHeadroom?): max(headroom, otherHeadroom)
        case (_, _, _, let headroom, let otherHeadroom): headroom ?? otherHeadroom
        }
    }

    fileprivate var sdrLinearSRGB: SIMD3<Double> { simd_clamp(linear(.sRGB), .zero, .one) }

    private var cieLab: SIMD3<Double> {
        let adapted = bradfordD65ToD50 * xyz
        func transfer(_ value: Double) -> Double {
            let epsilon = 216.0 / 24389.0
            let kappa = 24389.0 / 27.0
            return value > epsilon ? cbrt(value) : (kappa * value + 16.0) / 116.0
        }
        let fx = transfer(adapted.x / d50WhiteXYZ.x)
        let fy = transfer(adapted.y / d50WhiteXYZ.y)
        let fz = transfer(adapted.z / d50WhiteXYZ.z)
        return SIMD3(116.0 * fy - 16.0, 500.0 * (fx - fy), 200.0 * (fy - fz))
    }

    private func deltaE2000(to sample: Self) -> Double {
        let lab1 = cieLab
        let lab2 = sample.cieLab
        let c1 = hypot(lab1.y, lab1.z)
        let c2 = hypot(lab2.y, lab2.z)
        let cBar = (c1 + c2) / 2.0
        let c7 = pow7(cBar)
        let gFactor = 6_103_515_625.0
        let g = 0.5 * (1.0 - sqrt(c7 / (c7 + gFactor)))
        let aDash1 = (1.0 + g) * lab1.y
        let aDash2 = (1.0 + g) * lab2.y
        let cDash1 = hypot(aDash1, lab1.z)
        let cDash2 = hypot(aDash2, lab2.z)
        func hueDegrees(_ b: Double, _ aDash: Double) -> Double {
            let radians = atan2(b, aDash)
            return aDash == 0 && b == 0 ? 0 : constrainAngle(radians * 180 / .pi)
        }
        let h1 = hueDegrees(lab1.z, aDash1)
        let h2 = hueDegrees(lab2.z, aDash2)
        let deltaL = lab2.x - lab1.x
        let deltaC = cDash2 - cDash1
        let hDiff = h2 - h1
        let hAbs = abs(hDiff)
        let deltaHAngle: Double =
            switch (cDash1 * cDash2 == 0, hAbs <= 180, hDiff > 180) {
            case (true, _, _): 0
            case (false, true, _): hDiff
            case (false, false, true): hDiff - 360
            case (false, false, false): hDiff + 360
            }
        let deltaH = 2.0 * sqrt(cDash2 * cDash1) * sin(deltaHAngle * .pi / 360.0)
        let lDash = (lab1.x + lab2.x) / 2.0
        let cDash = (cDash1 + cDash2) / 2.0
        let cDash7 = pow7(cDash)
        let hSum = h1 + h2
        let hDash: Double =
            switch (cDash1 * cDash2 == 0, hAbs <= 180, hSum < 360) {
            case (true, _, _): hSum
            case (false, true, _): hSum / 2.0
            case (false, false, true): (hSum + 360.0) / 2.0
            case (false, false, false): (hSum - 360.0) / 2.0
            }
        let lSq = (lDash - 50.0) * (lDash - 50.0)
        let sL = 1.0 + (0.015 * lSq) / sqrt(20.0 + lSq)
        let sC = 1.0 + 0.045 * cDash
        let d2r = Double.pi / 180.0
        let t = 1.0 - 0.17 * cos((hDash - 30.0) * d2r) + 0.24 * cos(2.0 * hDash * d2r) + 0.32 * cos((3.0 * hDash + 6.0) * d2r) - 0.20 * cos((4.0 * hDash - 63.0) * d2r)
        let sH = 1.0 + 0.015 * cDash * t
        let deltaTheta = 30.0 * exp(-pow((hDash - 275.0) / 25.0, 2))
        let rC = 2.0 * sqrt(cDash7 / (cDash7 + gFactor))
        let rT = -sin(2.0 * deltaTheta * d2r) * rC
        let termL = deltaL / sL
        let termC = deltaC / sC
        let termH = deltaH / sH
        return sqrt(termL * termL + termC * termC + termH * termH + rT * termC * termH)
    }
}

struct ContrastEvaluation {
    // --- [SURFACES]

    private struct Reading {
        let wcag: Double
        let apca: Double
        let apcaAdapted: SIMD4<Double>

        init(_ color: PerceptualColor) {
            let linear = color.sdrLinearSRGB
            wcag = PerceptualColor.relativeLuminance(linearSRGB: linear)
            let srgb = ColorGamut.sRGB.encodeTransfer(linear)
            let encodedPower = SIMD3(pow(srgb.x, 2.4), pow(srgb.y, 2.4), pow(srgb.z, 2.4))
            let luminance = simd_dot(encodedPower, SIMD3(0.2126729, 0.7151522, 0.0721750))
            apca = luminance >= 0.022 ? luminance : luminance + pow(0.022 - luminance, 1.414)
            apcaAdapted = SIMD4(pow(apca, 0.56), pow(apca, 0.57), pow(apca, 0.65), pow(apca, 0.62))
        }

        func contrast(against background: Self, algorithm: ContrastAlgorithm) -> Double {
            switch algorithm {
            case .wcag21: (max(background.wcag, wcag) + wcagLuminanceOffset) / (min(background.wcag, wcag) + wcagLuminanceOffset)
            case .apca:
                {
                    let response = (background.apca > apca ? background.apcaAdapted.x - apcaAdapted.y : background.apcaAdapted.z - apcaAdapted.w) * 1.14
                    let offset = response > 0 ? response - 0.027 : response + 0.027
                    return abs(background.apca - apca) < 0.0005 || abs(response) < 0.1 ? 0 : offset * 100
                }()
            }
        }

        func isLighter(than background: Self, algorithm: ContrastAlgorithm) -> Bool {
            switch algorithm {
            case .wcag21: wcag > background.wcag
            case .apca: apca > background.apca
            }
        }
    }

    private struct Score {
        let margin: Double
        let isLighter: Bool?

        static let unconstrained = Self(margin: .infinity, isLighter: nil)
    }

    private let surfaces: [(color: PerceptualColor, reading: Reading)]?
    var lightnesses: [Double] { surfaces?.map(\.color.oklch.lightness) ?? [] }

    init(backdrops: [PerceptualColor], backing: PerceptualColor?, view: (PerceptualColor) -> PerceptualColor) {
        let rendered = backdrops.map { backdrop in backing.map { backdrop.composited(over: $0) } ?? backdrop }
        surfaces = rendered.allSatisfy { $0.alpha == 1 } ? rendered.map { color in (color, Reading(view(color))) } : nil
    }

    func minimum(_ algorithm: ContrastAlgorithm, for color: PerceptualColor, absolute: Bool = false, view: (PerceptualColor) -> PerceptualColor) -> Double? {
        reduce(from: .infinity, for: color, view: view) { lowest, foreground, background in
            let measured = foreground.contrast(against: background, algorithm: algorithm)
            return min(lowest, absolute ? abs(measured) : measured)
        }
    }

    func margin(for color: PerceptualColor, requirement: ContrastRequirement, view: (PerceptualColor) -> PerceptualColor) -> Double { score(for: color, checks: requirement.checks, view: view).margin }

    private func score(for color: PerceptualColor, checks: [(algorithm: ContrastAlgorithm, minimum: Double)], view: (PerceptualColor) -> PerceptualColor) -> Score {
        checks.isEmpty
            ? .unconstrained
            : reduce(from: .unconstrained, for: color, view: view) { lowest, foreground, background in
                checks.reduce(lowest) { current, check in
                    let margin = check.minimum.isFinite ? abs(foreground.contrast(against: background, algorithm: check.algorithm)) / check.minimum : 0
                    return margin < current.margin ? Score(margin: margin, isLighter: foreground.isLighter(than: background, algorithm: check.algorithm)) : current
                }
            } ?? Score(margin: 0, isLighter: nil)
    }

    private func reduce<Value>(from initial: Value, for color: PerceptualColor, view: (PerceptualColor) -> PerceptualColor, combine: (Value, Reading, Reading) -> Value) -> Value? {
        surfaces.map { surfaces in
            let opaque = color.alpha == 1 ? Reading(view(color)) : nil
            return surfaces.reduce(initial) { value, surface in combine(value, opaque ?? Reading(view(color.composited(over: surface.color))), surface.reading) }
        }
    }

    // --- [SOLVING]

    private struct Probe {
        let point: Double
        let color: PerceptualColor
        let score: Score

        var margin: Double { score.margin }
    }

    func solve(
        from start: Double, towards destinations: [Double], landmarks: [Double], requirement: ContrastRequirement, view: (PerceptualColor) -> PerceptualColor, curve: (Double) -> PerceptualColor
    ) -> ContrastSolution {
        let checks = requirement.checks
        func probe(_ point: Double) -> Probe {
            let color = curve(point)
            return Probe(point: point, color: color, score: score(for: color, checks: checks, view: view))
        }
        let initial = probe(start)
        switch (initial.margin >= 1, surfaces) {
        case (true, _): return .solved(initial.color)
        case (_, nil): return .closest(initial.color, margin: initial.margin)
        default: ()
        }
        let results: [Probe] = destinations.map { end in
            let range = min(start, end)...max(start, end)
            let regular = (1...12).map { step in start + (end - start) * (Double(step) / 12) }
            let points = (regular + landmarks.filter { range.contains($0) }).uniqued().sorted { left, right in abs(left - start) < abs(right - start) }
            let samples = [initial] + points.filter { $0 != start }.map(probe)
            let searchUntil = samples.first { $0.margin >= 1 }.map { abs($0.point - start) } ?? .infinity
            let polarityPeaks: [(Double, Double)] = samples.adjacentPairs().compactMap { near, far in
                let forward = end > start
                return near.score.isLighter == forward && far.score.isLighter == !forward ? (near.point, far.point) : nil
            }
            let sampledPeaks: [(Double, Double)] = samples.windows(ofCount: 3).compactMap { window in
                let (near, middle, far) = (window[window.startIndex], window[window.startIndex + 1], window[window.startIndex + 2])
                let isPeak = middle.margin >= max(near.margin, far.margin) && middle.margin > min(near.margin, far.margin)
                return isPeak ? (near.point, far.point) : nil
            }
            let localPeaks = (polarityPeaks + sampledPeaks).filter { abs($0.0 - start) < searchUntil }.map { bounds in
                let narrowed = (0..<bisectionSteps).reduce(bounds) { interval, _ in
                    let third = (interval.1 - interval.0) / 3
                    let left = probe(interval.0 + third)
                    let right = probe(interval.1 - third)
                    return left.margin < right.margin ? (left.point, interval.1) : (interval.0, right.point)
                }
                return probe((narrowed.0 + narrowed.1) / 2)
            }
            let all = (samples + localPeaks).sorted { left, right in abs(left.point - start) < abs(right.point - start) }
            let bracket = all.adjacentPairs().first(where: { $0.1.margin >= 1 })
            let passing: Probe? = bracket.map { failed, passed in
                (0..<bisectionSteps).reduce((failed: failed, passed: passed)) { bracket, _ in
                    let middle = probe((bracket.failed.point + bracket.passed.point) / 2)
                    return middle.margin >= 1 ? (bracket.failed, middle) : (middle, bracket.passed)
                }.passed
            }
            return passing ?? all.max { left, right in left.margin < right.margin } ?? initial
        }
        let passes = results.filter { $0.margin >= 1 }
        let closestPass = passes.min { left, right in abs(left.point - start) < abs(right.point - start) }
        let closest = results.max { left, right in left.margin < right.margin } ?? initial
        return closestPass.map { .solved($0.color) } ?? .closest(closest.color, margin: closest.margin)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorGamut {
    private struct Basis: Sendable {
        let toXYZ: simd_double3x3
        let fromXYZ: simd_double3x3
        let lmsToLinear: simd_double3x3

        init(_ matrix: simd_double3x3) {
            toXYZ = matrix
            fromXYZ = matrix.inverse
            lmsToLinear = fromXYZ * oklabLMSToXYZ
        }
    }

    private static let sRGBBasis = Basis(
        simd_double3x3(rows: [
            SIMD3(0.4123907992659595, 0.35758433938387796, 0.1804807884018343), SIMD3(0.21263900587151036, 0.7151686787677559, 0.07219231536073371),
            SIMD3(0.01933081871559185, 0.11919477979462599, 0.9505321522496606)
        ]))
    private static let p3Basis = Basis(
        simd_double3x3(rows: [
            SIMD3(0.48657094864821626, 0.26566769316909294, 0.1982172852343625), SIMD3(0.22897456406974884, 0.6917385218365062, 0.079286914093745), SIMD3(0.0, 0.045113381858902575, 1.0439443689009757)
        ]))
    private static let rec2020Basis = Basis(
        simd_double3x3(rows: [
            SIMD3(0.6369580483012913, 0.14461690358620838, 0.16888097516417205), SIMD3(0.26270021201126703, 0.677998071518871, 0.059301716469861945),
            SIMD3(0.0, 0.028072693049087508, 1.0609850577107909)
        ]))
    private static let a98Basis = Basis(
        simd_double3x3(rows: [
            SIMD3(0.5766690429101308, 0.18555823790654627, 0.18822864623499472), SIMD3(0.29734497525053616, 0.627363566255466, 0.07529145849399789),
            SIMD3(0.027031361386412378, 0.07068885253582714, 0.9913375368376389)
        ]))
    private static let proPhotoBasis = Basis(
        bradfordD50ToD65
            * simd_double3x3(rows: [
                SIMD3(0.7977666449006423, 0.13518129740053308, 0.0313477341283922), SIMD3(0.2880748288194013, 0.711835234241873, 8.993693872564e-5), SIMD3(0.0, 0.0, 0.8251046025104602)
            ]))

    private var basis: Basis {
        switch self {
        case .sRGB: Self.sRGBBasis
        case .displayP3: Self.p3Basis
        case .rec2020: Self.rec2020Basis
        case .a98RGB: Self.a98Basis
        case .proPhoto: Self.proPhotoBasis
        }
    }

    fileprivate var toXYZMatrix: simd_double3x3 { basis.toXYZ }
    fileprivate var fromXYZMatrix: simd_double3x3 { basis.fromXYZ }
    private var lmsToLinearMatrix: simd_double3x3 { basis.lmsToLinear }

    public func convertLinear(_ components: SIMD3<Double>, to destination: Self) -> SIMD3<Double> {
        self == destination ? components : destination.fromXYZMatrix * (toXYZMatrix * components)
    }

    public func decodeTransfer(_ encoded: SIMD3<Double>) -> SIMD3<Double> {
        switch self {
        case .sRGB, .displayP3:
            mapSIMD(encoded) { value in
                let sign = value < 0 ? -1.0 : 1.0
                let magnitude = abs(value)
                return magnitude <= 0.04045 ? value / 12.92 : sign * pow((magnitude + 0.055) / 1.055, 2.4)
            }
        case .rec2020:
            mapSIMD(encoded) { value in
                let sign = value < 0 ? -1.0 : 1.0
                let magnitude = abs(value)
                return magnitude < rec2020Transfer.beta * 4.5 ? value / 4.5 : sign * pow((magnitude + rec2020Transfer.alpha - 1.0) / rec2020Transfer.alpha, 1.0 / 0.45)
            }
        case .a98RGB: mapSIMD(encoded) { value in (value < 0 ? -1.0 : 1.0) * pow(abs(value), 563.0 / 256.0) }
        case .proPhoto:
            mapSIMD(encoded) { value in
                let sign = value < 0 ? -1.0 : 1.0
                let magnitude = abs(value)
                return magnitude <= 16.0 / 512.0 ? value / 16.0 : sign * pow(magnitude, 1.8)
            }
        }
    }

    public func encodeTransfer(_ linear: SIMD3<Double>) -> SIMD3<Double> {
        switch self {
        case .sRGB, .displayP3:
            mapSIMD(linear) { value in
                let sign = value < 0 ? -1.0 : 1.0
                let magnitude = abs(value)
                return magnitude > 0.0031308 ? sign * (1.055 * pow(magnitude, 1.0 / 2.4) - 0.055) : 12.92 * value
            }
        case .rec2020:
            mapSIMD(linear) { value in
                let sign = value < 0 ? -1.0 : 1.0
                let magnitude = abs(value)
                return magnitude > rec2020Transfer.beta ? sign * (rec2020Transfer.alpha * pow(magnitude, 0.45) - (rec2020Transfer.alpha - 1.0)) : 4.5 * value
            }
        case .a98RGB: mapSIMD(linear) { value in (value < 0 ? -1.0 : 1.0) * pow(abs(value), 256.0 / 563.0) }
        case .proPhoto:
            mapSIMD(linear) { value in
                let sign = value < 0 ? -1.0 : 1.0
                let magnitude = abs(value)
                return magnitude >= 1.0 / 512.0 ? sign * pow(magnitude, 1.0 / 1.8) : 16.0 * value
            }
        }
    }

    public var oogChroma: Double {
        switch self {
        case .sRGB: 0.37
        case .displayP3: 0.41
        case .rec2020: 0.52
        case .a98RGB: 0.42
        case .proPhoto: 1.45
        }
    }

    package func findCuspOKLCH(hueDegrees: Double) -> (lightness: Double, chroma: Double) {
        let radians = hueDegrees * .pi / 180.0
        let a = cos(radians)
        let b = sin(radians)
        let coeffs: [(threshold: SIMD2<Double>, poly: (Double, Double, Double, Double, Double), lms: SIMD3<Double>)]? =
            switch self {
            case .sRGB:
                [
                    (SIMD2(-1.8817030993265873, -0.8093650129914302), (1.19086277, 1.76576728, 0.59662641, 0.75515197, 0.56771245), lmsToLinearMatrix.row(0)),
                    (SIMD2(1.8144407988010998, -1.194452667805235), (0.73956515, -0.45954404, 0.08285427, 0.12541073, -0.14503204), lmsToLinearMatrix.row(1)),
                    (SIMD2(0.13110757611180954, 1.813339709266608), (1.35733652, -0.00915799, -1.1513021, -0.50559606, 0.00692167), lmsToLinearMatrix.row(2))
                ]
            case .displayP3:
                [
                    (SIMD2(-1.772343927512981, -0.8207587433674072), (1.1941401817282744, 1.7629811997119493, 0.5958599382477117, 0.7575999740542505, 0.5681684967813678), lmsToLinearMatrix.row(0)),
                    (
                        SIMD2(1.8031987175305495, -1.1932813966558915), (0.7395668192259771, -0.45954279991477065, 0.08285308768965816, 0.1254116495192955, -0.14503290744357106),
                        lmsToLinearMatrix.row(1)
                    ),
                    (
                        SIMD2(0.08970487824467532, 1.9032774657416107), (1.3650944117698118, -0.013962295571040945, -1.1452305089885595, -0.5025987876721942, 0.003174713114731378),
                        lmsToLinearMatrix.row(2)
                    )
                ]
            case .rec2020:
                [
                    (SIMD2(-1.3683489920695084, -0.4666477292401165), (1.2572444967331895, 1.715801757890085, 0.5648732965817461, 0.7950731608663721, 0.5871636339819248), lmsToLinearMatrix.row(0)),
                    (SIMD2(2.0115079619342833, -2.0379095965347), (0.7408775472462948, -0.4586732968366297, 0.081829765825816, 0.12598704592707602, -0.14570327455009213), lmsToLinearMatrix.row(1)),
                    (
                        SIMD2(0.06454093208719812, 2.2970933629671704), (1.3692048443658147, -0.016466673486950332, -1.141978697647362, -0.5010647675396565, 0.001199059854416378),
                        lmsToLinearMatrix.row(2)
                    )
                ]
            case .a98RGB:
                [
                    (SIMD2(-1.591695414425798, -0.8395798483264373), (1.215470987494823, 1.7445423850069868, 0.5911924333317312, 0.774055974979685, 0.5710471573194968), lmsToLinearMatrix.row(0)),
                    (SIMD2(1.8144407988011015, -1.1944526678052378), (0.73956515, -0.45954404, 0.08285427, 0.12541073, -0.14503204), lmsToLinearMatrix.row(1)),
                    (SIMD2(-0.014529428934082126, 2.073564997814519), (1.35733652, -0.00915799, -1.1513021, -0.50559606, 0.00692167), lmsToLinearMatrix.row(2))
                ]
            case .proPhoto: nil
            }
        return coeffs.map { coeffs in
            let ab = SIMD2(a, b)
            let selected = coeffs.dropLast().first { coeff in simd_dot(coeff.threshold, ab) > 1.0 } ?? coeffs[2]
            let (k0, k1, k2, k3, k4) = selected.poly
            let satApprox = k0 + k1 * a + k2 * b + k3 * (a * a) + k4 * a * b
            let slope = oklabToLMS * SIMD3(0.0, a, b)
            let roots = SIMD3<Double>.one + slope * satApprox
            let squared = roots * roots
            let f = simd_dot(selected.lms, squared * roots)
            let f1 = simd_dot(selected.lms, 3.0 * slope * squared)
            let f2 = simd_dot(selected.lms, 6.0 * slope * slope * roots)
            let sCusp = satApprox - (f * f1) / (f1 * f1 - 0.5 * f * f2)
            let lmsRoot = oklabToLMS * SIMD3(1.0, sCusp * a, sCusp * b)
            let rgbAtMax = lmsToLinearMatrix * (lmsRoot * lmsRoot * lmsRoot)
            let lCusp = cbrt(1.0 / rgbAtMax.max())
            return (lightness: lCusp, chroma: lCusp * sCusp)
        } ?? bisectCusp(hueDegrees: hueDegrees)
    }

    public func maximumChroma(lightness: Double, hueDegrees: Double, steps: Int = 20) -> Double { bisectChroma(lightness: lightness, hue: hueDegrees, high: oogChroma, steps: steps) }

    fileprivate func bisectChroma(lightness: Double, hue: Double, high: Double, steps: Int = 20) -> Double {
        (0..<max(steps, 0)).reduce((low: 0.0, high: high)) { bounds, _ in
            let mid = (bounds.low + bounds.high) / 2.0
            let inRange = PerceptualColor(oklchLightness: lightness, chroma: mid, hue: hue).inGamut(self, epsilon: 0)
            return inRange ? (mid, bounds.high) : (bounds.low, mid)
        }.low
    }

    private func bisectCusp(hueDegrees: Double) -> (lightness: Double, chroma: Double) {
        let coarseStep = 1.0 / 65.0
        let coarse = (1...64).map { step -> (lightness: Double, chroma: Double) in
            let lightness = Double(step) * coarseStep
            return (lightness, maximumChroma(lightness: lightness, hueDegrees: hueDegrees, steps: 20))
        }
        let best = coarse.max { lhs, rhs in lhs.chroma < rhs.chroma } ?? (0.5, 0.0)
        let fineSpan = coarseStep * 2.0
        let fineStart = max(best.lightness - coarseStep, 1e-4)
        let fine = (0...16).map { step -> (lightness: Double, chroma: Double) in
            let lightness = min(fineStart + (Double(step) / 16.0) * fineSpan, 1.0 - 1e-4)
            return (lightness, maximumChroma(lightness: lightness, hueDegrees: hueDegrees, steps: 22))
        }
        return fine.max { lhs, rhs in lhs.chroma < rhs.chroma } ?? best
    }
}

extension simd_double3x3 {
    init(rows: [SIMD3<Double>]) { self.init(SIMD3(rows[0].x, rows[1].x, rows[2].x), SIMD3(rows[0].y, rows[1].y, rows[2].y), SIMD3(rows[0].z, rows[1].z, rows[2].z)) }

    fileprivate func row(_ index: Int) -> SIMD3<Double> { SIMD3(self[0][index], self[1][index], self[2][index]) }
}

private func mapSIMD(_ vector: SIMD3<Double>, _ transform: (Double) -> Double) -> SIMD3<Double> { SIMD3(transform(vector.x), transform(vector.y), transform(vector.z)) }

private func pow7(_ value: Double) -> Double {
    let squared = value * value
    return squared * squared * squared * value
}

private func hexByte(_ value: Double) -> String {
    let clamped = min(max(value, 0.0), 1.0)
    let byte = Int((clamped * 255.0).rounded())
    let hex = String(byte, radix: 16, uppercase: false)
    return hex.count == 1 ? "0" + hex : hex
}

package func constrainAngle(_ angle: Double) -> Double {
    let wrapped = angle.truncatingRemainder(dividingBy: 360.0)
    return wrapped < 0 ? wrapped + 360.0 : wrapped
}

package func interpolateHue(_ start: Double?, _ end: Double?, ratio: Double, mode: HueInterpolation) -> Double? {
    start.flatMap { first in
        end.map { second in
            let a = mode == .unconstrained ? first : constrainAngle(first)
            let b = mode == .unconstrained ? second : constrainAngle(second)
            let (adjustedA, adjustedB): (Double, Double) =
                switch (mode, b - a) {
                case (.shorter, let delta) where delta > 180.0: (a + 360.0, b)
                case (.shorter, let delta) where delta < -180.0: (a, b + 360.0)
                case (.longer, let delta) where delta > 0 && delta < 180.0: (a + 360.0, b)
                case (.longer, let delta) where delta > -180.0 && delta <= 0: (a, b + 360.0)
                case (.increasing, let delta) where delta < 0: (a, b + 360.0)
                case (.decreasing, let delta) where delta > 0: (a + 360.0, b)
                default: (a, b)
                }
            return constrainAngle(adjustedA + (adjustedB - adjustedA) * ratio)
        }
    } ?? start ?? end
}
