import Encoding
import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

private enum ControlMessage: String {
    case interrupt = "@effect/rpc/Interrupt"
    case ack = "@effect/rpc/Ack"
}

// --- [MODELS] --------------------------------------------------------------------------

struct Message<Payload: Sendable, Fault: Sendable>: Sendable {
    // --- [ENVELOPE]

    enum Version: String, Codable, Sendable {
        case two = "2.0"
    }

    enum Body: Sendable {
        case call(id: JSONValue?, method: String, params: Payload?)
        case result(id: JSONValue, value: Payload, chunk: Bool)
        case failure(id: JSONValue?, error: Fault)
    }

    let body: Body
    private(set) var version: Version? = .two
    private(set) var traceId: String?
    private(set) var spanId: String?
    private(set) var sampled: Bool?

    init(_ body: Body) { self.body = body }

    // --- [CODING]

    fileprivate enum CodingKeys: CodingKey {
        case jsonrpc, id, method, params, chunk, result, error, traceId, spanId, sampled
    }
}

extension Message: Decodable where Payload: Decodable, Fault: Decodable {
    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        version = fields.contains(.jsonrpc) ? try fields.decode(Version.self, forKey: .jsonrpc) : nil
        traceId = try fields.decodeIfPresent(String.self, forKey: .traceId)
        spanId = try fields.decodeIfPresent(String.self, forKey: .spanId)
        sampled = try fields.decodeIfPresent(Bool.self, forKey: .sampled)
        let id = try fields.decodeIfPresent(JSONValue.self, forKey: .id)
        let method = fields.contains(.method) ? try fields.decode(String.self, forKey: .method) : nil
        let chunk = fields.contains(.chunk) ? try fields.decode(Bool.self, forKey: .chunk) : nil
        switch (id, method, fields.contains(.params), chunk, fields.contains(.result), fields.contains(.error)) {
            case (.bool, _, _, _, _, _), (.array, _, _, _, _, _), (.object, _, _, _, _, _): break
            case (_, let method?, _, nil, false, false):
                body = try .call(id: id, method: method, params: fields.decodeIfPresent(Payload.self, forKey: .params))
                return
            case (let id?, nil, false, _, true, false):
                body = try .result(id: id, value: fields.decode(Payload.self, forKey: .result), chunk: chunk == true)
                return
            case (_, nil, false, nil, false, true), (_, nil, false, false?, false, true):
                body = try .failure(id: id, error: fields.decode(Fault.self, forKey: .error))
                return
            default: break
        }
        throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Invalid JSON-RPC message envelope"))
    }
}

extension Message: Encodable where Payload: Encodable, Fault: Encodable {
    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(version, forKey: .jsonrpc)
        try fields.encodeIfPresent(traceId, forKey: .traceId)
        try fields.encodeIfPresent(spanId, forKey: .spanId)
        try fields.encodeIfPresent(sampled, forKey: .sampled)
        switch body {
            case .call(let id, let method, let params):
                try fields.encodeIfPresent(id, forKey: .id)
                try fields.encode(method, forKey: .method)
                try fields.encodeIfPresent(params, forKey: .params)
            case .result(let id, let value, let chunk):
                try fields.encode(id, forKey: .id)
                try fields.encode(value, forKey: .result)
                if chunk { try fields.encode(chunk, forKey: .chunk) }
            case .failure(let id, let error):
                try fields.encode(id, forKey: .id)
                try fields.encode(error, forKey: .error)
        }
    }
}

enum Incoming<Request: Decodable & Sendable>: Decodable, Sendable {
    struct Trace: Sendable {
        let version: String?
        let traceId: String?
        let spanId: String?
        let sampled: Bool?
    }

    private struct ControlParams: Decodable {
        let requestId: JSONValue?
    }

    case call(id: JSONValue, method: String, trace: Trace, request: Result<Request, AggregateError<Reason>>)
    case interrupt(target: JSONValue)
    case ack(target: JSONValue)
    case ignored

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: Message<Never, Never>.CodingKeys.self)
        let version = fields.contains(.jsonrpc) ? try fields.decode(Message<Never, Never>.Version.self, forKey: .jsonrpc) : nil
        let traceId = try fields.decodeIfPresent(String.self, forKey: .traceId)
        let spanId = try fields.decodeIfPresent(String.self, forKey: .spanId)
        let sampled = try fields.decodeIfPresent(Bool.self, forKey: .sampled)
        let id = try fields.decodeIfPresent(JSONValue.self, forKey: .id)
        let method = fields.contains(.method) ? try fields.decode(String.self, forKey: .method) : nil
        let chunk = fields.contains(.chunk) ? try fields.decode(Bool.self, forKey: .chunk) : nil
        switch (id, method, fields.contains(.params), chunk, fields.contains(.result), fields.contains(.error)) {
            case (.bool, _, _, _, _, _), (.array, _, _, _, _, _), (.object, _, _, _, _, _):
                throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Invalid JSON-RPC message envelope"))
            case (_, let method?, _, nil, false, false):
                switch (id, ControlMessage(rawValue: method)) {
                    case (nil, .interrupt):
                        let target = try fields.decodeIfPresent(ControlParams.self, forKey: .params)?.requestId
                        self = target.map(Self.interrupt) ?? .ignored
                    case (nil, .ack):
                        let target = try fields.decodeIfPresent(ControlParams.self, forKey: .params)?.requestId
                        self = target.map(Self.ack) ?? .ignored
                    case (let id?, nil):
                        let trace = Trace(version: version?.rawValue, traceId: traceId, spanId: spanId, sampled: sampled)
                        let request: Result<Request, AggregateError<Reason>>
                        do {
                            request = .success(try Request(from: MethodDecoder(method: method, fields: fields, codingPath: decoder.codingPath, userInfo: decoder.userInfo)))
                        } catch let error as DecodingError {
                            let (path, key): ([any CodingKey], (any CodingKey)?) =
                                switch error {
                                    case .keyNotFound(let missing, let stated): (stated.codingPath, missing)
                                    case .typeMismatch(_, let stated), .valueNotFound(_, let stated), .dataCorrupted(let stated): (stated.codingPath, nil)
                                    @unknown default: ([], nil)
                                }
                            let keys: [any CodingKey] = Array(path.dropFirst()) + [key].compactMap(\.self)
                            let subject: String = ([method] + keys.map(\.stringValue)).joined(separator: ".")
                            request = .failure(AggregateError(first: .fail(RPCFailure(subject: subject, cause: error, classifiedBy: RPCFailure.Reason.malformed))))
                        } catch {
                            request = .failure(AggregateError(first: .die(error)))
                        }
                        self = .call(id: id, method: method, trace: trace, request: request)
                    default:
                        self = .ignored
                }
            case (_?, nil, false, _, true, false):
                self = .ignored
            case (_, nil, false, nil, false, true), (_, nil, false, false?, false, true):
                self = .ignored
            default:
                throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Invalid JSON-RPC message envelope"))
        }
    }
}

private struct MethodDecoder: Decoder {
    let method: String
    let fields: KeyedDecodingContainer<Message<Never, Never>.CodingKeys>
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    func container<Key: CodingKey>(keyedBy _: Key.Type) throws -> KeyedDecodingContainer<Key> {
        KeyedDecodingContainer(MethodContainer<Key>(method: method, fields: fields, codingPath: codingPath, userInfo: userInfo))
    }

    func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
        throw DecodingError.typeMismatch([Any].self, DecodingError.Context(codingPath: codingPath, debugDescription: "Expected keyed method container"))
    }

    func singleValueContainer() throws -> any SingleValueDecodingContainer {
        throw DecodingError.typeMismatch(Any.self, DecodingError.Context(codingPath: codingPath, debugDescription: "Expected keyed method container"))
    }
}

private struct MethodContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let method: String
    let fields: KeyedDecodingContainer<Message<Never, Never>.CodingKeys>
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    var allKeys: [Key] { [Key(stringValue: method)].compactMap(\.self) }

    func contains(_ key: Key) -> Bool { key.stringValue == method }

    private func require(_ key: Key) throws {
        guard key.stringValue == method else {
            throw DecodingError.keyNotFound(key, DecodingError.Context(codingPath: codingPath, debugDescription: "Key \(key.stringValue) does not match method \(method)"))
        }
    }

    private func isAbsentOrNil() throws -> Bool { try !fields.contains(.params) || fields.decodeNil(forKey: .params) }

    func decodeNil(forKey key: Key) throws -> Bool {
        try require(key)
        return try isAbsentOrNil()
    }

    func decode<Value>(_ type: Value.Type, forKey key: Key) throws -> Value where Value: Decodable {
        try require(key)
        if try isAbsentOrNil() {
            return try Value(from: EmptyObjectDecoder(codingPath: fields.codingPath + [Message<Never, Never>.CodingKeys.params], userInfo: userInfo))
        }
        return try fields.decode(type, forKey: .params)
    }

    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool { try decodeScalar(type, forKey: key) }
    func decode(_ type: String.Type, forKey key: Key) throws -> String { try decodeScalar(type, forKey: key) }
    func decode(_ type: Double.Type, forKey key: Key) throws -> Double { try decodeScalar(type, forKey: key) }
    func decode(_ type: Float.Type, forKey key: Key) throws -> Float { try decodeScalar(type, forKey: key) }
    func decode(_ type: Int.Type, forKey key: Key) throws -> Int { try decodeScalar(type, forKey: key) }
    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 { try decodeScalar(type, forKey: key) }
    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 { try decodeScalar(type, forKey: key) }
    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 { try decodeScalar(type, forKey: key) }
    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 { try decodeScalar(type, forKey: key) }
    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt { try decodeScalar(type, forKey: key) }
    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 { try decodeScalar(type, forKey: key) }
    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 { try decodeScalar(type, forKey: key) }
    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 { try decodeScalar(type, forKey: key) }
    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 { try decodeScalar(type, forKey: key) }

    private func decodeScalar<Value: Decodable>(_ type: Value.Type, forKey key: Key) throws -> Value {
        try require(key)
        return try fields.decode(type, forKey: .params)
    }

    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) throws -> KeyedDecodingContainer<NestedKey> {
        try require(key)
        if try isAbsentOrNil() {
            return KeyedDecodingContainer(EmptyKeyedContainer<NestedKey>(codingPath: fields.codingPath + [Message<Never, Never>.CodingKeys.params], userInfo: userInfo))
        }
        return try fields.nestedContainer(keyedBy: type, forKey: .params)
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer {
        try require(key)
        return try fields.nestedUnkeyedContainer(forKey: .params)
    }

    func superDecoder() throws -> any Decoder { MethodDecoder(method: method, fields: fields, codingPath: codingPath, userInfo: userInfo) }

    func superDecoder(forKey key: Key) throws -> any Decoder {
        try require(key)
        if try isAbsentOrNil() {
            return EmptyObjectDecoder(codingPath: fields.codingPath + [Message<Never, Never>.CodingKeys.params], userInfo: userInfo)
        }
        return try fields.superDecoder(forKey: .params)
    }
}

private struct EmptyObjectDecoder: Decoder {
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    func container<Key: CodingKey>(keyedBy _: Key.Type) throws -> KeyedDecodingContainer<Key> {
        KeyedDecodingContainer(EmptyKeyedContainer<Key>(codingPath: codingPath, userInfo: userInfo))
    }

    func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
        throw DecodingError.typeMismatch([Any].self, DecodingError.Context(codingPath: codingPath, debugDescription: "Expected array but found empty object"))
    }

    func singleValueContainer() throws -> any SingleValueDecodingContainer {
        throw DecodingError.typeMismatch(Any.self, DecodingError.Context(codingPath: codingPath, debugDescription: "Expected value but found empty object"))
    }
}

private struct EmptyKeyedContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    var allKeys: [Key] { [] }

    func contains(_: Key) -> Bool { false }

    private func missing(_ key: Key) -> DecodingError {
        DecodingError.keyNotFound(key, DecodingError.Context(codingPath: codingPath, debugDescription: "No value associated with key \(key.stringValue)"))
    }

    func decodeNil(forKey key: Key) throws -> Bool { throw missing(key) }
    func decode(_: Bool.Type, forKey key: Key) throws -> Bool { throw missing(key) }
    func decode(_: String.Type, forKey key: Key) throws -> String { throw missing(key) }
    func decode(_: Double.Type, forKey key: Key) throws -> Double { throw missing(key) }
    func decode(_: Float.Type, forKey key: Key) throws -> Float { throw missing(key) }
    func decode(_: Int.Type, forKey key: Key) throws -> Int { throw missing(key) }
    func decode(_: Int8.Type, forKey key: Key) throws -> Int8 { throw missing(key) }
    func decode(_: Int16.Type, forKey key: Key) throws -> Int16 { throw missing(key) }
    func decode(_: Int32.Type, forKey key: Key) throws -> Int32 { throw missing(key) }
    func decode(_: Int64.Type, forKey key: Key) throws -> Int64 { throw missing(key) }
    func decode(_: UInt.Type, forKey key: Key) throws -> UInt { throw missing(key) }
    func decode(_: UInt8.Type, forKey key: Key) throws -> UInt8 { throw missing(key) }
    func decode(_: UInt16.Type, forKey key: Key) throws -> UInt16 { throw missing(key) }
    func decode(_: UInt32.Type, forKey key: Key) throws -> UInt32 { throw missing(key) }
    func decode(_: UInt64.Type, forKey key: Key) throws -> UInt64 { throw missing(key) }
    func decode<T: Decodable>(_: T.Type, forKey key: Key) throws -> T { throw missing(key) }
    func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type, forKey key: Key) throws -> KeyedDecodingContainer<NestedKey> { throw missing(key) }
    func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer { throw missing(key) }
    func superDecoder() throws -> any Decoder { EmptyObjectDecoder(codingPath: codingPath, userInfo: userInfo) }
    func superDecoder(forKey key: Key) throws -> any Decoder { throw missing(key) }
}
