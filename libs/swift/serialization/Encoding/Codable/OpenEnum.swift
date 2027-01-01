public import CasePaths

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @dynamicMemberLookup public enum OpenEnum<Known: RawRepresentable & SendableMetatype>: RawRepresentable {
    case known(Known)
    case unknown(Known.RawValue)

    public init(rawValue: Known.RawValue) { self = Known(rawValue: rawValue).map(Self.known) ?? .unknown(rawValue) }

    public var rawValue: Known.RawValue {
        switch self {
        case .known(let value): value.rawValue
        case .unknown(let value): value
        }
    }
}

extension OpenEnum: Sendable where Known: Sendable, Known.RawValue: Sendable {}
extension OpenEnum: Equatable where Known: Equatable, Known.RawValue: Equatable {}
extension OpenEnum: Hashable where Known: Hashable, Known.RawValue: Hashable {}

extension OpenEnum: Decodable where Known.RawValue: Decodable { public init(from decoder: any Decoder) throws(any Error) { self.init(rawValue: try Known.RawValue(from: decoder)) } }
extension OpenEnum: Encodable where Known.RawValue: Encodable { public func encode(to encoder: any Encoder) throws(any Error) { try rawValue.encode(to: encoder) } }

extension OpenEnum: CodingKeyRepresentable where Known.RawValue: CodingKeyRepresentable {
    public init?<Key: CodingKey>(codingKey: Key) {
        switch Known.RawValue(codingKey: codingKey) {
        case let rawValue?: self.init(rawValue: rawValue)
        case nil: return nil
        }
    }

    public var codingKey: any CodingKey { rawValue.codingKey }
}
