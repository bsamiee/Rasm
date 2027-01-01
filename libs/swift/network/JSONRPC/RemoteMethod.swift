private import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct RemoteMethod<Params: Sendable, Output: Sendable>: Hashable, Sendable, ExpressibleByStringLiteral {
    private let key: UTF8Key

    public init(_ name: String) { key = UTF8Key(name) }
    public init(stringLiteral name: String) { self.init(name) }

    public var name: String { borrow { key.text } }
}
