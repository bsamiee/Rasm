public import CoreGraphics
internal import Foundation
public import simd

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

private let d65WhiteXYZ = SIMD3<Double>(0.9504559270516716, 1.0, 1.0890577507598784)
private let d50WhiteXYZ = SIMD3<Double>(0.9642956764295677, 1.0, 0.8251046025104602)
package let extendedLinearDisplayP3Space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
private let rec2020Transfer = (alpha: 1.09929682680944, beta: 0.018053968510807)

private let xyzToOklabLMS = simd_double3x3(
    rows: [
        SIMD3(0.819022437996703, 0.3619062600528904, -0.1288737815209879),
        SIMD3(0.0329836539323885, 0.9292868615863434, 0.0361446663506424),
        SIMD3(0.0481771893596242, 0.2642395317527308, 0.6335478284694309),
    ]
)

private let oklabLMSToXYZ = simd_double3x3(
    rows: [
        SIMD3(1.2268798758459243, -0.5578149944602171, 0.2813910456659647),
        SIMD3(-0.0405757452148008, 1.112286803280317, -0.0717110580655164),
        SIMD3(-0.0763729366746601, -0.4214933324022432, 1.5869240198367816),
    ]
)

private let oklabLMSToLab = simd_double3x3(
    rows: [
        SIMD3(0.210454268309314, 0.7936177747023054, -0.0040720430116193),
        SIMD3(1.9779985324311684, -2.42859224204858, 0.450593709617411),
        SIMD3(0.0259040424655478, 0.7827717124575296, -0.8086757549230774),
    ]
)

private let oklabToLMS = simd_double3x3(
    rows: [
        SIMD3(1.0, 0.3963377773761749, 0.2158037573099136),
        SIMD3(1.0, -0.1055613458156586, -0.0638541728258133),
        SIMD3(1.0, -0.0894841775298119, -1.2914855480194092),
    ]
)

private let bradfordD65ToD50 = simd_double3x3(
    rows: [
        SIMD3(1.0479298208405488, 0.022946793341019088, -0.05019222954313557),
        SIMD3(0.029627815688159344, 0.990434484573249, -0.01707382502938514),
        SIMD3(-0.009243058152591178, 0.015055144896577895, 0.7518742899580008),
    ]
)

private let bradfordD50ToD65 = simd_double3x3(
    rows: [
        SIMD3(0.9554734527042182, -0.023098536874261423, 0.0632593086610217),
        SIMD3(-0.028369706963208136, 1.0099954580058226, 0.021041398966943008),
        SIMD3(0.012314001688319899, -0.020507696433477912, 1.3303659366080753),
    ]
)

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

    package var checks: [(algorithm: ContrastAlgorithm, minimum: Double)] {
        [
            wcag21.map { minimum in (.wcag21, minimum) },
            apca.map { minimum in (.apca, minimum) },
        ].compactMap(\.self)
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

public struct OKLCHColor: Codable, Hashable, Sendable {
    public let lightness: Double
    public let chroma: Double
    public let hue: Double?
    public let alpha: Double

    public init(lightness: Double, chroma: Double, hue: Double?, alpha: Double = 1.0) {
        self.lightness = lightness.isFinite ? min(max(lightness, 0), 1) : 0
        self.chroma = chroma.isFinite ? max(0, chroma) : 0
        self.hue = hue.flatMap { angle in angle.isFinite ? constrainAngle(angle) : nil }
        self.alpha = alpha.isFinite ? min(max(alpha, 0), 1) : 1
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

    public init(xyz: SIMD3<Double>, alpha: Double = 1.0) {
        self.xyz = SIMD3(
            xyz.x.isFinite ? xyz.x : 0,
            xyz.y.isFinite ? xyz.y : 0,
            xyz.z.isFinite ? xyz.z : 0,
        )
        self.alpha = alpha.isFinite ? min(max(alpha, 0), 1) : 1
    }

    public init(oklab: SIMD3<Double>, alpha: Double = 1.0) {
        let lmsRoot = oklabToLMS * oklab
        let lms = lmsRoot * lmsRoot * lmsRoot
        self.init(xyz: oklabLMSToXYZ * lms, alpha: alpha)
    }

    public init(oklch: OKLCHColor) {
        let hueRadians = (oklch.hue ?? 0) * .pi / 180.0
        let a = oklch.chroma * cos(hueRadians)
        let b = oklch.chroma * sin(hueRadians)
        self.init(oklab: SIMD3(oklch.lightness, a, b), alpha: oklch.alpha)
    }

    public init(oklchLightness: Double, chroma: Double, hue: Double?, alpha: Double = 1.0) {
        self.init(oklch: OKLCHColor(lightness: oklchLightness, chroma: chroma, hue: hue, alpha: alpha))
    }

    public init(gamut: ColorGamut, linear: SIMD3<Double>, alpha: Double = 1.0) {
        self.init(xyz: gamut.toXYZMatrix * linear, alpha: alpha)
    }

    public init(gamut: ColorGamut, encoded: SIMD3<Double>, alpha: Double = 1.0) {
        self.init(gamut: gamut, linear: gamut.decodeTransfer(encoded), alpha: alpha)
    }

    public init?(cgColor: CGColor) {
        guard let space = extendedLinearDisplayP3Space,
            let converted = cgColor.converted(to: space, intent: .relativeColorimetric, options: nil),
            let components = converted.components,
            components.count >= 4
        else { return nil }
        self.init(
            gamut: .displayP3,
            linear: SIMD3(Double(components[0]), Double(components[1]), Double(components[2])),
            alpha: Double(components[3]),
        )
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
        guard let digits, let packed = UInt32(digits, radix: 16) else { return nil }
        let red = Double((packed >> 24) & 0xFF) / 255.0
        let green = Double((packed >> 16) & 0xFF) / 255.0
        let blue = Double((packed >> 8) & 0xFF) / 255.0
        let opacity = Double(packed & 0xFF) / 255.0
        self.init(gamut: .sRGB, encoded: SIMD3(red, green, blue), alpha: opacity)
    }

    // --- [CONVERSIONS]

    public var luminance: Double {
        max(xyz.y, 0)
    }

    public static func relativeLuminance(linearSRGB: SIMD3<Double>) -> Double {
        simd_dot(linearSRGB, SIMD3(0.2126, 0.7152, 0.0722))
    }

    public static func prefersLightForeground(linearSRGB: SIMD3<Double>) -> Bool {
        relativeLuminance(linearSRGB: linearSRGB) <= 0.179
    }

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
        return OKLCHColor(
            lightness: lab.x,
            chroma: isAchromatic ? 0 : chroma,
            hue: isAchromatic ? nil : constrainAngle(unwrappedHue),
            alpha: alpha,
        )
    }

    public func linear(_ gamut: ColorGamut) -> SIMD3<Double> {
        gamut.fromXYZMatrix * xyz
    }

    public func encoded(_ gamut: ColorGamut) -> SIMD3<Double> {
        gamut.encodeTransfer(linear(gamut))
    }

    public var linearDisplayP3SIMD4: SIMD4<Float> {
        let p3 = linear(.displayP3)
        return SIMD4(Float(p3.x), Float(p3.y), Float(p3.z), Float(alpha))
    }

    public var cgColor: CGColor {
        let p3 = linear(.displayP3)
        if let space = extendedLinearDisplayP3Space,
            let color = unsafe CGColor(colorSpace: space, components: [CGFloat(p3.x), CGFloat(p3.y), CGFloat(p3.z), CGFloat(alpha)])
        {
            return color
        }
        let srgb = linear(.sRGB)
        return CGColor(red: CGFloat(srgb.x), green: CGFloat(srgb.y), blue: CGFloat(srgb.z), alpha: CGFloat(alpha))
    }

    public var hexString: String {
        let clamped = simd_clamp(encoded(.sRGB), SIMD3.zero, SIMD3.one)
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

    public var gamut: ColorGamut? {
        ColorGamut.allCases.first { candidate in inGamut(candidate) }
    }

    public func gamutMapped(to gamut: ColorGamut) -> Self {
        inGamut(gamut, epsilon: 0) ? self : withOKLCH(in: gamut)
    }

    // --- [MIXING]

    public func withAlpha(_ opacity: Double) -> Self {
        Self(xyz: xyz, alpha: opacity)
    }

    public func withOKLCH(
        lightness: ((Double) -> Double)? = nil,
        chroma: ((Double) -> Double)? = nil,
        hue: ((Double?) -> Double?)? = nil,
        in gamut: ColorGamut? = nil,
    ) -> Self {
        let lch = oklch
        let targetGamut = gamut ?? self.gamut ?? .sRGB
        let targetLightness = lightness?(lch.lightness) ?? lch.lightness
        let targetChroma = chroma?(lch.chroma) ?? lch.chroma
        let targetL = targetLightness.isFinite ? min(max(targetLightness, 0.0), 1.0) : 0.0
        let resolvedHue: Double? = hue.map { transform in transform(lch.hue) } ?? lch.hue
        let targetH: Double? =
            targetChroma.isFinite && targetChroma > powerlessThreshold
            ? resolvedHue.flatMap { angle in angle.isFinite ? constrainAngle(angle) : nil }
            : nil
        let targetC = targetH == nil ? 0.0 : targetChroma
        let candidate = Self(oklchLightness: targetL, chroma: targetC, hue: targetH, alpha: alpha)
        guard !candidate.inGamut(targetGamut, epsilon: 0) else { return candidate }
        let mappedC = targetH.map { angle in targetGamut.bisectChroma(lightness: targetL, hue: angle, high: targetC) } ?? 0.0
        let mapped = Self(oklchLightness: targetL, chroma: mappedC, hue: targetH, alpha: alpha)
        let clipped = simd_clamp(mapped.linear(targetGamut), SIMD3.zero, SIMD3.one)
        return Self(gamut: targetGamut, linear: clipped, alpha: alpha)
    }

    public func composited(over backdrop: Self? = nil) -> Self {
        guard let backdrop, alpha < 1 else { return withAlpha(1) }
        guard alpha > 0 else { return backdrop.withAlpha(1) }
        let keep = 1.0 - alpha
        let baseRGB = backdrop.encoded(.sRGB)
        let foreRGB = encoded(.sRGB)
        return Self(gamut: .sRGB, encoded: baseRGB * keep + foreRGB * alpha, alpha: 1.0)
    }

    public func mixed(
        with other: Self,
        ratio: Double = 0.5,
        in space: MixColorSpace = .oklab,
        hue hueMode: HueInterpolation = .shorter,
        premultiplied: Bool = true,
    ) -> Self {
        let t = min(max(ratio, 0), 1)
        let mixedAlpha = alpha + (other.alpha - alpha) * t
        func blendLinear(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> SIMD3<Double> {
            guard premultiplied else { return a + (b - a) * t }
            let sum = a * alpha + (b * other.alpha - a * alpha) * t
            return mixedAlpha > 0 ? sum / mixedAlpha : sum
        }
        switch space {
            case .xyzD65:
                return Self(xyz: blendLinear(xyz, other.xyz), alpha: mixedAlpha)
            case .sRGBLinear:
                return Self(gamut: .sRGB, linear: blendLinear(linear(.sRGB), other.linear(.sRGB)), alpha: mixedAlpha)
            case .displayP3Linear:
                return Self(gamut: .displayP3, linear: blendLinear(linear(.displayP3), other.linear(.displayP3)), alpha: mixedAlpha)
            case .oklab:
                return Self(oklab: blendLinear(oklab, other.oklab), alpha: mixedAlpha)
            case .oklch:
                let start = oklch
                let end = other.oklch
                let l1 = premultiplied ? start.lightness * alpha : start.lightness
                let l2 = premultiplied ? end.lightness * other.alpha : end.lightness
                let c1 = premultiplied ? start.chroma * alpha : start.chroma
                let c2 = premultiplied ? end.chroma * other.alpha : end.chroma
                let targetLightness = l1 + (l2 - l1) * t
                let targetChroma = c1 + (c2 - c1) * t
                let l = premultiplied && mixedAlpha > 0 ? targetLightness / mixedAlpha : targetLightness
                let c = premultiplied && mixedAlpha > 0 ? targetChroma / mixedAlpha : targetChroma
                let h = interpolateHue(start.hue, end.hue, ratio: t, mode: hueMode)
                return Self(oklchLightness: l, chroma: c, hue: h, alpha: mixedAlpha)
        }
    }

    // --- [MEASUREMENTS]

    public func deltaE(to other: Self, method: ColorDifferenceMethod = .ok) -> Double {
        switch method {
            case .ok:
                simd_distance(oklab, other.oklab)
            case .cie76:
                simd_distance(cieLab, other.cieLab)
            case .cie2000:
                deltaE2000(to: other)
        }
    }

    public func contrast(
        against background: Self,
        algorithm: ContrastAlgorithm = .wcag21,
        view: (Self) -> Self = \.self,
    ) -> Double {
        let base = background.withAlpha(1)
        let viewedBackground = view(base)
        let fg = alpha == 1 ? self : composited(over: base)
        let viewedForeground = view(fg)
        switch algorithm {
            case .wcag21:
                let bgLum = viewedBackground.luminance
                let fgLum = viewedForeground.luminance
                return fgLum > bgLum
                    ? (fgLum + wcagLuminanceOffset) / (bgLum + wcagLuminanceOffset)
                    : (bgLum + wcagLuminanceOffset) / (fgLum + wcagLuminanceOffset)
            case .apca:
                let bgY = viewedBackground.apcaSoftY
                let fgY = viewedForeground.apcaSoftY
                let response = (bgY > fgY ? pow(bgY, 0.56) - pow(fgY, 0.57) : pow(bgY, 0.65) - pow(fgY, 0.62)) * 1.14
                let offset = response > 0 ? response - 0.027 : response + 0.027
                return abs(bgY - fgY) < 0.0005 || abs(response) < 0.1 ? 0 : offset * 100.0
        }
    }

    public func margin(
        against backdrops: [Self],
        requirement: ContrastRequirement,
        view: (Self) -> Self = \.self,
    ) -> Double {
        let checks = requirement.checks
        guard !checks.isEmpty, !backdrops.isEmpty else { return .infinity }
        let viewedSelf: Self? = alpha == 1 ? view(self) : nil
        return
            backdrops
            .map { backdrop in
                let base = backdrop.withAlpha(1)
                let viewedBg = view(base)
                let viewedFg = viewedSelf ?? view(composited(over: base))
                return
                    checks
                    .map { algorithm, minimum in
                        let measured = viewedFg.contrast(against: viewedBg, algorithm: algorithm)
                        return (algorithm == .wcag21 ? measured : abs(measured)) / minimum
                    }
                    .min() ?? .infinity
            }
            .min() ?? .infinity
    }

    public func meetsMinimum(
        against backdrops: [Self],
        requirement: ContrastRequirement,
        view: (Self) -> Self = \.self,
    ) -> Bool {
        margin(against: backdrops, requirement: requirement, view: view) >= 1.0
    }

    // --- [SOLVING]

    public static func solve(
        curve: (Double) -> Self,
        accepts: (Self) -> Bool,
        from start: Double,
        to end: Double,
    ) -> Self? {
        let initial = curve(start)
        if accepts(initial) { return initial }
        let extreme = curve(end)
        guard accepts(extreme) else { return nil }
        return (0..<bisectionSteps).reduce((pass: end, fail: start, best: extreme)) { state, _ in
            let middle = (state.pass + state.fail) / 2.0
            let probe = curve(middle)
            return accepts(probe)
                ? (pass: middle, fail: state.fail, best: probe)
                : (pass: state.pass, fail: middle, best: state.best)
        }.best
    }

    public func withContrast(
        against backdrops: [Self],
        requirement: ContrastRequirement,
        gamut: ColorGamut? = nil,
        prefer: LightnessPreference? = nil,
        view: (Self) -> Self = \.self,
    ) -> Self {
        let start = oklch.lightness
        let targetGamut = gamut ?? self.gamut ?? .sRGB
        let curve: (Double) -> Self = { lightness in
            withOKLCH(lightness: { _ in lightness }, in: targetGamut)
        }
        let extremes: [Double] =
            switch prefer {
                case nil: [0.0, 1.0]
                case .darker: [0.0]
                case .lighter: [1.0]
            }
        let reached = extremes.compactMap { extreme in
            Self.solve(
                curve: curve,
                accepts: { candidate in candidate.meetsMinimum(against: backdrops, requirement: requirement, view: view) },
                from: start,
                to: extreme,
            )
        }
        return reached.min { lhs, rhs in abs(lhs.oklch.lightness - start) < abs(rhs.oklch.lightness - start) }
            ?? extremes.map(curve).max { lhs, rhs in
                lhs.margin(against: backdrops, requirement: requirement, view: view) < rhs.margin(against: backdrops, requirement: requirement, view: view)
            }
            ?? curve(extremes[0])
    }

    // --- [INTERNALS]

    private var apcaSoftY: Double {
        let srgb = encoded(.sRGB)
        func linearize(_ channel: Double) -> Double {
            (channel < 0 ? -1.0 : 1.0) * pow(abs(channel), 2.4)
        }
        let luminanceY = linearize(srgb.x) * 0.2126729 + linearize(srgb.y) * 0.7151522 + linearize(srgb.z) * 0.072175
        return luminanceY >= 0.022 ? luminanceY : luminanceY + pow(0.022 - luminanceY, 1.414)
    }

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
            guard aDash != 0 || b != 0 else { return 0 }
            let radians = atan2(b, aDash)
            return (radians < 0 ? radians + 2.0 * .pi : radians) * 180.0 / .pi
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorGamut {
    private typealias ChannelCoeff = (threshold: SIMD2<Double>, poly: (Double, Double, Double, Double, Double), lms: SIMD3<Double>)

    public var toXYZMatrix: simd_double3x3 {
        switch self {
            case .sRGB:
                simd_double3x3(
                    rows: [
                        SIMD3(0.4123907992659595, 0.35758433938387796, 0.1804807884018343),
                        SIMD3(0.21263900587151036, 0.7151686787677559, 0.07219231536073371),
                        SIMD3(0.01933081871559185, 0.11919477979462599, 0.9505321522496606),
                    ]
                )
            case .displayP3:
                simd_double3x3(
                    rows: [
                        SIMD3(0.48657094864821626, 0.26566769316909294, 0.1982172852343625),
                        SIMD3(0.22897456406974884, 0.6917385218365062, 0.079286914093745),
                        SIMD3(0.0, 0.045113381858902575, 1.0439443689009757),
                    ]
                )
            case .rec2020:
                simd_double3x3(
                    rows: [
                        SIMD3(0.6369580483012913, 0.14461690358620838, 0.16888097516417205),
                        SIMD3(0.26270021201126703, 0.677998071518871, 0.059301716469861945),
                        SIMD3(0.0, 0.028072693049087508, 1.0609850577107909),
                    ]
                )
            case .a98RGB:
                simd_double3x3(
                    rows: [
                        SIMD3(0.5766690429101308, 0.18555823790654627, 0.18822864623499472),
                        SIMD3(0.29734497525053616, 0.627363566255466, 0.07529145849399789),
                        SIMD3(0.027031361386412378, 0.07068885253582714, 0.9913375368376389),
                    ]
                )
            case .proPhoto:
                bradfordD50ToD65
                    * simd_double3x3(
                        rows: [
                            SIMD3(0.7977666449006423, 0.13518129740053308, 0.0313477341283922),
                            SIMD3(0.2880748288194013, 0.711835234241873, 8.993693872564e-5),
                            SIMD3(0.0, 0.0, 0.8251046025104602),
                        ]
                    )
        }
    }

    public var fromXYZMatrix: simd_double3x3 {
        switch self {
            case .sRGB:
                simd_double3x3(
                    rows: [
                        SIMD3(3.2409699419045213, -1.5373831775700935, -0.4986107602930033),
                        SIMD3(-0.9692436362808798, 1.8759675015077206, 0.04155505740717561),
                        SIMD3(0.05563007969699361, -0.20397695888897657, 1.0569715142428786),
                    ]
                )
            case .displayP3:
                simd_double3x3(
                    rows: [
                        SIMD3(2.4934969119414245, -0.9313836179191236, -0.40271078445071684),
                        SIMD3(-0.829488969561575, 1.7626640603183468, 0.02362468584194359),
                        SIMD3(0.035845830243784335, -0.07617238926804171, 0.9568845240076873),
                    ]
                )
            case .rec2020:
                simd_double3x3(
                    rows: [
                        SIMD3(1.7166511879712676, -0.3556707837763924, -0.2533662813736598),
                        SIMD3(-0.666684351832489, 1.616481236634939, 0.01576854581391113),
                        SIMD3(0.017639857445310915, -0.042770613257808655, 0.942103121235474),
                    ]
                )
            case .a98RGB:
                simd_double3x3(
                    rows: [
                        SIMD3(2.041587903810746, -0.5650069742788596, -0.3447313507783295),
                        SIMD3(-0.9692436362808798, 1.8759675015077206, 0.04155505740717561),
                        SIMD3(0.013444280632031024, -0.11836239223101824, 1.0151749943912054),
                    ]
                )
            case .proPhoto:
                simd_double3x3(
                    rows: [
                        SIMD3(1.3457868816471583, -0.25557208737979464, -0.05110186497554526),
                        SIMD3(-0.5446307051249019, 1.5082477428451468, 0.02052744743642139),
                        SIMD3(0.0, 0.0, 1.2119675456389452),
                    ]
                ) * bradfordD65ToD50
        }
    }

    public var lmsToLinearMatrix: simd_double3x3 {
        switch self {
            case .sRGB:
                simd_double3x3(
                    rows: [
                        SIMD3(4.076741636075959, -3.307711539258062, 0.2309699031821041),
                        SIMD3(-1.2684379732850313, 2.6097573492876878, -0.3413193760026569),
                        SIMD3(-0.004196076138675526, -0.703418617935936, 1.7076146940746113),
                    ]
                )
            case .displayP3:
                simd_double3x3(
                    rows: [
                        SIMD3(3.1277689713618737, -2.2571357625916395, 0.1293667912297651),
                        SIMD3(-1.091009018437798, 2.413331710306923, -0.3223226918691248),
                        SIMD3(-0.02601080193857041, -0.5080413317041669, 1.5340521336427373),
                    ]
                )
            case .rec2020:
                simd_double3x3(
                    rows: [
                        SIMD3(2.1399067304346513, -1.246389493760618, 0.10648276332596689),
                        SIMD3(-0.8847358357577675, 2.1632309383612007, -0.27849510260343363),
                        SIMD3(-0.04857374640044396, -0.45450314971409633, 1.5030768961145404),
                    ]
                )
            case .a98RGB:
                simd_double3x3(
                    rows: [
                        SIMD3(2.554036838611556, -1.6219761806828696, 0.06793934207131354),
                        SIMD3(-1.2684379732850315, 2.6097573492876887, -0.3413193760026572),
                        SIMD3(-0.0562347359374939, -0.5670418395669057, 1.6232765755043994),
                    ]
                )
            case .proPhoto:
                fromXYZMatrix * oklabLMSToXYZ
        }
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
                    return magnitude < rec2020Transfer.beta * 4.5
                        ? value / 4.5
                        : sign * pow((magnitude + rec2020Transfer.alpha - 1.0) / rec2020Transfer.alpha, 1.0 / 0.45)
                }
            case .a98RGB:
                mapSIMD(encoded) { value in
                    (value < 0 ? -1.0 : 1.0) * pow(abs(value), 563.0 / 256.0)
                }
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
                    return magnitude > rec2020Transfer.beta
                        ? sign * (rec2020Transfer.alpha * pow(magnitude, 0.45) - (rec2020Transfer.alpha - 1.0))
                        : 4.5 * value
                }
            case .a98RGB:
                mapSIMD(linear) { value in
                    (value < 0 ? -1.0 : 1.0) * pow(abs(value), 256.0 / 563.0)
                }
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

    public func findCuspOKLCH(hueDegrees: Double) -> (lightness: Double, chroma: Double) {
        let radians = hueDegrees * .pi / 180.0
        let a = cos(radians)
        let b = sin(radians)
        let coeffs: [ChannelCoeff]? =
            switch self {
                case .sRGB:
                    [
                        (SIMD2(-1.8817030993265873, -0.8093650129914302), (1.19086277, 1.76576728, 0.59662641, 0.75515197, 0.56771245), lmsToLinearMatrix.row(0)),
                        (SIMD2(1.8144407988010998, -1.194452667805235), (0.73956515, -0.45954404, 0.08285427, 0.12541073, -0.14503204), lmsToLinearMatrix.row(1)),
                        (SIMD2(0.13110757611180954, 1.813339709266608), (1.35733652, -0.00915799, -1.1513021, -0.50559606, 0.00692167), lmsToLinearMatrix.row(2)),
                    ]
                case .displayP3:
                    [
                        (
                            SIMD2(-1.772343927512981, -0.8207587433674072), (1.1941401817282744, 1.7629811997119493, 0.5958599382477117, 0.7575999740542505, 0.5681684967813678),
                            lmsToLinearMatrix.row(0),
                        ),
                        (
                            SIMD2(1.8031987175305495, -1.1932813966558915), (0.7395668192259771, -0.45954279991477065, 0.08285308768965816, 0.1254116495192955, -0.14503290744357106),
                            lmsToLinearMatrix.row(1),
                        ),
                        (
                            SIMD2(0.08970487824467532, 1.9032774657416107), (1.3650944117698118, -0.013962295571040945, -1.1452305089885595, -0.5025987876721942, 0.003174713114731378),
                            lmsToLinearMatrix.row(2),
                        ),
                    ]
                case .rec2020:
                    [
                        (
                            SIMD2(-1.3683489920695084, -0.4666477292401165), (1.2572444967331895, 1.715801757890085, 0.5648732965817461, 0.7950731608663721, 0.5871636339819248),
                            lmsToLinearMatrix.row(0),
                        ),
                        (
                            SIMD2(2.0115079619342833, -2.0379095965347), (0.7408775472462948, -0.4586732968366297, 0.081829765825816, 0.12598704592707602, -0.14570327455009213),
                            lmsToLinearMatrix.row(1),
                        ),
                        (
                            SIMD2(0.06454093208719812, 2.2970933629671704), (1.3692048443658147, -0.016466673486950332, -1.141978697647362, -0.5010647675396565, 0.001199059854416378),
                            lmsToLinearMatrix.row(2),
                        ),
                    ]
                case .a98RGB:
                    [
                        (
                            SIMD2(-1.591695414425798, -0.8395798483264373), (1.215470987494823, 1.7445423850069868, 0.5911924333317312, 0.774055974979685, 0.5710471573194968),
                            lmsToLinearMatrix.row(0),
                        ),
                        (SIMD2(1.8144407988011015, -1.1944526678052378), (0.73956515, -0.45954404, 0.08285427, 0.12541073, -0.14503204), lmsToLinearMatrix.row(1)),
                        (SIMD2(-0.014529428934082126, 2.073564997814519), (1.35733652, -0.00915799, -1.1513021, -0.50559606, 0.00692167), lmsToLinearMatrix.row(2)),
                    ]
                case .proPhoto:
                    nil
            }
        guard let coeffs else {
            return bisectCusp(hueDegrees: hueDegrees)
        }
        let ab = SIMD2(a, b)
        let selected = coeffs.dropLast().first { coeff in simd_dot(coeff.threshold, ab) > 1.0 } ?? coeffs[2]
        let (k0, k1, k2, k3, k4) = selected.poly
        let satApprox = k0 + k1 * a + k2 * b + k3 * (a * a) + k4 * a * b
        let ab3 = SIMD3(0.0, a, b)
        let kl = simd_dot(oklabToLMS.row(0), ab3)
        let km = simd_dot(oklabToLMS.row(1), ab3)
        let ks = simd_dot(oklabToLMS.row(2), ab3)
        let lPrime = 1.0 + satApprox * kl
        let mPrime = 1.0 + satApprox * km
        let sPrime = 1.0 + satApprox * ks
        let l = lPrime * lPrime * lPrime
        let m = mPrime * mPrime * mPrime
        let s = sPrime * sPrime * sPrime
        let lds = 3.0 * kl * lPrime * lPrime
        let mds = 3.0 * km * mPrime * mPrime
        let sds = 3.0 * ks * sPrime * sPrime
        let lds2 = 6.0 * kl * kl * lPrime
        let mds2 = 6.0 * km * km * mPrime
        let sds2 = 6.0 * ks * ks * sPrime
        let w = selected.lms
        let f = simd_dot(w, SIMD3(l, m, s))
        let f1 = simd_dot(w, SIMD3(lds, mds, sds))
        let f2 = simd_dot(w, SIMD3(lds2, mds2, sds2))
        let sCusp = satApprox - (f * f1) / (f1 * f1 - 0.5 * f * f2)
        let lmsRoot = oklabToLMS * SIMD3(1.0, sCusp * a, sCusp * b)
        let rgbAtMax = lmsToLinearMatrix * (lmsRoot * lmsRoot * lmsRoot)
        let maxChannel = max(rgbAtMax.x, max(rgbAtMax.y, rgbAtMax.z))
        let lCusp = cbrt(1.0 / maxChannel)
        return (lightness: lCusp, chroma: lCusp * sCusp)
    }

    public func maximumChroma(lightness: Double, hueDegrees: Double, steps: Int = 20) -> Double {
        bisectChroma(lightness: lightness, hue: hueDegrees, high: oogChroma, steps: steps)
    }

    fileprivate func bisectChroma(lightness: Double, hue: Double, high: Double, steps: Int = 20) -> Double {
        (0..<steps).reduce((low: 0.0, high: high)) { bounds, _ in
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
    init(rows: [SIMD3<Double>]) {
        self.init(
            SIMD3(rows[0].x, rows[1].x, rows[2].x),
            SIMD3(rows[0].y, rows[1].y, rows[2].y),
            SIMD3(rows[0].z, rows[1].z, rows[2].z),
        )
    }

    fileprivate func row(_ index: Int) -> SIMD3<Double> {
        SIMD3(self[0][index], self[1][index], self[2][index])
    }
}

private func mapSIMD(_ vector: SIMD3<Double>, _ transform: (Double) -> Double) -> SIMD3<Double> {
    SIMD3(transform(vector.x), transform(vector.y), transform(vector.z))
}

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

public func constrainAngle(_ angle: Double) -> Double {
    let wrapped = angle.truncatingRemainder(dividingBy: 360.0)
    return wrapped < 0 ? wrapped + 360.0 : (wrapped == 360.0 ? 0.0 : wrapped)
}

public func interpolateHue(_ start: Double?, _ end: Double?, ratio: Double, mode: HueInterpolation) -> Double? {
    guard let first = start, let second = end else { return start ?? end }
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
