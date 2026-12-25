internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct RemoteMethod<Params: Sendable, Output: Sendable>: Hashable, Sendable, ExpressibleByStringLiteral {
    @Init(label: "_") public let name: String

    public init(stringLiteral name: String) { self.init(name) }
}
