// --- [MODELS] --------------------------------------------------------------------------

public struct StringCodingKey: CodingKey, ExpressibleByStringLiteral, Hashable, Sendable {
    public static let tag: Self = "_tag"

    public let stringValue: String
    public var intValue: Int? { nil }

    public init(stringValue: String) { self.stringValue = stringValue }
    public init(stringLiteral stringValue: String) { self.stringValue = stringValue }
    public init?(intValue _: Int) { nil }
}
