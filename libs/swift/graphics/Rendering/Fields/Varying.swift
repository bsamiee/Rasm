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
        let stated = try JSONValue(from: decoder)
        let place = DesignParts.path(for: decoder.codingPath)
        let path = stated.entries == nil ? place : DesignStep.inner("value", of: place)
        let value = try RenderingError.require(
            (stated["value"] ?? stated).stated, or: .refused(.init(.malformed, at: path, stating: "\(stated.text) is no number, nor a value times what a field answers")))
        let times = try stated["times"].map { times throws(RenderingError) in try Following(times, by: DesignParts.of(decoder.userInfo), at: DesignStep.inner("times", of: place)) }
        self.init(value, follows: times)
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let times = try follows.map { follows throws(RenderingError) in
            try follows.stated(by: DesignParts.of(encoder.userInfo), at: DesignStep.inner("times", of: DesignParts.path(for: encoder.codingPath)))
        }
        try (times.map { times in JSONValue.object(["value": .stated(value), "times": .object(times)]) } ?? .stated(value)).encode(to: encoder)
    }
}

extension Varying {
    public var isMoving: Bool { value != 0 && follows?.field.isMoving == true }

    package var control: Following? {
        switch value {
        case 0: nil
        case 1: follows
        default: follows?.scaled(from: 0, to: value)
        }
    }

    package var field: Field { control?.answered ?? .value(Float(value)) }

    public func scaled(by factor: Double) -> Self { Self(value * factor, follows: follows) }

    public func times(_ other: Self) -> Self {
        let both = follows.flatMap { follows in other.follows.map { other in follows.combined(with: other) } }
        return Self(value * other.value, follows: both ?? follows ?? other.follows)
    }

    public func members<Record: BitwiseCopyable>(at member: KeyPath<Record, some FieldNumber>, reach: field_reach? = nil, storage: RecordStorage<Record>? = nil) -> [FieldMember<Record>] {
        let followed = control.map { following -> FieldMember<Record> in .varying(member, following: following.with { each in each.reach = reach ?? following.reach }, storage: storage) }
        return [followed].compactMap(\.self)
    }
}
