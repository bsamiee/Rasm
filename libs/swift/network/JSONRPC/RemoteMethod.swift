private import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct RemoteMethod<Params: Sendable, Output: Sendable>: Hashable, Sendable, ExpressibleByStringLiteral {
    @Init(label: "_") public let name: String

    public init(stringLiteral name: String) { self.init(name) }

    public static func == (lhs: Self, rhs: Self) -> Bool { UTF8Key(lhs.name) == UTF8Key(rhs.name) }

    public func hash(into hasher: inout Hasher) { hasher.combine(UTF8Key(name)) }
}
