internal import Algorithms
public import CoreGraphics
public import simd

// --- [VALUES] --------------------------------------------------------------------------

private let d65 = SIMD2(0.3127, 0.3290)
private let d50 = SIMD2(0.3457, 0.3585)

let whiteD65 = stimulus(d65)
let whiteD50 = stimulus(d50)

let extendedLinearDisplayP3 = Gamut.displayP3.colorSpace(linear: true, extended: true)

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
            let least = weights.indices.reduce(SIMD3<Double>.zero) { sum, column in sum + simd_min(linearToLMS[column], .zero) }
            let most = weights.indices.reduce(SIMD3<Double>.zero) { sum, column in sum + simd_max(linearToLMS[column], .zero) }
            rootBounds = (cbrt(least), cbrt(most))
        }
    }

    private struct Outline: Sendable {
        let points: [(rgb: SIMD3<Double>, lab: SIMD3<Double>)]
        let runs: [Range<Int>]
        let maximumChroma: Double

        init(_ basis: Basis) {
            let corners: [SIMD3<Double>] = [SIMD3(1, 0, 0), SIMD3(1, 1, 0), SIMD3(0, 1, 0), SIMD3(0, 1, 1), SIMD3(0, 0, 1), SIMD3(1, 0, 1), SIMD3(1, 0, 0)]
            let steps = 0..<64
            let edges = product(corners.adjacentPairs(), steps).lazy.map { edge, step in edge.0 + (edge.1 - edge.0) * (Double(step) / Double(steps.count)) }
            let points = chain(edges, corners.suffix(1)).map { rgb in (rgb: rgb, lab: PerceptualColor(xyz: basis.toXYZ * rgb).oklab) }
            self.points = points
            func direction(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> FloatingPointSign { (a.y * b.z - a.z * b.y).sign }
            runs = points.indices.dropLast().chunked { left, right in
                let (a, b, c) = (points[left].lab, points[right].lab, points[right + 1].lab)
                return a.y.sign == b.y.sign && b.y.sign == c.y.sign && a.z.sign == b.z.sign && b.z.sign == c.z.sign && direction(a, b) == direction(b, c)
            }
            maximumChroma = points.lazy.map { point in hypot(point.lab.y, point.lab.z) }.max() ?? 0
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

    private static func forms(_ name: CFString, _ linear: CFString? = nil, _ extended: CFString? = nil, _ both: CFString? = nil) -> [4 of CGColorSpace?] {
        let base = CGColorSpace(name: name)
        func space(_ name: CFString?, _ transform: (CGColorSpace) -> CGColorSpace?) -> CGColorSpace? { name.flatMap { name in CGColorSpace(name: name) } ?? base.flatMap(transform) }
        return [base, space(linear, CGColorSpaceCreateLinearized), space(extended, CGColorSpaceCreateExtended), space(both, CGColorSpaceCreateExtendedLinearized)]
    }

    public init?(_ space: CGColorSpace) {
        let matched = Self.allCases.first { gamut in
            let forms = gamut.spaces
            return forms.indices.contains { index in forms[index] == space }
        }
        switch matched {
        case let gamut?: self = gamut
        case nil: return nil
        }
    }

    public var toXYZ: simd_double3x3 { basis.toXYZ }
    public var fromXYZ: simd_double3x3 { basis.fromXYZ }

    public var luminanceWeights: SIMD3<Float> { SIMD3(toXYZ.transpose[1]) }

    public var maximumChroma: Double { outline.maximumChroma }

    private var basis: Basis {
        switch self {
        case .sRGB: Self.sRGBBasis
        case .displayP3: Self.displayP3Basis
        case .rec2020: Self.rec2020Basis
        case .a98RGB: Self.a98RGBBasis
        case .proPhoto: Self.proPhotoBasis
        }
    }

    private var outline: Outline {
        switch self {
        case .sRGB: Self.sRGBOutline
        case .displayP3: Self.displayP3Outline
        case .rec2020: Self.rec2020Outline
        case .a98RGB: Self.a98RGBOutline
        case .proPhoto: Self.proPhotoOutline
        }
    }

    private var spaces: [4 of CGColorSpace?] {
        switch self {
        case .sRGB: Self.srgb
        case .displayP3: Self.p3
        case .rec2020: Self.itur
        case .a98RGB: Self.adobe
        case .proPhoto: Self.romm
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

    // --- [CONVERSIONS] -----------------------------------------------------------------

    public func decode(_ encoded: SIMD3<Double>, mirrored: Bool = true) -> SIMD3<Double> {
        let (gamma, offset, slope, threshold) = transfer
        let magnitude = abs(encoded)
        let curve = sign(encoded) * pow((magnitude + offset) / (1 + offset), SIMD3(repeating: gamma))
        return curve.replacing(with: encoded / slope, where: (mirrored ? magnitude : encoded) .<= threshold)
    }

    public func encode(_ linear: SIMD3<Double>, mirrored: Bool = true) -> SIMD3<Double> {
        let (gamma, offset, slope, threshold) = transfer
        let straight = linear * slope
        let curve = sign(linear) * (pow(abs(linear), SIMD3(repeating: 1 / gamma)) * (1 + offset) - offset)
        return curve.replacing(with: straight, where: (mirrored ? abs(straight) : straight) .<= threshold)
    }

    public func conversion(to destination: Self) -> simd_double3x3 { self == destination ? matrix_identity_double3x3 : destination.fromXYZ * toXYZ }

    public func convert(_ linear: SIMD3<Double>, to destination: Self) -> SIMD3<Double> { self == destination ? linear : destination.fromXYZ * (toXYZ * linear) }

    // --- [QUARTZ] ----------------------------------------------------------------------

    public func colorSpace(linear: Bool = false, extended: Bool = false) -> CGColorSpace? { spaces[(extended ? 2 : 0) + (linear ? 1 : 0)] }

    static func extendedLinear(_ space: CGColorSpace) -> Self? {
        CGColorSpaceUsesExtendedRange(space) ? [Self.displayP3, .sRGB, .rec2020].first { $0.colorSpace(linear: true, extended: true) == space } : nil
    }

    // --- [BOUNDARY] --------------------------------------------------------------------

    public func maximumChroma(lightness: Double, hue: Double, upTo limit: Double = .infinity) -> Double { boundary(lightness: lightness, axis: hueDirection(hue), upTo: limit).chroma }

    func boundary(lightness: Double, axis: SIMD2<Double>, upTo limit: Double) -> (chroma: Double, linear: SIMD3<Double>) {
        let basis = basis
        let origin = oklabToRoots[0] * lightness
        let direction = (oklabToRoots[1] * axis.x).addingProduct(oklabToRoots[2], axis.y)
        let exit = basis.rootBounds.least.replacing(with: basis.rootBounds.most, where: direction .> 0)
        let rayLimits = (exit - origin) / direction
        let upper = max(0, min(limit, rayLimits.replacing(with: .infinity, where: direction .== 0).min()))

        func sample(_ chroma: Double) -> (chroma: Double, linear: SIMD3<Double>) {
            let roots = origin.addingProduct(direction, chroma)
            return (chroma, basis.rootsToLinear * (roots * roots * roots))
        }

        func contains(_ channels: SIMD3<Double>) -> Bool {
            let roundoff = basis.roundoff * min(1, abs(channels).max())
            return all(channels .>= -roundoff) && all(channels .<= 1 + roundoff)
        }

        func extrema() -> (SIMD3<Double>, SIMD3<Double>) {
            let squared = direction * direction
            let cubic = basis.rootsToLinear * (squared * direction)
            let mixed = basis.rootsToLinear * (origin * squared)
            let slope = basis.rootsToLinear * (origin * origin * direction)
            let discriminant = (mixed * mixed).addingProduct(-cubic, slope)
            let radius = simd_max(discriminant, .zero).squareRoot()
            let q = -mixed - radius.replacing(with: -radius, where: mixed .< 0)
            let real = discriminant .> 0
            return (SIMD3<Double>.zero.replacing(with: q / cubic, where: real), SIMD3<Double>.zero.replacing(with: slope / q, where: real))
        }

        func previous(_ roots: SIMD3<Double>, before high: Double) -> Double { SIMD3<Double>.zero.replacing(with: roots, where: (roots .> 0) .& (roots .< high)).max() }

        func search(_ outer: (chroma: Double, linear: SIMD3<Double>), between roots: (SIMD3<Double>, SIMD3<Double>)) -> (Double, SIMD3<Double>) {
            let low = max(previous(roots.0, before: outer.chroma), previous(roots.1, before: outer.chroma))
            let inner = sample(low)
            let rising = outer.linear .> inner.linear
            func entered(_ point: (chroma: Double, linear: SIMD3<Double>)) -> Bool { all(point.linear.replacing(with: 1 - point.linear, where: rising) .>= 0) }
            let candidate: (chroma: Double, linear: SIMD3<Double>) =
                switch (entered(outer), entered(inner)) {
                case (true, _): outer
                case (false, false): inner
                case (false, true): refined(from: outer.chroma, to: (low, inner), steps: Double.significandBitCount + 1, along: sample, where: entered)
                }
            return switch (contains(candidate.linear), low > 0) {
            case (true, _): candidate
            case (false, true): search(inner, between: roots)
            case (false, false): inner
            }
        }
        let end = sample(upper)
        return upper > 0 && !contains(end.linear) ? search(end, between: extrema()) : end
    }

    public func cusp(hue: Double) -> PerceptualColor.OKLCH {
        let toXYZ = toXYZ
        let axis = hueDirection(hue)
        let normal = SIMD3(0, -axis.y, axis.x)
        func offset(_ lab: SIMD3<Double>) -> Double { simd_dot(normal, lab) }

        let (points, runs) = (outline.points, outline.runs)
        let crossed = runs.lazy.compactMap { run -> Int? in
            let start = offset(points[run.lowerBound].lab).sign
            let index = run.partitioningIndex { offset(points[$0 + 1].lab).sign != start }
            let near = points[index].lab
            return index < run.endIndex && simd_dot(SIMD2(near.y, near.z), axis) > 0 ? index : nil
        }
        let crossings = crossed.map { index in
            let (near, far) = (points[index], points[index + 1])
            let sign = offset(far.lab).sign
            let delta = far.rgb - near.rgb
            return refined(from: 0, to: (1, far.lab), steps: Double.significandBitCount + 1) { ratio in
                PerceptualColor(xyz: toXYZ * near.rgb.addingProduct(delta, ratio)).oklab
            } where: { lab in
                offset(lab).sign == sign
            }
        }
        let tip = crossings.max { left, right in hypot(left.y, left.z) < hypot(right.y, right.z) }
        return tip.map { lab in PerceptualColor.OKLCH(lightness: lab.x, chroma: hypot(lab.y, lab.z), hue: normalizedAngle(hue)) } ?? PerceptualColor.OKLCH(lightness: 0, chroma: 0, hue: nil)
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

func hueDirection(_ hue: Double) -> SIMD2<Double> {
    let angle = normalizedAngle(hue)
    return sinpi(SIMD2(angle + 90, angle) / 180)
}

private func stimulus(_ chromaticity: SIMD2<Double>) -> SIMD3<Double> { SIMD3(chromaticity.x, chromaticity.y, 1 - chromaticity.x - chromaticity.y) / chromaticity.y }
