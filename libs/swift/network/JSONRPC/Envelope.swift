internal import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

struct Envelope {
    enum Key: CodingKey { case jsonrpc, id, method, params, chunk, result, error, discard, traceId, spanId, sampled }

    enum ID: Codable, Hashable, Sendable {
        case text(UTF8Key)
        case scalar(JSONValue)

        static let null = Self.scalar(.null)

        init() { self = .text(UTF8Key(UUID().uuidString)) }

        private init(number: JSONValue) {
            switch number {
            case .number, .decimal: self = .scalar(number.whole(as: Int128.self).map(JSONValue.integer) ?? number.whole(as: UInt128.self).map(JSONValue.unsignedInteger) ?? number)
            default: self = .scalar(number)
            }
        }

        init(from decoder: any Decoder) throws(any Error) {
            let scalar = try decoder.singleValueContainer()
            let id: Self? = try scalar.decodeNil() ? .null : scalar.decodeIfMatching(String.self).map { Self.text(UTF8Key($0)) } ?? JSONValue.number(in: scalar).map(Self.init(number:))
            self = try DecodingError.require(id, or: .typeMismatch(Self.self, .init(codingPath: scalar.codingPath, debugDescription: "Expected a string, number or null ID")))
        }

        var value: JSONValue {
            switch self {
            case .text(let key): .string(key.text)
            case .scalar(let value): value
            }
        }

        func encode(to encoder: any Encoder) throws(any Error) { try value.encode(to: encoder) }
    }

    enum Member: DecodableWithConfiguration {
        case call(Envelope, method: String)
        case reply(Envelope)
        case interrupt(ID)
        case acknowledge(ID)
        case ping, pong, eof
        case malformedControl(DecodingError)
        case invalidRequest(DecodingError)
        case invalidReply(DecodingError)

        init(from decoder: any Decoder, configuration dialect: Dialect) throws(any Error) {
            do { self = try Envelope.member(from: decoder, dialect: dialect) } catch let error as DecodingError { self = .invalidRequest(error) }
        }

        var replyError: DecodingError? { if case .invalidReply(let error) = self { error } else { nil } }
    }

    let frame: JSONRPCError.Frame
    let id: ID?
    let discards: Bool
    let dialect: Dialect
    let fields: KeyedDecodingContainer<Key>
    let userInfo: [CodingUserInfoKey: Any]

    var isUncorrelated: Bool { frame == .failure && id == dialect.uncorrelated }

    static func isScalar(_ type: Any.Type) -> Bool {
        switch type {
        case is Bool.Type, is String.Type, is any FixedWidthInteger.Type, is any BinaryFloatingPoint.Type, is Date.Type, is Data.Type, is URL.Type, is Decimal.Type, is UUID.Type: true
        default: false
        }
    }

    static func members(from decoder: any Decoder, dialect: Dialect) throws(any Error) -> (members: [Member], isBatch: Bool) {
        do { return ([try member(from: decoder, dialect: dialect)], false) } catch let mismatch as DecodingError {
            switch mismatch {
            case .typeMismatch:
                do {
                    var invalid: DecodingError { .dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid JSON-RPC batch")) }
                    let members = try dialect.allowsBatches ? [Member](from: decoder, configuration: dialect) : [rejection(from: decoder, invalid)]
                    return members.isEmpty ? ([.invalidRequest(invalid)], false) : (members, dialect.allowsBatches)
                } catch DecodingError.typeMismatch { return ([.invalidRequest(mismatch)], false) }
            case .valueNotFound: return ([.invalidRequest(mismatch)], false)
            default: throw mismatch
            }
        }
    }

    private static func rejection(from decoder: any Decoder, _ error: DecodingError) throws(any Error) -> Member {
        let items = sequence(state: try decoder.unkeyedContainer()) { list in list.isAtEnd ? nil : Result { try list.superDecoder() } }
        let hasReply = try items.contains { entry in
            let item = try entry.get()
            do { return try item.container(keyedBy: Key.self).isReply } catch DecodingError.typeMismatch, DecodingError.valueNotFound { return false }
        }
        return hasReply ? .invalidReply(error) : .invalidRequest(error)
    }

    private static func member(from decoder: any Decoder, dialect: Dialect) throws(any Error) -> Member {
        let fields = try decoder.container(keyedBy: Key.self)
        do {
            let version = try fields.stated(Dialect.Version.self, at: .jsonrpc)
            try DecodingError.require(version == dialect.version, .dataCorruptedError(forKey: .jsonrpc, in: fields, debugDescription: "Unexpected JSON-RPC version"))
            let id = try fields.stated(ID.self, at: .id)
            func states(_ key: Key) throws(any Error) -> Bool { try fields.decodeIfPresent(Bool.self, forKey: key) == true }
            func envelope(_ frame: JSONRPCError.Frame, discards: Bool = false) -> Self { Self(frame: frame, id: id, discards: discards, dialect: dialect, fields: fields, userInfo: decoder.userInfo) }
            func request() throws(any Error) -> Member {
                let method = try fields.decode(String.self, forKey: .method)
                let control = try (id ?? .null) == .null ? dialect.control(method, in: fields) : nil
                try DecodingError.require(control != nil || id.map(dialect.rules.allows) != false, .dataCorruptedError(forKey: .id, in: fields, debugDescription: "Invalid request ID"))
                return try control ?? .call(envelope(id == nil ? .notification : .call, discards: id != nil && dialect.rules == .effect && states(.discard)), method: method)
            }
            func reply() throws(any Error) -> Member {
                let failure = fields.contains(.error)
                try DecodingError.require(!fields.contains(.method), .dataCorruptedError(forKey: .method, in: fields, debugDescription: "A reply cannot specify a method"))
                try DecodingError.require(!fields.contains(.params), .dataCorruptedError(forKey: .params, in: fields, debugDescription: "A reply cannot specify parameters"))
                try DecodingError.require(
                    failure != fields.contains(.result),
                    failure
                        ? .dataCorruptedError(forKey: .error, in: fields, debugDescription: "A reply cannot contain both a result and an error")
                        : .dataCorrupted(.init(codingPath: fields.codingPath, debugDescription: "A reply requires a result or an error")))
                try DecodingError.require(
                    id.map(dialect.rules.allows) == true || failure && id == dialect.uncorrelated, .dataCorruptedError(forKey: .id, in: fields, debugDescription: "Invalid reply ID"))
                return try .reply(envelope(failure ? .failure : dialect.acknowledge != nil && states(.chunk) ? .chunk : .result))
            }
            return try fields.isReply ? reply() : request()
        } catch let error as DecodingError { return fields.isReply ? .invalidReply(error) : .invalidRequest(error) }
    }

    func result<Value: Decodable>(_ type: Value.Type = Value.self) throws(JSONRPCError) -> Value {
        switch frame {
        case .failure: throw failure()
        case .call, .notification, .result, .chunk: return try JSONRPCError.catching { try fields.decode(type, forKey: .result) }
        }
    }

    func params<Params: Decodable>(_ type: Params.Type = Params.self) throws(JSONRPCError) -> Params {
        try JSONRPCError.catching {
            try dialect.rules.requireArguments(in: fields)
            return try fields.contains(.params) ? fields.decode(type, forKey: .params) : Params(from: fields.superDecoder(forKey: .params))
        }
    }
}

struct Message<Payload: Encodable & Sendable>: Encodable, Sendable {
    let jsonrpc: Dialect.Version?
    var id: Envelope.ID?
    var method: String?
    var params: Payload?
    var result: Payload?
    var chunk: Bool?
    var error: Fault?
}

private struct Arguments<Value: Encodable & Sendable>: Encodable, Sendable {
    let value: Value
    let rules: Dialect.Rules

    func encode(to encoder: any Encoder) throws(any Error) {
        let arguments = ArgumentEncoder(encoder)
        try arguments.encode(value)
        try EncodingError.require(rules != .modelContext || !arguments.isArray, .invalidValue(value, .init(codingPath: encoder.codingPath, debugDescription: "Expected named parameters")))
    }
}

private final class ArgumentEncoder: Encoder, SingleValueEncodingContainer {
    private let base: any Encoder
    private(set) var isArray = false

    init(_ base: any Encoder) { self.base = base }

    var codingPath: [any CodingKey] { base.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { base.userInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> { base.container(keyedBy: type) }
    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        isArray = true
        return base.unkeyedContainer()
    }

    func singleValueContainer() -> any SingleValueEncodingContainer { self }
    func encodeNil() throws(EncodingError) { throw invalid(JSONValue.null) }
    func encode(_ value: Int128) throws(EncodingError) { throw invalid(value) }
    func encode(_ value: UInt128) throws(EncodingError) { throw invalid(value) }

    func encode<Value: Encodable>(_ value: Value) throws(any Error) {
        try EncodingError.require(!Envelope.isScalar(Value.self), invalid(value))
        try value.encode(to: self)
    }

    private func invalid(_ value: Any) -> EncodingError { .invalidValue(value, .init(codingPath: codingPath, debugDescription: "Expected named or positional parameters")) }
}

private struct Projection<Output>: DecodableWithConfiguration {
    let output: Output

    init(from decoder: any Decoder, configuration read: @escaping (any Decoder) throws(any Error) -> Output) throws(any Error) { output = try read(decoder) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Wire {
    func encoded(_ value: some Encodable) throws(JSONRPCError) -> Data { try admitted(JSONRPCError.catching { try encoder.encode(value) }) }

    func call<Params: Encodable & Sendable>(_ id: Envelope.ID?, method: String, params: Params?) throws(JSONRPCError) -> Data {
        switch (dialect.rules, params) {
        case (.effect, _), (_, nil): try encoded(Message(jsonrpc: dialect.version, id: id, method: method, params: params))
        case (let rules, let params?): try encoded(Message(jsonrpc: dialect.version, id: id, method: method, params: Arguments(value: params, rules: rules)))
        }
    }

    func control(_ method: String, _ id: Envelope.ID) throws(JSONRPCError) -> Data { try encoded(Message(jsonrpc: dialect.version, method: method, params: [dialect.idKey: id])) }

    func result(_ id: Envelope.ID, _ value: some Encodable & Sendable, isChunk: Bool = false) throws(Defect) -> Data {
        try response(Message(jsonrpc: dialect.version, id: id, result: value, chunk: isChunk ? true : nil))
    }

    func response(_ value: some Encodable) throws(Defect) -> Data { do throws(JSONRPCError) { return try encoded(value) } catch { throw Defect(error: error) } }
}

extension JSONDecoder {
    func read<Output>(_ message: Data, _ body: @escaping (any Decoder) throws(any Error) -> Output) throws(any Error) -> Output {
        try decode(Projection<Output>.self, from: message, configuration: body).output
    }
}

extension KeyedDecodingContainer { func stated<Value: Decodable>(_ type: Value.Type, at key: Key) throws(any Error) -> Value? { try contains(key) ? decode(type, forKey: key) : nil } }

extension KeyedDecodingContainer where Key == Envelope.Key { fileprivate var isReply: Bool { contains(.result) || contains(.error) || contains(.id) && !contains(.method) } }
