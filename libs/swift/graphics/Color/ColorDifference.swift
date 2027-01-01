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
            let ratio = min(chroma, 25) / max(chroma, 25)
            let square = ratio * ratio
            let seventh = square * square * square * ratio
            return ((chroma <= 25 ? seventh : 1) / (1 + seventh)).squareRoot()
        }
        let redGreen = SIMD2(reference.y, sample.y)
        let yellowBlue = SIMD2(reference.z, sample.z)
        let adjusted = redGreen * (1.5 - 0.5 * compensation(hypot(redGreen, yellowBlue).sum() / 2))
        let chromas = hypot(adjusted, yellowBlue)
        let angles = atan2(yellowBlue, adjusted) * (180 / Double.pi)
        let hues = angles.replacing(with: angles + 360, where: angles .< 0)
        let apart = hues.y - hues.x
        let sum = hues.sum()
        let (turn, hue): (Double, Double) =
            switch (chromas.min() == 0, abs(apart) > 180 + 1e-9) {
            case (true, _): (0, sum)
            case (false, false): (apart, sum / 2)
            case (false, true): (apart - copysign(360, apart), (sum < 360 ? sum + 360 : sum - 360) / 2)
            }
        let chroma = chromas.sum() / 2
        let deviation = (reference.x + sample.x) / 2 - 50
        let harmonics = cospi(SIMD4(hue - 30, 2 * hue, 3 * hue + 6, 4 * hue - 63) / 180)
        let hueWeight = 1 + simd_dot(harmonics, SIMD4(-0.17, 0.24, 0.32, -0.20))
        let blue = (hue - 275) / 25
        let sines = sinpi(SIMD2(turn / 360, exp(-blue * blue) / 3))
        let lightnessWeight = 1 + 0.015 * deviation * (deviation / hypot(deviation, Double(20).squareRoot()))
        let lightnessTerm = (sample.x - reference.x) / lightnessWeight
        let chromaTerm = (chromas.y - chromas.x) / (1 + 0.045 * chroma)
        let roots = chromas.squareRoot()
        let hueTerm = roots.x * roots.y / (1 + 0.015 * chroma * hueWeight) * (2 * sines.x)
        let rotation = -2 * compensation(chroma) * sines.y
        return (simd_length_squared(SIMD3(lightnessTerm, chromaTerm, hueTerm)) + rotation * chromaTerm * hueTerm).squareRoot()
    }
}
