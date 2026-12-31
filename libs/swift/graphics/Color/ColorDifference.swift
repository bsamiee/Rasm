internal import Foundation
internal import simd

// --- [VALUES] --------------------------------------------------------------------------

private let d65ToD50 = ChromaticAdaptation.bradford.matrix(from: whiteD65, to: whiteD50)
private let d50ToD65 = d65ToD50.inverse

private let kappa: Double = 24389 / 27

// --- [TYPES] ---------------------------------------------------------------------------

extension PerceptualColor {
    public enum Difference: Hashable, Sendable {
        case ok
        case cie76
        case cie2000
        case cam16(ViewingConditions)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PerceptualColor {
    public init(cieLab: SIMD3<Double>, alpha: Double = 1, headroom: Double? = nil) {
        let lightness = (cieLab.x + 16) / 116
        let response = SIMD3(lightness + cieLab.y / 500, lightness, lightness - cieLab.z / 200)
        let cubed = response * response * response
        let straight: SIMD3<Double> = (response * 116 - 16) / kappa
        let relative = cubed.replacing(with: straight, where: response .<= 6.0 / 29)
        self.init(xyz: d50ToD65 * (relative * whiteD50), alpha: alpha, headroom: headroom)
    }

    public var cieLab: SIMD3<Double> {
        let relative = (d65ToD50 * xyz) / whiteD50
        let straight: SIMD3<Double> = (relative * kappa + 16) / 116
        let response = cbrt(relative).replacing(with: straight, where: relative .<= 216.0 / 24389)
        return SIMD3(116 * response.y - 16, 500 * (response.x - response.y), 200 * (response.y - response.z))
    }

    public func deltaE(to other: Self, method: Difference = .ok) -> Double {
        switch method {
        case .ok: simd_distance(oklab, other.oklab)
        case .cie76: simd_distance(cieLab, other.cieLab)
        case .cie2000: Self.deltaE2000(cieLab, other.cieLab)
        case .cam16(let conditions): simd_distance(conditions.ucs(of: self), conditions.ucs(of: other))
        }
    }

    private static func deltaE2000(_ reference: SIMD3<Double>, _ sample: SIMD3<Double>) -> Double {
        func compensation(_ chroma: Double) -> Double {
            let seventh = pow(chroma, 7)
            return sqrt(seventh / (seventh + 6_103_515_625))
        }
        let expansion = 1.5 - 0.5 * compensation((hypot(reference.y, reference.z) + hypot(sample.y, sample.z)) / 2)
        func polar(_ lab: SIMD3<Double>) -> (chroma: Double, hue: Double) { (hypot(expansion * lab.y, lab.z), normalizedAngle(atan2(lab.z, expansion * lab.y) * 180 / .pi)) }
        func cosine(_ degrees: Double) -> Double { cos(degrees * .pi / 180) }

        let (first, second) = (polar(reference), polar(sample))
        let apart = second.hue - first.hue
        let turn = abs(apart) > 180 + 1e-9 ? apart.remainder(dividingBy: 360) : apart
        let hue = first.chroma * second.chroma == 0 ? first.hue + second.hue : normalizedAngle(first.hue + turn / 2)
        let chroma = (first.chroma + second.chroma) / 2
        let offset = pow((reference.x + sample.x) / 2 - 50, 2)
        let hueWeight = 1 - 0.17 * cosine(hue - 30) + 0.24 * cosine(2 * hue) + 0.32 * cosine(3 * hue + 6) - 0.20 * cosine(4 * hue - 63)
        let lightnessTerm = (sample.x - reference.x) / (1 + 0.015 * offset / sqrt(20 + offset))
        let chromaTerm = (second.chroma - first.chroma) / (1 + 0.045 * chroma)
        let hueTerm = 2 * sqrt(first.chroma * second.chroma) * sin(turn * .pi / 360) / (1 + 0.015 * chroma * hueWeight)
        let rotation = -2 * compensation(chroma) * sin(.pi / 3 * exp(-pow((hue - 275) / 25, 2)))
        return sqrt(lightnessTerm * lightnessTerm + chromaTerm * chromaTerm + hueTerm * hueTerm + rotation * chromaTerm * hueTerm)
    }
}
