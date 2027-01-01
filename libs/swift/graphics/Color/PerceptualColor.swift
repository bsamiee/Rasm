public import CoreGraphics
internal import Foundation
internal import MemberwiseInit
public import simd

// --- [VALUES] --------------------------------------------------------------------------

private let xyzToOklabLMS = simd_double3x3(rows: [
    SIMD3(0.819022437996703, 0.3619062600528904, -0.1288737815209879), SIMD3(0.0329836539323885, 0.9292868615863434, 0.0361446663506424),
    SIMD3(0.0481771893596242, 0.2642395317527308, 0.6335478284694309)
])

private let rootsToOklab = simd_double3x3(rows: [
    SIMD3(0.210454268309314, 0.7936177747023054, -0.0040720430116193), SIMD3(1.9779985324311684, -2.42859224204858, 0.450593709617411),
    SIMD3(0.0259040424655478, 0.7827717124575296, -0.8086757549230774)
])

let oklabLMSToXYZ = xyzToOklabLMS.inverse
let oklabToRoots = rootsToOklab.inverse
private let cssNumber = FloatingPointFormatStyle<Double>(locale: Locale(identifier: "en_US_POSIX")).precision(.fractionLength(0...5)).grouping(.never)
private let powerlessChroma: Double = 1e-5

// --- [TYPES] ---------------------------------------------------------------------------

public struct PerceptualColor: Codable, Hashable, Sendable {
    @MemberwiseInit(.public) public struct OKLCH: Codable, Hashable, Sendable {
        public var lightness: Double
        public var chroma: Double
        public var hue: Double?
        public var alpha: Double = 1
    }

    public enum Interpolation: Codable, Hashable, Sendable {
        public enum Hue: String, CaseIterable, Codable, Hashable, Sendable {
            case shorter
            case longer
            case increasing
            case decreasing
            case unconstrained
        }

        case oklab
        case oklch(Hue = .shorter)
        case linear
        case encoded(Gamut)
    }

    public static let jnd: Double = 0.02

    public static let black = Self(gamut: .sRGB, linear: .zero)
    public static let white = Self(gamut: .sRGB, linear: .one)
    public static let clear = Self(gamut: .sRGB, linear: .zero, alpha: 0)

    public let xyz: SIMD3<Double>
    public let alpha: Double
    public let headroom: Double?

    public init(xyz: SIMD3<Double>, alpha: Double = 1, headroom: Double? = nil) {
        self.xyz = SIMD3.zero.replacing(with: xyz, where: abs(xyz) .<= .greatestFiniteMagnitude)
        self.alpha = alpha.isFinite ? min(max(alpha, 0), 1) : 1
        self.headroom = headroom.flatMap { value in (1...Double(Float.greatestFiniteMagnitude)).contains(value) ? value : nil }
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self = try Self(xyz: fields.decode(SIMD3<Double>.self, forKey: .xyz), alpha: fields.decode(Double.self, forKey: .alpha), headroom: fields.decodeIfPresent(Double.self, forKey: .headroom))
    }

    public init(oklab: SIMD3<Double>, alpha: Double = 1, headroom: Double? = nil) {
        let roots = oklabToRoots * oklab
        self.init(xyz: oklabLMSToXYZ * (roots * roots * roots), alpha: alpha, headroom: headroom)
    }

    public init(oklch: OKLCH, headroom: Double? = nil) {
        let axis = hueDirection(oklch.hue ?? 0) * oklch.chroma
        self.init(oklab: SIMD3(oklch.lightness, axis.x, axis.y), alpha: oklch.alpha, headroom: headroom)
    }

    public init(gamut: Gamut, linear: SIMD3<Double>, alpha: Double = 1, headroom: Double? = nil) { self.init(xyz: gamut.toXYZ * linear, alpha: alpha, headroom: headroom) }
    public init(gamut: Gamut, encoded: SIMD3<Double>, alpha: Double = 1, headroom: Double? = nil) { self.init(gamut: gamut, linear: gamut.decode(encoded), alpha: alpha, headroom: headroom) }

    public init(gamut: Gamut = .sRGB, encodedBytes: SIMD3<UInt8>, alpha: UInt8 = .max, headroom: Double? = nil) {
        let scale = Double(UInt8.max)
        self.init(gamut: gamut, encoded: SIMD3<Double>(encodedBytes) / scale, alpha: Double(alpha) / scale, headroom: headroom)
    }

    public init(gamut: Gamut, linearRGBA: SIMD4<Float>, premultiplied: Bool = false, headroom: Double? = nil) {
        let components = SIMD4<Double>(linearRGBA)
        let rgb = SIMD3(components.x, components.y, components.z)
        let coverage = premultiplied ? components.w : 1
        self.init(gamut: gamut, linear: coverage > 0 ? rgb / coverage : .zero, alpha: components.w, headroom: headroom)
    }

    public init?(cgColor: CGColor) {
        let native = cgColor.colorSpace.flatMap(Gamut.extendedLinear)
        let converted = native == nil ? extendedLinearDisplayP3.flatMap { cgColor.converted(to: $0, intent: .relativeColorimetric, options: nil) } : cgColor
        switch converted?.components {
        case let components? where components.count == 4 && components.allSatisfy(\.isFinite):
            let linear = SIMD3(Double(components[0]), Double(components[1]), Double(components[2]))
            self.init(gamut: native ?? .displayP3, linear: linear, alpha: Double(components[3]), headroom: Double(cgColor.contentHeadroom))
        default: return nil
        }
    }

    // --- [CONVERSIONS] -----------------------------------------------------------------

    public var luminance: Double { max(xyz.y, 0) }

    public var oklab: SIMD3<Double> { rootsToOklab * cbrt(xyzToOklabLMS * xyz) }

    public var oklch: OKLCH {
        let lab = oklab
        let chroma = hypot(lab.y, lab.z)
        let polar: (chroma: Double, hue: Double?) = chroma > powerlessChroma ? (chroma, normalizedAngle(atan2(lab.z, lab.y) * 180 / .pi)) : (0, nil)
        return OKLCH(lightness: lab.x, chroma: polar.chroma, hue: polar.hue, alpha: alpha)
    }

    public var css: String {
        let color = oklch
        let hue = color.hue?.formatted(cssNumber) ?? "none"
        return "oklch(\(color.lightness.formatted(cssNumber)) \(color.chroma.formatted(cssNumber)) \(hue) / \(alpha.formatted(cssNumber)))"
    }

    public var cgColor: CGColor {
        switch wideCGColor(in: .displayP3) {
        case let color?: return color
        case nil:
            let narrow = encoded(.sRGB)
            return CGColor(srgbRed: narrow.x, green: narrow.y, blue: narrow.z, alpha: alpha)
        }
    }

    private func wideCGColor(in gamut: Gamut) -> CGColor? {
        let wide = linear(gamut)
        return gamut.colorSpace(linear: true, extended: true).flatMap { CGColor(headroom: Float(headroom ?? 0), colorSpace: $0, red: wide.x, green: wide.y, blue: wide.z, alpha: alpha) }
    }

    public func cgColor(in space: CGColorSpace, intent: CGColorRenderingIntent = .relativeColorimetric) -> CGColor? {
        switch intent == .relativeColorimetric ? Gamut.extendedLinear(space) : nil {
        case let gamut?: wideCGColor(in: gamut)
        case nil: wideCGColor(in: .displayP3)?.converted(to: space, intent: intent, options: nil)
        }
    }

    public func linear(_ gamut: Gamut) -> SIMD3<Double> { gamut.fromXYZ * xyz }
    public func encoded(_ gamut: Gamut) -> SIMD3<Double> { gamut.encode(linear(gamut)) }
    public func linearRGBA(_ gamut: Gamut, premultiplied: Bool = false) -> SIMD4<Float> { SIMD4(SIMD3(linear(gamut) * (premultiplied ? alpha : 1)), Float(alpha)) }

    public func bytes(_ gamut: Gamut = .sRGB) -> [UInt8] {
        let bytes = encodedBytes(gamut)
        return bytes.indices.map { bytes[$0] }
    }

    func encodedBytes(_ gamut: Gamut) -> [4 of UInt8] {
        let channels = simd_clamp(SIMD4(encoded(gamut), alpha), .zero, .one) * Double(UInt8.max)
        return .init { index in UInt8(exactly: channels[index].rounded()) ?? 0 }
    }

    // --- [GAMUT] -----------------------------------------------------------------------

    public var gamut: Gamut? { gamut(peak: 1) }

    private func gamut(peak: Double) -> Gamut? { Gamut.allCases.first { inGamut($0, peak: peak) } }

    public func inGamut(_ gamut: Gamut, tolerance: Double = 1e-6, peak: Double = 1) -> Bool {
        let channels = linear(gamut)
        return all(channels .>= -tolerance) && all(channels .<= (Self.channelLimit(peak) + tolerance))
    }

    public func gamutMapped(to gamut: Gamut, peak: Double = 1) -> Self {
        lazy var source = ray
        return inGamut(gamut, tolerance: 0, peak: peak) ? self : fitted(in: gamut, lightness: source.lightness, axis: source.axis, chroma: source.chroma, alpha: alpha, peak: peak)
    }

    private static func channelLimit(_ peak: Double) -> Double { peak.isFinite && peak > 0 ? peak : 1 }

    var ray: (lightness: Double, axis: SIMD2<Double>, chroma: Double) {
        let lab = oklab
        let chroma = hypot(lab.y, lab.z)
        return chroma.isFinite && chroma > powerlessChroma ? (lab.x, SIMD2(lab.y, lab.z) / chroma, chroma) : (lab.x, .zero, 0)
    }

    func fitted(in gamut: Gamut, lightness: Double, axis: SIMD2<Double>, chroma: Double, alpha: Double, peak: Double = 1) -> Self {
        let peak = Self.channelLimit(peak)
        let scale = peak == 1 ? 1 : cbrt(peak)
        let lightness = lightness.isFinite ? min(max(lightness / scale, 0), 1) : 0
        let fit = gamut.boundary(lightness: lightness, axis: axis, upTo: axis == .zero ? 0 : chroma / scale)
        return Self(gamut: gamut, linear: simd_clamp(fit.linear, .zero, .one) * peak, alpha: alpha, headroom: headroom)
    }

    // --- [ADJUSTMENTS] -----------------------------------------------------------------

    public func withAlpha(_ alpha: Double) -> Self { Self(xyz: xyz, alpha: alpha, headroom: headroom) }
    public func withHeadroom(_ headroom: Double?) -> Self { Self(xyz: xyz, alpha: alpha, headroom: headroom) }

    public func exposureAdjusted(stops: Double) -> Self {
        let exposed = xyz * exp2(stops)
        let representable = all(abs(exposed) .<= .greatestFiniteMagnitude) && all((xyz .== 0) .| (exposed .!= 0))
        return stops.isFinite && representable ? Self(xyz: exposed, alpha: alpha, headroom: headroom) : self
    }

    public func adjusted(in gamut: Gamut? = nil, peak: Double = 1, _ change: (inout OKLCH) -> Void) -> Self {
        let gamut = gamut ?? self.gamut(peak: peak) ?? .sRGB
        var target = oklch
        change(&target)
        let axis: SIMD2<Double> =
            switch target.hue {
            case let hue? where hue.isFinite && target.chroma.isFinite && target.chroma > powerlessChroma: hueDirection(hue)
            default: .zero
            }
        return fitted(in: gamut, lightness: target.lightness, axis: axis, chroma: target.chroma, alpha: target.alpha, peak: peak)
    }

    // --- [ADAPTATION] ------------------------------------------------------------------

    public func adaptation(to destination: Self = .white) -> simd_double3x3 {
        func isStimulus(_ white: SIMD3<Double>) -> Bool {
            let response = ChromaticAdaptation.bradford.toCones * white
            return white.y > 0 && all(response .> 0) && all(response .<= .greatestFiniteMagnitude)
        }
        let matrix = isStimulus(xyz) && isStimulus(destination.xyz) ? ChromaticAdaptation.bradford.matrix(from: xyz / xyz.y, to: destination.xyz / destination.xyz.y) : matrix_identity_double3x3
        return xyz.indices.allSatisfy { column in all(abs(matrix[column]) .<= .greatestFiniteMagnitude) } ? matrix : matrix_identity_double3x3
    }

    public func adapted(from source: Self, to destination: Self = .white) -> Self { Self(xyz: source.adaptation(to: destination) * xyz, alpha: alpha, headroom: headroom) }

    // --- [MIXING] ----------------------------------------------------------------------

    public func composited(over backdrop: Self) -> Self {
        let transmitted = (1 - alpha) * backdrop.alpha
        let coverage = backdrop.alpha == 1 ? 1 : alpha + transmitted
        return switch (alpha > 0, transmitted > 0) {
        case (false, false): .clear
        case (true, false): self
        case (false, true): backdrop
        case (true, true): Self(xyz: (xyz * alpha + backdrop.xyz * transmitted) / coverage, alpha: coverage, headroom: Self.peak(headroom, backdrop.headroom))
        }
    }

    public func mixed(with other: Self, ratio: Double = 0.5, in space: Interpolation = .oklab, premultiplied: Bool = true) -> Self {
        func interpolate(_ fraction: Double) -> Self {
            let weights = SIMD2(1 - fraction, fraction)
            let coverage = weights * SIMD2(alpha, other.alpha)
            let equal = alpha == other.alpha
            let opacity = equal ? alpha : coverage.sum()
            let shares = premultiplied && !equal && opacity > 0 ? coverage / opacity : weights
            let peak = Self.peak(shares.x > 0 ? headroom : nil, shares.y > 0 ? other.headroom : nil)
            func blend<Vector: SIMD>(_ start: Vector, _ end: Vector) -> Vector where Vector.Scalar == Double { start * shares.x + end * shares.y }
            switch space {
            case .linear: return Self(xyz: blend(xyz, other.xyz), alpha: opacity, headroom: peak)
            case .oklab: return Self(oklab: blend(oklab, other.oklab), alpha: opacity, headroom: peak)
            case .encoded(let gamut): return Self(gamut: gamut, encoded: blend(encoded(gamut), other.encoded(gamut)), alpha: opacity, headroom: peak)
            case .oklch(let path):
                let (start, end) = (oklch, other.oklch)
                let channels = blend(SIMD2(start.lightness, start.chroma), SIMD2(end.lightness, end.chroma))
                return Self(oklch: OKLCH(lightness: channels.x, chroma: channels.y, hue: path.interpolate(start.hue, end.hue, ratio: fraction), alpha: opacity), headroom: peak)
            }
        }
        return switch ratio {
        case 1...: other
        case let fraction where fraction > 0: interpolate(fraction)
        default: self
        }
    }

    static func peak(_ first: Double?, _ second: Double?) -> Double? { first.map { peak in max(peak, second ?? peak) } ?? second }
}

extension PerceptualColor.Interpolation.Hue {
    func interpolate(_ start: Double?, _ end: Double?, ratio: Double) -> Double? {
        switch (start, end) {
        case (let start?, let end?):
            let delta = end - start
            let turn = normalizedAngle(delta)
            let travel: Double =
                switch self {
                case .shorter: delta.remainder(dividingBy: 360)
                case .longer where turn == 0: 360
                case .longer where turn < 180, .decreasing where turn != 0: turn - 360
                case .longer, .increasing, .decreasing: turn
                case .unconstrained: delta
                }
            return normalizedAngle(start + travel * ratio)
        default: return start ?? end
        }
    }
}
