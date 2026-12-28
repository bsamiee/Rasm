internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct EffectLength: Codable, Hashable, Sendable {
    public var points: Double = 0
    public var share: Double = 0
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EffectLength: ExpressibleByFloatLiteral, ExpressibleByIntegerLiteral {
    public init(floatLiteral points: Double) { self.init(points: points) }

    public init(integerLiteral points: Int) { self.init(points: Double(points)) }

    public static func points(_ points: Double) -> Self { Self(points: points) }

    public static func share(_ share: Double) -> Self { Self(share: share) }
}

extension EffectLength: VectorArithmetic {
    public static let zero = Self()

    public var magnitudeSquared: Double { points * points + share * share }

    public static func + (lhs: Self, rhs: Self) -> Self { Self(points: lhs.points + rhs.points, share: lhs.share + rhs.share) }

    public static func - (lhs: Self, rhs: Self) -> Self { Self(points: lhs.points - rhs.points, share: lhs.share - rhs.share) }

    public mutating func scale(by factor: Double) { self = Self(points: points * factor, share: share * factor) }
}
