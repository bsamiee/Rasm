internal import Encoding
internal import MemberwiseInit
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct EffectLength: Hashable, Sendable {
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

extension EffectLength: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let stated = try JSONValue(from: decoder)
        switch (stated.stated, stated["points"]?.stated, stated["share"]?.stated) {
        case (let points?, _, _): self.init(points: points)
        case (nil, nil, nil): throw RenderingError.refused(.init(.malformed, stating: "\(stated.text) is no length. One is a number of points, or states points and a share of the shorter side"))
        case (nil, let points, let share): self.init(points: points ?? 0, share: share ?? 0)
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let both: [String: JSONValue] = ["points": points == 0 ? nil : .stated(points), "share": .stated(share)].compactMapValues(\.self)
        try (share == 0 ? JSONValue.stated(points) : .object(both)).encode(to: encoder)
    }
}
