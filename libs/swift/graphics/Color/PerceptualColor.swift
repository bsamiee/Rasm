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
        let radians = normalizedAngle(oklch.hue ?? 0) * .pi / 180
        self.init(oklab: SIMD3(oklch.lightness, oklch.chroma * cos(radians), oklch.chroma * sin(radians)), alpha: oklch.alpha, headroom: headroom)
    }

    public init(gamut: Gamut, linear: SIMD3<Double>, alpha: Double = 1, headroom: Double? = nil) { self.init(xyz: gamut.toXYZ * linear, alpha: alpha, headroom: headroom) }
    public init(gamut: Gamut, encoded: SIMD3<Double>, alpha: Double = 1, headroom: Double? = nil) { self.init(gamut: gamut, linear: gamut.decode(encoded), alpha: alpha, headroom: headroom) }

    public init?(cgColor: CGColor) {
        let converted = extendedLinearDisplayP3.flatMap { space in cgColor.converted(to: space, intent: .relativeColorimetric, options: nil) }
        switch converted?.components {
        case let components? where components.count == 4 && components.allSatisfy(\.isFinite):
            self.init(gamut: .displayP3, linear: SIMD3(components.prefix(3).lazy.map(Double.init)), alpha: Double(components[3]), headroom: Double(cgColor.contentHeadroom))
        default: return nil
        }
    }

    // --- [CONVERSIONS]

    public var luminance: Double { max(xyz.y, 0) }

    public var oklab: SIMD3<Double> { rootsToOklab * cbrt(xyzToOklabLMS * xyz) }

    public var oklch: OKLCH {
        let lab = oklab
        let chroma = hypot(lab.y, lab.z)
        let polar: (chroma: Double, hue: Double?) = chroma > 1e-5 ? (chroma, normalizedAngle(atan2(lab.z, lab.y) * 180 / .pi)) : (0, nil)
        return OKLCH(lightness: lab.x, chroma: polar.chroma, hue: polar.hue, alpha: alpha)
    }

    public var css: String {
        let color = oklch
        let style = FloatingPointFormatStyle<Double>(locale: Locale(identifier: "en_US_POSIX")).precision(.fractionLength(0...5)).grouping(.never)
        let channels = [color.lightness, color.chroma, color.hue, color.alpha].map { (channel: Double?) in channel?.formatted(style) ?? "none" }
        return "oklch(\(channels.prefix(3).joined(separator: " ")) / \(channels[3]))"
    }

    public var cgColor: CGColor {
        func narrowed() -> CGColor {
            let narrow = encoded(.sRGB)
            return CGColor(srgbRed: narrow.x, green: narrow.y, blue: narrow.z, alpha: alpha)
        }
        return wideCGColor ?? narrowed()
    }

    var wideCGColor: CGColor? {
        let wide = linear(.displayP3)
        return extendedLinearDisplayP3.flatMap { space in CGColor(headroom: Float(headroom ?? 0), colorSpace: space, red: wide.x, green: wide.y, blue: wide.z, alpha: alpha) }
    }

    public func linear(_ gamut: Gamut) -> SIMD3<Double> { gamut.fromXYZ * xyz }
    public func encoded(_ gamut: Gamut) -> SIMD3<Double> { gamut.encode(linear(gamut)) }
    public func linearRGBA(_ gamut: Gamut, premultiplied: Bool = false) -> SIMD4<Float> { SIMD4(SIMD3(linear(gamut) * (premultiplied ? alpha : 1)), Float(alpha)) }

    public func bytes(_ gamut: Gamut = .sRGB) -> [UInt8] {
        let channels = simd_clamp(SIMD4(encoded(gamut), alpha), .zero, .one) * Double(UInt8.max)
        return channels.indices.map { index in UInt8(exactly: channels[index].rounded()) ?? 0 }
    }

    // --- [GAMUT]

    public var gamut: Gamut? { Gamut.allCases.first { candidate in inGamut(candidate) } }

    public func inGamut(_ gamut: Gamut, tolerance: Double = 1e-6) -> Bool {
        let channels = linear(gamut)
        return channels.min() >= -tolerance && channels.max() <= 1 + tolerance
    }

    public func gamutMapped(to gamut: Gamut) -> Self { inGamut(gamut, tolerance: 0) ? self : adjusted(in: gamut) { _ in } }

    // --- [ADJUSTMENTS]

    public func withAlpha(_ alpha: Double) -> Self { Self(xyz: xyz, alpha: alpha, headroom: headroom) }

    public func adjusted(in gamut: Gamut? = nil, _ change: (inout OKLCH) -> Void) -> Self {
        let gamut = gamut ?? self.gamut ?? .sRGB
        var target = oklch
        change(&target)
        let lightness = target.lightness.isFinite ? min(max(target.lightness, 0), 1) : 0
        let fitted: Self
        switch target.hue {
        case let hue? where hue.isFinite && target.chroma.isFinite && target.chroma > 1e-5:
            let chroma = gamut.maximumChroma(lightness: lightness, hue: hue, upTo: target.chroma)
            fitted = Self(oklch: OKLCH(lightness: lightness, chroma: chroma, hue: hue))
        default: fitted = Self(oklab: SIMD3(lightness, 0, 0))
        }
        return Self(gamut: gamut, linear: simd_clamp(fitted.linear(gamut), .zero, .one), alpha: target.alpha, headroom: headroom)
    }

    // --- [ADAPTATION]

    public func adaptation(to destination: Self = .white) -> simd_double3x3 {
        let whites = [xyz, destination.xyz]
        let areStimuli = whites.allSatisfy { white in
            let response = ChromaticAdaptation.bradford.toCones * white
            return white.y > 0 && all(response .> 0) && all(response .<= .greatestFiniteMagnitude)
        }
        let matrix = areStimuli ? ChromaticAdaptation.bradford.matrix(from: xyz / xyz.y, to: destination.xyz / destination.xyz.y) : matrix_identity_double3x3
        return (0..<3).allSatisfy { column in all(abs(matrix[column]) .<= .greatestFiniteMagnitude) } ? matrix : matrix_identity_double3x3
    }

    public func adapted(from source: Self, to destination: Self = .white) -> Self { Self(xyz: source.adaptation(to: destination) * xyz, alpha: alpha, headroom: headroom) }

    // --- [MIXING]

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
        let t = ratio.isNaN ? 0 : min(max(ratio, 0), 1)
        let coverage = (left: (1 - t) * self.alpha, right: t * other.alpha)
        let alpha = self.alpha == other.alpha ? self.alpha : coverage.left + coverage.right
        let weighsCoverage = premultiplied && self.alpha != other.alpha && alpha > 0
        let weights = weighsCoverage ? (coverage.left / alpha, coverage.right / alpha) : (1 - t, t)
        let headroom = Self.peak(weights.0 > 0 ? self.headroom : nil, weights.1 > 0 ? other.headroom : nil)
        func blend(_ coordinates: (Self) -> SIMD3<Double>) -> SIMD3<Double> { coordinates(self) * weights.0 + coordinates(other) * weights.1 }
        switch (t, space) {
        case (0, _): return self
        case (1, _): return other
        case (_, .linear): return Self(xyz: blend(\.xyz), alpha: alpha, headroom: headroom)
        case (_, .oklab): return Self(oklab: blend(\.oklab), alpha: alpha, headroom: headroom)
        case (_, .encoded(let gamut)): return Self(gamut: gamut, encoded: blend { color in color.encoded(gamut) }, alpha: alpha, headroom: headroom)
        case (_, .oklch(let path)):
            let (start, end) = (oklch, other.oklch)
            let channels = SIMD2(start.lightness, start.chroma) * weights.0 + SIMD2(end.lightness, end.chroma) * weights.1
            return Self(oklch: OKLCH(lightness: channels.x, chroma: channels.y, hue: path.interpolate(start.hue, end.hue, ratio: t), alpha: alpha), headroom: headroom)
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
