internal import Encoding
internal import MemberwiseInit
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct EffectLength: Hashable, Sendable {
    public var points: Double = 0
    public var share: Double = 0
}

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
    private enum CodingKeys: String, CodingKey { case points, share }

    public init(from decoder: any Decoder) throws(any Error) {
        let stated = try JSONValue(from: decoder)
        func number(_ value: JSONValue, at path: [any CodingKey]) throws(RenderingError) -> Double {
            let result = value.literal == nil ? Double(exactly: value) : value.stated
            return try RenderingError.require(result, or: .refused(.init(.malformed, at: DesignParts.path(for: path), stating: "A length component must be a number representable as a Double")))
        }
        func component(_ key: CodingKeys) throws(RenderingError) -> Double? { try stated[key.rawValue].map { value throws(RenderingError) in try number(value, at: decoder.codingPath + [key]) } }
        switch stated {
        case .object:
            let (points, share) = try (component(.points), component(.share))
            try RenderingError.require(points != nil || share != nil, .malformed, at: DesignParts.path(for: decoder.codingPath), stating: "A length requires points or a share of the shorter side")
            self.init(points: points ?? 0, share: share ?? 0)
        default: self.init(points: try number(stated, at: decoder.codingPath))
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        switch share {
        case 0: try JSONValue.stated(points).encode(to: encoder)
        default:
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encodeIfPresent(points == 0 ? nil : JSONValue.stated(points), forKey: .points)
            try fields.encode(JSONValue.stated(share), forKey: .share)
        }
    }
}
