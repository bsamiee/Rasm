internal import Algorithms
public import CoreGraphics
public import simd

// --- [VALUES] --------------------------------------------------------------------------

private let d65 = SIMD2(0.3127, 0.3290)
private let d50 = SIMD2(0.3457, 0.3585)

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
        let roundoff: Double
        let rootBounds: (least: SIMD3<Double>, most: SIMD3<Double>)

        init(red: SIMD2<Double>, green: SIMD2<Double>, blue: SIMD2<Double>, white: SIMD2<Double> = d65) {
            let primaries = simd_double3x3(stimulus(red), stimulus(green), stimulus(blue))
            let native = primaries * simd_double3x3(diagonal: primaries.inverse * stimulus(white))
            toXYZ = white == d65 ? native : ChromaticAdaptation.bradford.matrix(from: stimulus(white), to: whiteD65) * native
            fromXYZ = toXYZ.inverse
            rootsToLinear = fromXYZ * oklabLMSToXYZ
            let weights: SIMD3<Double> = abs(rootsToLinear[0]) + abs(rootsToLinear[1]) + abs(rootsToLinear[2])
            roundoff = weights.max() * Double.ulpOfOne
            let linearToLMS = rootsToLinear.inverse
            let columns = [linearToLMS[0], linearToLMS[1], linearToLMS[2]]
            let least = columns.reduce(SIMD3<Double>.zero) { sum, column in sum + simd_min(column, .zero) }
            let most = columns.reduce(SIMD3<Double>.zero) { sum, column in sum + simd_max(column, .zero) }
            rootBounds = (cbrt(least), cbrt(most))
        }
    }

    private struct Outline: Sendable {
        let points: [(rgb: SIMD3<Double>, color: PerceptualColor.OKLCH)]
        let maximumChroma: Double

        init(_ basis: Basis) {
            let corners: [SIMD3<Double>] = [SIMD3(1, 0, 0), SIMD3(1, 1, 0), SIMD3(0, 1, 0), SIMD3(0, 1, 1), SIMD3(0, 0, 1), SIMD3(1, 0, 1), SIMD3(1, 0, 0)]
            let steps = 0..<64
            let edges = product(corners.adjacentPairs(), steps).lazy.map { edge, step in edge.0 + (edge.1 - edge.0) * (Double(step) / Double(steps.count)) }
            points = chain(edges, corners.suffix(1)).map { rgb in (rgb, PerceptualColor(xyz: basis.toXYZ * rgb).oklch) }
            maximumChroma = points.lazy.map(\.color.chroma).max() ?? 0
        }
    }

    private static let sRGBBasis = Basis(red: SIMD2(0.64, 0.33), green: SIMD2(0.30, 0.60), blue: SIMD2(0.15, 0.06))
    private static let displayP3Basis = Basis(red: SIMD2(0.680, 0.320), green: SIMD2(0.265, 0.690), blue: SIMD2(0.150, 0.060))
    private static let rec2020Basis = Basis(red: SIMD2(0.708, 0.292), green: SIMD2(0.170, 0.797), blue: SIMD2(0.131, 0.046))
    private static let a98RGBBasis = Basis(red: SIMD2(0.64, 0.33), green: SIMD2(0.21, 0.71), blue: SIMD2(0.15, 0.06))
    private static let proPhotoBasis = Basis(red: SIMD2(0.734699, 0.265301), green: SIMD2(0.159597, 0.840403), blue: SIMD2(0.036598, 0.000105), white: d50)

    private static let sRGBOutline = Outline(sRGBBasis)
    private static let displayP3Outline = Outline(displayP3Basis)
    private static let rec2020Outline = Outline(rec2020Basis)
    private static let a98RGBOutline = Outline(a98RGBBasis)
    private static let proPhotoOutline = Outline(proPhotoBasis)

    private static let srgb = forms(CGColorSpace.sRGB, CGColorSpace.linearSRGB, CGColorSpace.extendedSRGB, CGColorSpace.extendedLinearSRGB)
    private static let p3 = forms(CGColorSpace.displayP3, CGColorSpace.linearDisplayP3, CGColorSpace.extendedDisplayP3, CGColorSpace.extendedLinearDisplayP3)
    private static let itur = forms(CGColorSpace.itur_2020, CGColorSpace.linearITUR_2020, CGColorSpace.extendedITUR_2020, CGColorSpace.extendedLinearITUR_2020)
    private static let adobe = forms(CGColorSpace.adobeRGB1998)
    private static let romm = forms(CGColorSpace.rommrgb)

    private static func forms(_ name: CFString, _ linear: CFString? = nil, _ extended: CFString? = nil, _ both: CFString? = nil) -> [CGColorSpace?] {
        let base = CGColorSpace(name: name)
        func space(_ name: CFString?, _ transform: (CGColorSpace) -> CGColorSpace?) -> CGColorSpace? { name.flatMap { name in CGColorSpace(name: name) } ?? base.flatMap(transform) }
        return [base, space(linear, CGColorSpaceCreateLinearized), space(extended, CGColorSpaceCreateExtended), space(both, CGColorSpaceCreateExtendedLinearized)]
    }

    public init?(_ space: CGColorSpace) {
        switch Self.allCases.first(where: { gamut in gamut.profile.spaces().contains(space) }) {
        case let gamut?: self = gamut
        case nil: return nil
        }
    }

    public var toXYZ: simd_double3x3 { profile.basis().toXYZ }
    public var fromXYZ: simd_double3x3 { profile.basis().fromXYZ }

    public var luminanceWeights: SIMD3<Float> { SIMD3(toXYZ.transpose[1]) }

    public var maximumChroma: Double { profile.outline().maximumChroma }

    private var profile: (spaces: () -> [CGColorSpace?], basis: () -> Basis, outline: () -> Outline, transfer: (gamma: Double, offset: Double, slope: Double, threshold: Double)) {
        let standard = (2.4, 0.055, 12.92, 0.04045)
        return switch self {
        case .sRGB: ({ Self.srgb }, { Self.sRGBBasis }, { Self.sRGBOutline }, standard)
        case .displayP3: ({ Self.p3 }, { Self.displayP3Basis }, { Self.displayP3Outline }, standard)
        case .rec2020: ({ Self.itur }, { Self.rec2020Basis }, { Self.rec2020Outline }, (1 / 0.45, 0.09929682680944, 4.5, 0.081242858298635))
        case .a98RGB: ({ Self.adobe }, { Self.a98RGBBasis }, { Self.a98RGBOutline }, (563.0 / 256, 0, 1, 0))
        case .proPhoto: ({ Self.romm }, { Self.proPhotoBasis }, { Self.proPhotoOutline }, (1.8, 0, 16, 1.0 / 32))
        }
    }

    // --- [CONVERSIONS]

    public func decode(_ encoded: SIMD3<Double>, mirrored: Bool = true) -> SIMD3<Double> {
        let (gamma, offset, slope, threshold) = profile.transfer
        let magnitude = abs(encoded)
        let curve = sign(encoded) * pow((magnitude + offset) / (1 + offset), SIMD3(repeating: gamma))
        return curve.replacing(with: encoded / slope, where: (mirrored ? magnitude : encoded) .<= threshold)
    }

    public func encode(_ linear: SIMD3<Double>, mirrored: Bool = true) -> SIMD3<Double> {
        let (gamma, offset, slope, threshold) = profile.transfer
        let straight = linear * slope
        let curve = sign(linear) * (pow(abs(linear), SIMD3(repeating: 1 / gamma)) * (1 + offset) - offset)
        return curve.replacing(with: straight, where: (mirrored ? abs(straight) : straight) .<= threshold)
    }

    public func conversion(to destination: Self) -> simd_double3x3 { self == destination ? matrix_identity_double3x3 : destination.fromXYZ * toXYZ }

    public func convert(_ linear: SIMD3<Double>, to destination: Self) -> SIMD3<Double> { self == destination ? linear : destination.fromXYZ * (toXYZ * linear) }

    // --- [QUARTZ]

    public func colorSpace(linear: Bool = false, extended: Bool = false) -> CGColorSpace? { profile.spaces()[(extended ? 2 : 0) + (linear ? 1 : 0)] }

    // --- [BOUNDARY]

    public func maximumChroma(lightness: Double, hue: Double, upTo limit: Double = .infinity) -> Double {
        let radians = normalizedAngle(hue) * .pi / 180
        let origin = oklabToRoots * SIMD3(lightness, 0, 0)
        let direction = oklabToRoots * SIMD3(0, cos(radians), sin(radians))
        let basis = profile.basis()
        let exit = basis.rootBounds.least.replacing(with: basis.rootBounds.most, where: direction .> 0)
        let rayLimits = (exit - origin) / direction
        let upper = max(0, min(limit, rayLimits.replacing(with: .infinity, where: direction .== 0).min()))
        func rgb(_ chroma: Double) -> SIMD3<Double> {
            let roots = origin + direction * chroma
            return basis.rootsToLinear * (roots * roots * roots)
        }

        func contained(_ chroma: Double) -> Double? {
            let channels = rgb(chroma)
            let roundoff = basis.roundoff * min(1, abs(channels).max())
            return channels.min() >= -roundoff && channels.max() <= 1 + roundoff ? chroma : nil
        }

        func boundary() -> Double? {
            let cubic = basis.rootsToLinear * (direction * direction * direction)
            let mixed = basis.rootsToLinear * (origin * direction * direction)
            let slope = basis.rootsToLinear * (origin * origin * direction)
            let discriminant = mixed * mixed - cubic * slope
            let extrema = cubic.indices.lazy.filter { discriminant[$0] > 0 }.flatMap { channel -> [Double] in
                let q: Double = -mixed[channel] - copysign(discriminant[channel].squareRoot(), mixed[channel])
                return [q / cubic[channel], slope[channel] / q].filter { $0 > 0 && $0 < upper }
            }
            let boundaries = [upper] + extrema.sorted(by: >) + [0]
            return boundaries.adjacentPairs().firstNonNil { high, low in
                let rising = rgb(high) .> rgb(low)
                return firstAccepted(from: high, to: low, steps: Double.significandBitCount) { chroma in
                    chroma
                } where: { chroma in
                    let channels = rgb(chroma)
                    return channels.replacing(with: 1 - channels, where: rising).min() >= 0
                }.flatMap(contained)
            }
        }
        return contained(upper) ?? boundary() ?? 0
    }

    public func cusp(hue: Double) -> PerceptualColor.OKLCH {
        let toXYZ = toXYZ
        let hue = normalizedAngle(hue)
        func offset(_ color: PerceptualColor.OKLCH) -> Double { ((color.hue ?? hue) - hue).remainder(dividingBy: 360) }
        func color(_ rgb: SIMD3<Double>) -> PerceptualColor.OKLCH { PerceptualColor(xyz: toXYZ * rgb).oklch }

        let offsets = profile.outline().points.lazy.map { point in (rgb: point.rgb, angle: offset(point.color)) }
        let crossed = offsets.adjacentPairs().filter { near, far in near.angle.sign != far.angle.sign && abs(near.angle - far.angle) < 180 }
        let crossings = crossed.compactMap { near, far in
            firstAccepted(from: 0, to: 1, steps: Double.significandBitCount) { ratio in
                color(near.rgb + (far.rgb - near.rgb) * ratio)
            } where: { candidate in
                offset(candidate).sign == far.angle.sign
            }
        }
        return crossings.max { lhs, rhs in lhs.chroma < rhs.chroma } ?? PerceptualColor.OKLCH(lightness: 0, chroma: 0, hue: nil)
    }
}

struct ChromaticAdaptation: Sendable {
    static let bradford = Self(rows: [SIMD3(0.8951, 0.2664, -0.1614), SIMD3(-0.7502, 1.7135, 0.0367), SIMD3(0.0389, -0.0685, 1.0296)])
    static let cat16 = Self(rows: [SIMD3(0.401288, 0.650173, -0.051461), SIMD3(-0.250268, 1.204414, 0.045854), SIMD3(-0.002079, 0.048952, 0.953127)])

    let toCones: simd_double3x3
    let fromCones: simd_double3x3

    private init(rows: [SIMD3<Double>]) {
        toCones = simd_double3x3(rows: rows)
        fromCones = toCones.inverse
    }

    func matrix(from source: SIMD3<Double>, to destination: SIMD3<Double>) -> simd_double3x3 { fromCones * simd_double3x3(diagonal: (toCones * destination) / (toCones * source)) * toCones }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func normalizedAngle(_ angle: Double, turn: Double = 360) -> Double {
    let wrapped = angle.truncatingRemainder(dividingBy: turn)
    return wrapped < 0 ? wrapped + turn : wrapped
}

private func stimulus(_ chromaticity: SIMD2<Double>) -> SIMD3<Double> { SIMD3(chromaticity.x, chromaticity.y, 1 - chromaticity.x - chromaticity.y) / chromaticity.y }
