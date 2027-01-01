public import CasePaths
public import CoreGraphics
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct GradientFill: Codable, Hashable, Sendable {
    @CasePathable @dynamicMemberLookup public enum Geometry: Codable, Hashable, Sendable {
        case linear(angleDegrees: Double = 90)
        case radial(center: CGPoint = CGPoint(x: 0.5, y: 0.5), startRadiusRatio: Double = 0, endRadiusRatio: Double = 1)
        case angular(center: CGPoint = CGPoint(x: 0.5, y: 0.5), angleDegrees: Double = 90)
        case mesh(ColorMesh)
    }

    public var gradient: ColorGradient
    public var geometry: Geometry = .linear()

    public var headroom: Double? { geometry.mesh.map(\.headroom) ?? gradient.headroom }
}
