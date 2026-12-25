internal import Algorithms
public import CoreGraphics
internal import simd

// --- [VALUES] --------------------------------------------------------------------------

private let d65 = SIMD2(0.3127, 0.3290)
private let d50 = SIMD2(0.3457, 0.3585)
private let bradford = simd_double3x3(rows: [SIMD3(0.8951, 0.2664, -0.1614), SIMD3(-0.7502, 1.7135, 0.0367), SIMD3(0.0389, -0.0685, 1.0296)])

let whiteD65 = stimulus(d65)
let whiteD50 = stimulus(d50)
let extendedLinearDisplayP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)

// --- [TYPES] ---------------------------------------------------------------------------

public enum Gamut: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
    case sRGB
    case displayP3
    case rec2020
    case a98RGB
    case proPhoto
}

extension Gamut {
    private struct Basis: Sendable {
        let toXYZ: simd_double3x3
        let fromXYZ: simd_double3x3
        let rootsToLinear: simd_double3x3
        let outline: [(rgb: SIMD3<Double>, color: PerceptualColor.OKLCH)]
        let maximumChroma: Double

        init(red: SIMD2<Double>, green: SIMD2<Double>, blue: SIMD2<Double>, white: SIMD2<Double> = d65) {
            let primaries = simd_double3x3(stimulus(red), stimulus(green), stimulus(blue))
            let native = primaries * simd_double3x3(diagonal: primaries.inverse * stimulus(white))
            let matrix = white == d65 ? native : chromaticAdaptation(from: stimulus(white), to: whiteD65) * native
            let corners: [SIMD3<Double>] = [SIMD3(1, 0, 0), SIMD3(1, 1, 0), SIMD3(0, 1, 0), SIMD3(0, 1, 1), SIMD3(0, 0, 1), SIMD3(1, 0, 1), SIMD3(1, 0, 0)]
            let edges = corners.adjacentPairs().flatMap { from, to in
                (0..<64).map { step -> SIMD3<Double> in
                    let share = Double(step) / 64
                    return from + (to - from) * share
                }
            }
            toXYZ = matrix
            fromXYZ = matrix.inverse
            rootsToLinear = fromXYZ * oklabLMSToXYZ
            outline = (edges + corners.suffix(1)).map { rgb in (rgb, PerceptualColor(xyz: matrix * rgb).oklch) }
            maximumChroma = outline.map(\.color.chroma).max() ?? 0
        }
    }

    private static let sRGBBasis = Basis(red: SIMD2(0.64, 0.33), green: SIMD2(0.30, 0.60), blue: SIMD2(0.15, 0.06))
    private static let displayP3Basis = Basis(red: SIMD2(0.680, 0.320), green: SIMD2(0.265, 0.690), blue: SIMD2(0.150, 0.060))
    private static let rec2020Basis = Basis(red: SIMD2(0.708, 0.292), green: SIMD2(0.170, 0.797), blue: SIMD2(0.131, 0.046))
    private static let a98RGBBasis = Basis(red: SIMD2(0.64, 0.33), green: SIMD2(0.21, 0.71), blue: SIMD2(0.15, 0.06))
    private static let proPhotoBasis = Basis(red: SIMD2(0.734699, 0.265301), green: SIMD2(0.159597, 0.840403), blue: SIMD2(0.036598, 0.000105), white: d50)

    private var basis: Basis {
        switch self {
        case .sRGB: Self.sRGBBasis
        case .displayP3: Self.displayP3Basis
        case .rec2020: Self.rec2020Basis
        case .a98RGB: Self.a98RGBBasis
        case .proPhoto: Self.proPhotoBasis
        }
    }

    private var transfer: (gamma: Double, offset: Double, slope: Double, threshold: Double) {
        switch self {
        case .sRGB, .displayP3: (2.4, 0.055, 12.92, 0.04045)
        case .rec2020: (1 / 0.45, 0.09929682680944, 4.5, 0.081242858298635)
        case .a98RGB: (563.0 / 256, 0, 1, 0)
        case .proPhoto: (1.8, 0, 16, 1.0 / 32)
        }
    }

    var toXYZ: simd_double3x3 { basis.toXYZ }
    var fromXYZ: simd_double3x3 { basis.fromXYZ }

    public var luminanceWeights: SIMD3<Float> { SIMD3(basis.toXYZ.transpose[1]) }

    // --- [CONVERSIONS]

    public func decode(_ encoded: SIMD3<Double>) -> SIMD3<Double> {
        let (gamma, offset, slope, threshold) = transfer
        let magnitude = abs(encoded)
        let curve = pow((magnitude + offset) / (1 + offset), SIMD3(repeating: gamma))
        return sign(encoded) * curve.replacing(with: magnitude / slope, where: magnitude .<= threshold)
    }

    public func encode(_ linear: SIMD3<Double>) -> SIMD3<Double> {
        let (gamma, offset, slope, threshold) = transfer
        let magnitude = abs(linear)
        let curve = pow(magnitude, SIMD3(repeating: 1 / gamma)) * (1 + offset) - offset
        return sign(linear) * curve.replacing(with: magnitude * slope, where: magnitude * slope .<= threshold)
    }

    public func convert(_ linear: SIMD3<Double>, to destination: Self) -> SIMD3<Double> { self == destination ? linear : destination.basis.fromXYZ * (basis.toXYZ * linear) }

    // --- [COLOR_SPACES]

    private var name: CFString {
        switch self {
        case .sRGB: CGColorSpace.sRGB
        case .displayP3: CGColorSpace.displayP3
        case .rec2020: CGColorSpace.itur_2020
        case .a98RGB: CGColorSpace.adobeRGB1998
        case .proPhoto: CGColorSpace.rommrgb
        }
    }

    public init?(_ space: CGColorSpace) {
        let matched = Self.allCases.first { gamut in product([false, true], [false, true]).contains { linear, extended in gamut.colorSpace(linear: linear, extended: extended) == space } }
        switch matched {
        case let gamut?: self = gamut
        case nil: return nil
        }
    }

    public func colorSpace(linear: Bool = false, extended: Bool = false) -> CGColorSpace? {
        CGColorSpace(name: name).flatMap { space in
            switch (linear, extended) {
            case (false, false): space
            case (true, false): CGColorSpaceCreateLinearized(space)
            case (false, true): CGColorSpaceCreateExtended(space)
            case (true, true): CGColorSpaceCreateExtendedLinearized(space)
            }
        }
    }

    // --- [BOUNDARY]

    public var maximumChroma: Double { basis.maximumChroma }

    public func maximumChroma(lightness: Double, hue: Double) -> Double {
        let radians = hue * .pi / 180
        let origin = oklabToRoots * SIMD3(lightness, 0, 0)
        let direction = oklabToRoots * SIMD3(0, cos(radians), sin(radians))
        let basis = basis
        return (0..<32).reduce((inside: 0.0, outside: basis.maximumChroma)) { bounds, _ in
            let chroma = (bounds.inside + bounds.outside) / 2
            let roots = origin + direction * chroma
            let rgb = basis.rootsToLinear * (roots * roots * roots)
            return rgb.min() >= 0 && rgb.max() <= 1 ? (chroma, bounds.outside) : (bounds.inside, chroma)
        }.inside
    }

    public func cusp(hue: Double) -> PerceptualColor.OKLCH {
        let basis = basis
        func offset(_ color: PerceptualColor.OKLCH) -> Double { ((color.hue ?? hue) - hue).remainder(dividingBy: 360) }
        func color(_ rgb: SIMD3<Double>) -> PerceptualColor.OKLCH { PerceptualColor(xyz: basis.toXYZ * rgb).oklch }

        let crossed = basis.outline.adjacentPairs().filter { near, far in offset(near.color).sign != offset(far.color).sign && abs(offset(near.color) - offset(far.color)) < 180 }
        let crossings = crossed.map { near, far in
            let edge = (0..<32).reduce((near: near.rgb, far: far.rgb)) { edge, _ in
                let middle = (edge.near + edge.far) / 2
                return offset(color(middle)).sign == offset(near.color).sign ? (middle, edge.far) : (edge.near, middle)
            }
            return color(edge.far)
        }
        return crossings.max { lhs, rhs in lhs.chroma < rhs.chroma } ?? PerceptualColor.OKLCH(lightness: 0, chroma: 0, hue: nil)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func stimulus(_ chromaticity: SIMD2<Double>) -> SIMD3<Double> { SIMD3(chromaticity.x, chromaticity.y, 1 - chromaticity.x - chromaticity.y) / chromaticity.y }

func chromaticAdaptation(from source: SIMD3<Double>, to destination: SIMD3<Double>) -> simd_double3x3 {
    bradford.inverse * simd_double3x3(diagonal: (bradford * destination) / (bradford * source)) * bradford
}

func normalizedAngle(_ degrees: Double) -> Double {
    let wrapped = degrees.truncatingRemainder(dividingBy: 360)
    return wrapped < 0 ? wrapped + 360 : wrapped
}
