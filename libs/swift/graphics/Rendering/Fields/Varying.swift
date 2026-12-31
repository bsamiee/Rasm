internal import Containers
internal import Encoding
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct Varying: Equatable, Sendable, ExpressibleByFloatLiteral, ExpressibleByIntegerLiteral {
    public var value: Double
    public var follows: Following?

    public init(_ value: Double, follows: Following? = nil, least: Double = 0) { (self.value, self.follows) = (value, least == 0 ? follows : follows?.scaled(from: least, to: 1)) }

    public init(floatLiteral value: Double) { self.init(value) }

    public init(integerLiteral value: Int) { self.init(Double(value)) }
}

extension Varying: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let (stated, parts) = (try JSONValue(from: decoder), DesignParts.of(decoder.userInfo))
        switch stated.stated ?? stated["value"]?.stated {
        case let value?:
            self.init(
                value,
                follows: try stated["times"].map { times throws(RenderingError) in try Following(times, by: parts, at: DesignStep.inner("times", of: DesignParts.path(for: decoder.codingPath))) })
        case nil: throw RenderingError.refused(.init(.malformed, stating: "\(stated.text) is no number, nor a value times what a field answers"))
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let times = try follows.map { follows throws(RenderingError) in try follows.stated(by: DesignParts.of(encoder.userInfo)) }
        try (times.map { times in JSONValue.object(["value": .stated(value), "times": .object(times)]) } ?? .stated(value)).encode(to: encoder)
    }
}

extension Varying {
    public func scaled(by factor: Double) -> Self { Self(value * factor, follows: follows) }

    public func times(_ other: Self) -> Self {
        let both = follows.flatMap { follows in other.follows.map { other in follows.combined(with: other) } }
        return Self(value * other.value, follows: both ?? follows ?? other.follows)
    }

    public var isMoving: Bool { value != 0 && follows?.field.isMoving == true }

    public func members<Record: BitwiseCopyable>(at member: KeyPath<Record, some FieldNumber>, reach: field_reach? = nil, storage: RecordStorage<Record>? = nil) -> [FieldMember<Record>] {
        let followed = control.map { following -> FieldMember<Record> in .varying(member, following: following.with { each in each.reach = reach ?? following.reach }, storage: storage) }
        return [followed].compactMap(\.self)
    }

    package var control: Following? {
        switch value {
        case 0: nil
        case 1: follows
        default: follows?.scaled(from: 0, to: value)
        }
    }

    package var field: Field { control?.answered ?? .value(Float(value)) }
}
