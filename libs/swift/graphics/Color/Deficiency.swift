internal import simd

// --- [VALUES] --------------------------------------------------------------------------

private let ss2000FromXYZ = simd_double3x3(rows: [SIMD3(0.210576, 0.855098, -0.0396983), SIMD3(-0.417076, 1.17726, 0.0722496), SIMD3(0.0, 0.0, 0.516573)])

private let ss2000ToXYZ = ss2000FromXYZ.inverse

// --- [TYPES] ---------------------------------------------------------------------------

public enum ConeType: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
    case l
    case m
    case s

    fileprivate var unitAxis: SIMD3<Double> {
        switch self {
        case .l: SIMD3(1, 0, 0)
        case .m: SIMD3(0, 1, 0)
        case .s: SIMD3(0, 0, 1)
        }
    }
}

extension ConeType {
    private static let redGreenAnchors: [SIMD3<Double>] = [SIMD3(0.1421, 0.1126, 1.0419), SIMD3(0.8425, 0.9154, 0.0018)]
    private static let blueYellowAnchors: [SIMD3<Double>] = [SIMD3(0.05795, 0.1693, 0.6162), SIMD3(0.1649, 0.061, 0.0)]

    private static let projectionBases = Dictionary(
        uniqueKeysWithValues: allCases.map { cone in
            let white = ss2000FromXYZ * d65WhiteXYZ
            let anchors = cone == .s ? blueYellowAnchors : redGreenAnchors
            return (cone, anchors.map { simd_double3x3(cone.unitAxis, ss2000FromXYZ * $0, white).inverse })
        })

    private static let protanomalyMatrices: [simd_double3x3] = [
        rowMatrix((1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0)), rowMatrix((0.856167, 0.182038, -0.038205), (0.029342, 0.955115, 0.015544), (-0.00288, -0.001563, 1.004443)),
        rowMatrix((0.734766, 0.334872, -0.069637), (0.05184, 0.919198, 0.028963), (-0.004928, -0.004209, 1.009137)),
        rowMatrix((0.630323, 0.465641, -0.095964), (0.069181, 0.890046, 0.040773), (-0.006308, -0.007724, 1.014032)),
        rowMatrix((0.539009, 0.579343, -0.118352), (0.082546, 0.866121, 0.051332), (-0.007136, -0.011959, 1.019095)),
        rowMatrix((0.458064, 0.679578, -0.137642), (0.092785, 0.846313, 0.060902), (-0.007494, -0.016807, 1.024301)),
        rowMatrix((0.38545, 0.769005, -0.154455), (0.100526, 0.829802, 0.069673), (-0.007442, -0.02219, 1.029632)),
        rowMatrix((0.319627, 0.849633, -0.169261), (0.106241, 0.815969, 0.07779), (-0.007025, -0.028051, 1.035076)),
        rowMatrix((0.259411, 0.923008, -0.18242), (0.110296, 0.80434, 0.085364), (-0.006276, -0.034346, 1.040622)),
        rowMatrix((0.203876, 0.990338, -0.194214), (0.112975, 0.794542, 0.092483), (-0.005222, -0.041043, 1.046265)),
        rowMatrix((0.152286, 1.052583, -0.204868), (0.114503, 0.786281, 0.099216), (-0.003882, -0.048116, 1.051998))
    ]

    private static let deuteranomalyMatrices: [simd_double3x3] = [
        rowMatrix((1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0)), rowMatrix((0.866435, 0.177704, -0.044139), (0.049567, 0.939063, 0.01137), (-0.003453, 0.007233, 0.99622)),
        rowMatrix((0.760729, 0.319078, -0.079807), (0.090568, 0.889315, 0.020117), (-0.006027, 0.013325, 0.992702)),
        rowMatrix((0.675425, 0.43385, -0.109275), (0.125303, 0.847755, 0.026942), (-0.00795, 0.018572, 0.989378)),
        rowMatrix((0.605511, 0.52856, -0.134071), (0.155318, 0.812366, 0.032316), (-0.009376, 0.023176, 0.9862)),
        rowMatrix((0.547494, 0.607765, -0.155259), (0.181692, 0.781742, 0.036566), (-0.01041, 0.027275, 0.983136)),
        rowMatrix((0.498864, 0.674741, -0.173604), (0.205199, 0.754872, 0.039929), (-0.011131, 0.030969, 0.980162)),
        rowMatrix((0.457771, 0.731899, -0.18967), (0.226409, 0.731012, 0.042579), (-0.011595, 0.034333, 0.977261)),
        rowMatrix((0.422823, 0.781057, -0.203881), (0.245752, 0.709602, 0.044646), (-0.011843, 0.037423, 0.974421)),
        rowMatrix((0.392952, 0.82361, -0.216562), (0.263559, 0.69021, 0.046232), (-0.01191, 0.040281, 0.97163)),
        rowMatrix((0.367322, 0.860646, -0.227968), (0.280085, 0.672501, 0.047413), (-0.01182, 0.04294, 0.968881))
    ]

    fileprivate var anomalyMatrices: [simd_double3x3]? {
        switch self {
        case .l: Self.protanomalyMatrices
        case .m: Self.deuteranomalyMatrices
        case .s: nil
        }
    }

    fileprivate func deprived(_ lms: SIMD3<Double>, severity: Double) -> SIMD3<Double> {
        let coordinates = Self.projectionBases[self, default: []].map { $0 * lms }
        let along = coordinates.max { lhs, rhs in lhs.y < rhs.y }?.x ?? 0
        return lms - unitAxis * (severity * along)
    }

    fileprivate func redistribute(_ error: SIMD3<Double>) -> SIMD3<Double> {
        let loss = simd_dot(error, unitAxis)
        return (error + SIMD3(repeating: 0.7 * loss)) * (SIMD3.one - unitAxis)
    }

    private static func rowMatrix(_ r0: (Double, Double, Double), _ r1: (Double, Double, Double), _ r2: (Double, Double, Double)) -> simd_double3x3 {
        simd_double3x3(rows: [SIMD3(r0.0, r0.1, r0.2), SIMD3(r1.0, r1.1, r1.2), SIMD3(r2.0, r2.1, r2.2)])
    }
}

public enum ColorDeficiency: Hashable, Codable, Sendable {
    case dichromacy(cone: ConeType)
    case anomaly(cone: ConeType, severity: Double)
    case monochromacy

    public static let standardDichromacies: [Self] = ConeType.allCases.map { cone in .dichromacy(cone: cone) }
}

extension ColorDeficiency {
    public func simulate(_ color: PerceptualColor) -> PerceptualColor {
        switch self {
        case .dichromacy(let cone): PerceptualColor(xyz: ss2000ToXYZ * cone.deprived(ss2000FromXYZ * color.xyz, severity: 1), alpha: color.alpha, headroom: color.headroom)
        case .anomaly(_, 0): color
        case .anomaly(let cone, let severity):
            {
                let amount = severity.isNaN ? 0 : min(max(severity, 0), 1)
                return cone.anomalyMatrices.map { table in
                    let matrix = interpolatedMatrix(table, severity: amount)
                    return PerceptualColor(gamut: .sRGB, linear: matrix * color.linear(.sRGB), alpha: color.alpha, headroom: color.headroom)
                } ?? PerceptualColor(xyz: ss2000ToXYZ * cone.deprived(ss2000FromXYZ * color.xyz, severity: amount), alpha: color.alpha, headroom: color.headroom)
            }()
        case .monochromacy: PerceptualColor(xyz: d65WhiteXYZ * color.luminance, alpha: color.alpha, headroom: color.headroom)
        }
    }

    public func daltonize(_ color: PerceptualColor, redistributeError: ((SIMD3<Double>) -> SIMD3<Double>)? = nil) -> PerceptualColor {
        let linear = color.linear(.sRGB)
        let simulated = simulate(color).linear(.sRGB)
        let error = linear - simulated
        let shift: SIMD3<Double> =
            switch (redistributeError, self) {
            case (let redistribute?, _): redistribute(error)
            case (nil, .dichromacy(let cone)), (nil, .anomaly(let cone, _)): cone.redistribute(error)
            case (nil, .monochromacy): .zero
            }
        return shift == .zero ? color : PerceptualColor(gamut: .sRGB, linear: linear + shift, alpha: color.alpha, headroom: color.headroom)
    }

    public static func isConfusable(
        _ lhs: PerceptualColor, _ rhs: PerceptualColor, deficiencies: [Self]? = nil, minimumDistance: Double = PerceptualColor.jnd, method: ColorDifferenceMethod = .ok
    ) -> Bool {
        let checked = deficiencies ?? standardDichromacies
        return checked.contains { deficiency in deficiency.simulate(lhs).deltaE(to: deficiency.simulate(rhs), method: method) < minimumDistance }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func interpolatedMatrix(_ table: [simd_double3x3], severity: Double) -> simd_double3x3 {
    let scaled = min(max(severity, 0.0), 1.0) * Double(table.count - 1)
    let index = Int(floor(scaled))
    let weight = scaled - Double(index)
    let lower = table[index]
    let upper = table[min(index + 1, table.count - 1)]
    return lower + (upper - lower) * weight
}
