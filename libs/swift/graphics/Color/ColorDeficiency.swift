internal import simd

// --- [VALUES] --------------------------------------------------------------------------

private let xyzToCones = simd_double3x3(rows: [SIMD3(0.210576, 0.855098, -0.0396983), SIMD3(-0.417076, 1.17726, 0.0722496), SIMD3(0.0, 0.0, 0.516573)])
private let conesToXYZ = xyzToCones.inverse

private let protanomaly: [11 of simd_double3x3] = [
    matrix_identity_double3x3, simd_double3x3(SIMD3(0.856167, 0.182038, -0.038205), SIMD3(0.029342, 0.955115, 0.015544), SIMD3(-0.00288, -0.001563, 1.004443)).transpose,
    simd_double3x3(SIMD3(0.734766, 0.334872, -0.069637), SIMD3(0.05184, 0.919198, 0.028963), SIMD3(-0.004928, -0.004209, 1.009137)).transpose,
    simd_double3x3(SIMD3(0.630323, 0.465641, -0.095964), SIMD3(0.069181, 0.890046, 0.040773), SIMD3(-0.006308, -0.007724, 1.014032)).transpose,
    simd_double3x3(SIMD3(0.539009, 0.579343, -0.118352), SIMD3(0.082546, 0.866121, 0.051332), SIMD3(-0.007136, -0.011959, 1.019095)).transpose,
    simd_double3x3(SIMD3(0.458064, 0.679578, -0.137642), SIMD3(0.092785, 0.846313, 0.060902), SIMD3(-0.007494, -0.016807, 1.024301)).transpose,
    simd_double3x3(SIMD3(0.38545, 0.769005, -0.154455), SIMD3(0.100526, 0.829802, 0.069673), SIMD3(-0.007442, -0.02219, 1.029632)).transpose,
    simd_double3x3(SIMD3(0.319627, 0.849633, -0.169261), SIMD3(0.106241, 0.815969, 0.07779), SIMD3(-0.007025, -0.028051, 1.035076)).transpose,
    simd_double3x3(SIMD3(0.259411, 0.923008, -0.18242), SIMD3(0.110296, 0.80434, 0.085364), SIMD3(-0.006276, -0.034346, 1.040622)).transpose,
    simd_double3x3(SIMD3(0.203876, 0.990338, -0.194214), SIMD3(0.112975, 0.794542, 0.092483), SIMD3(-0.005222, -0.041043, 1.046265)).transpose,
    simd_double3x3(SIMD3(0.152286, 1.052583, -0.204868), SIMD3(0.114503, 0.786281, 0.099216), SIMD3(-0.003882, -0.048116, 1.051998)).transpose
]

private let deuteranomaly: [11 of simd_double3x3] = [
    matrix_identity_double3x3, simd_double3x3(SIMD3(0.866435, 0.177704, -0.044139), SIMD3(0.049567, 0.939063, 0.01137), SIMD3(-0.003453, 0.007233, 0.99622)).transpose,
    simd_double3x3(SIMD3(0.760729, 0.319078, -0.079807), SIMD3(0.090568, 0.889315, 0.020117), SIMD3(-0.006027, 0.013325, 0.992702)).transpose,
    simd_double3x3(SIMD3(0.675425, 0.43385, -0.109275), SIMD3(0.125303, 0.847755, 0.026942), SIMD3(-0.00795, 0.018572, 0.989378)).transpose,
    simd_double3x3(SIMD3(0.605511, 0.52856, -0.134071), SIMD3(0.155318, 0.812366, 0.032316), SIMD3(-0.009376, 0.023176, 0.9862)).transpose,
    simd_double3x3(SIMD3(0.547494, 0.607765, -0.155259), SIMD3(0.181692, 0.781742, 0.036566), SIMD3(-0.01041, 0.027275, 0.983136)).transpose,
    simd_double3x3(SIMD3(0.498864, 0.674741, -0.173604), SIMD3(0.205199, 0.754872, 0.039929), SIMD3(-0.011131, 0.030969, 0.980162)).transpose,
    simd_double3x3(SIMD3(0.457771, 0.731899, -0.18967), SIMD3(0.226409, 0.731012, 0.042579), SIMD3(-0.011595, 0.034333, 0.977261)).transpose,
    simd_double3x3(SIMD3(0.422823, 0.781057, -0.203881), SIMD3(0.245752, 0.709602, 0.044646), SIMD3(-0.011843, 0.037423, 0.974421)).transpose,
    simd_double3x3(SIMD3(0.392952, 0.82361, -0.216562), SIMD3(0.263559, 0.69021, 0.046232), SIMD3(-0.01191, 0.040281, 0.97163)).transpose,
    simd_double3x3(SIMD3(0.367322, 0.860646, -0.227968), SIMD3(0.280085, 0.672501, 0.047413), SIMD3(-0.01182, 0.04294, 0.968881)).transpose
]

// --- [TYPES] ---------------------------------------------------------------------------

public enum ColorDeficiency: Hashable, Codable, Sendable {
    public enum Cone: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
        case l
        case m
        case s

        private struct Projection: Sendable {
            let direction: SIMD3<Double>
            let separation: SIMD3<Double>
            let first: SIMD3<Double>
            let second: SIMD3<Double>

            init(_ cone: Cone) {
                let white = xyzToCones * whiteD65
                func plane(_ anchor: SIMD3<Double>) -> simd_double3x3 { (simd_double3x3(cone.axis, xyzToCones * anchor, white).inverse * xyzToCones).transpose }
                let a = plane(cone == .s ? SIMD3(0.05795, 0.1693, 0.6162) : SIMD3(0.1421, 0.1126, 1.0419))
                let b = plane(cone == .s ? SIMD3(0.1649, 0.061, 0) : SIMD3(0.8425, 0.9154, 0.0018))
                direction = conesToXYZ * cone.axis
                separation = a[1] - b[1]
                (first, second) = (a[0], b[0])
            }
        }

        private static let long = Projection(.l)
        private static let medium = Projection(.m)
        private static let short = Projection(.s)

        private var axis: SIMD3<Double> {
            switch self {
            case .l: SIMD3(1, 0, 0)
            case .m: SIMD3(0, 1, 0)
            case .s: SIMD3(0, 0, 1)
            }
        }

        fileprivate func projected(_ color: PerceptualColor, severity: Double) -> PerceptualColor {
            let projection =
                switch self {
                case .l: Self.long
                case .m: Self.medium
                case .s: Self.short
                }
            let plane = simd_dot(projection.separation, color.xyz) < 0 ? projection.second : projection.first
            let loss = severity * simd_dot(plane, color.xyz)
            return PerceptualColor(xyz: color.xyz.addingProduct(projection.direction, -loss), alpha: color.alpha, headroom: color.headroom)
        }

        fileprivate func redistributed(_ error: SIMD3<Double>) -> SIMD3<Double> { (error + 0.7 * simd_dot(error, axis)) * (.one - axis) }
    }

    case dichromacy(cone: Cone)
    case anomaly(cone: Cone, severity: Double)
    case monochromacy

    public static let dichromacies = Cone.allCases.map(Self.dichromacy)

    public func simulate(_ color: PerceptualColor) -> PerceptualColor {
        switch self {
        case .dichromacy(let cone): return cone.projected(color, severity: 1)
        case .anomaly(_, let severity) where severity.isNaN || severity <= 0: return color
        case .anomaly(let cone, let severity):
            let amount = min(severity, 1)
            func interpolated(_ matrices: Span<simd_double3x3>) -> PerceptualColor {
                let scaled = amount * Double(matrices.count - 1)
                let index = min(Int(scaled), matrices.count - 2)
                let matrix = matrices[index] + (matrices[index + 1] - matrices[index]) * (scaled - Double(index))
                return PerceptualColor(gamut: .sRGB, linear: matrix * color.linear(.sRGB), alpha: color.alpha, headroom: color.headroom)
            }
            return switch cone {
            case .l: interpolated(protanomaly.span)
            case .m: interpolated(deuteranomaly.span)
            case .s: cone.projected(color, severity: amount)
            }
        case .monochromacy: return PerceptualColor(xyz: whiteD65 * color.luminance, alpha: color.alpha, headroom: color.headroom)
        }
    }

    public func daltonize(_ color: PerceptualColor, redistributing redistribution: ((SIMD3<Double>) -> SIMD3<Double>)? = nil) -> PerceptualColor {
        let linear = color.linear(.sRGB)
        let error = linear - simulate(color).linear(.sRGB)
        let shift: SIMD3<Double> =
            switch self {
            case .dichromacy(let cone), .anomaly(let cone, _): (redistribution ?? cone.redistributed)(error)
            case .monochromacy: redistribution?(error) ?? .zero
            }
        return shift == .zero ? color : PerceptualColor(gamut: .sRGB, linear: linear + shift, alpha: color.alpha, headroom: color.headroom)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PerceptualColor {
    public func isConfusable(with other: Self, under deficiencies: [ColorDeficiency] = ColorDeficiency.dichromacies, minimumDistance: Double = PerceptualColor.jnd) -> Bool {
        deficiencies.contains { deficiency in deficiency.simulate(self).deltaE(to: deficiency.simulate(other)) < minimumDistance }
    }
}
