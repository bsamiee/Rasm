internal import Encoding
internal import Errors
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

private enum ControlMessage: String {
    case interrupt = "@effect/rpc/Interrupt"
    case ack = "@effect/rpc/Ack"
}

// --- [MODELS] --------------------------------------------------------------------------

struct Message<Payload: Sendable, Fault: Sendable>: Sendable {
    // --- [ENVELOPE]

    enum Body: Sendable {
        case call(id: JSONValue?, method: String, params: Payload?)
        case result(id: JSONValue, value: Payload, chunk: Bool)
        case failure(id: JSONValue?, error: Fault)
    }

    let body: Body
    private(set) var version: EnvelopeVersion? = .two
    private(set) var traceId: String?
    private(set) var spanId: String?
    private(set) var sampled: Bool?

    init(_ body: Body) { self.body = body }
}

enum EnvelopeVersion: String, Codable, Sendable {
    case two = "2.0"
}

private enum EnvelopeCodingKeys: CodingKey {
    case jsonrpc, id, method, params, chunk, result, error, traceId, spanId, sampled
}

private struct EnvelopeHeader {
    enum Kind {
        case call(id: JSONValue?, method: String)
        case result(id: JSONValue, chunk: Bool)
        case failure(id: JSONValue?)
    }

    let version: EnvelopeVersion?
    let traceId: String?
    let spanId: String?
    let sampled: Bool?
    let id: JSONValue?
    let method: String?
    let chunk: Bool?
    let hasParams: Bool
    let hasResult: Bool
    let hasError: Bool
    let fields: KeyedDecodingContainer<EnvelopeCodingKeys>
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    init(from decoder: any Decoder) throws {
        fields = try decoder.container(keyedBy: EnvelopeCodingKeys.self)
        codingPath = decoder.codingPath
        userInfo = decoder.userInfo
        version = fields.contains(.jsonrpc) ? try fields.decode(EnvelopeVersion.self, forKey: .jsonrpc) : nil
        traceId = try fields.decodeIfPresent(String.self, forKey: .traceId)
        spanId = try fields.decodeIfPresent(String.self, forKey: .spanId)
        sampled = try fields.decodeIfPresent(Bool.self, forKey: .sampled)
        id = try fields.decodeIfPresent(JSONValue.self, forKey: .id)
        method = fields.contains(.method) ? try fields.decode(String.self, forKey: .method) : nil
        chunk = fields.contains(.chunk) ? try fields.decode(Bool.self, forKey: .chunk) : nil
        (hasParams, hasResult, hasError) = (fields.contains(.params), fields.contains(.result), fields.contains(.error))
    }

    func classify() throws -> Kind {
        switch (id, method, hasParams, chunk, hasResult, hasError) {
            case (.bool, _, _, _, _, _), (.array, _, _, _, _, _), (.object, _, _, _, _, _):
                throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: codingPath, debugDescription: "Invalid JSON-RPC message envelope"))
            case (_, let method?, _, nil, false, false):
                .call(id: id, method: method)
            case (let id?, nil, false, _, true, false):
                .result(id: id, chunk: chunk == true)
            case (_, nil, false, nil, false, true), (_, nil, false, false?, false, true):
                .failure(id: id)
            default:
                throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: codingPath, debugDescription: "Invalid JSON-RPC message envelope"))
        }
    }
}

extension Message: Decodable where Payload: Decodable, Fault: Decodable {
    init(from decoder: any Decoder) throws {
        let header = try EnvelopeHeader(from: decoder)
        version = header.version
        traceId = header.traceId
        spanId = header.spanId
        sampled = header.sampled
        body =
            switch try header.classify() {
                case .call(let id, let method):
                    try .call(id: id, method: method, params: header.fields.decodeIfPresent(Payload.self, forKey: .params))
                case .result(let id, let chunk):
                    try .result(id: id, value: header.fields.decode(Payload.self, forKey: .result), chunk: chunk)
                case .failure(let id):
                    try .failure(id: id, error: header.fields.decode(Fault.self, forKey: .error))
            }
    }
}

extension Message: Encodable where Payload: Encodable, Fault: Encodable {
    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: EnvelopeCodingKeys.self)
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
        let header = try EnvelopeHeader(from: decoder)
        self =
            switch try header.classify() {
                case .call(let id, let method):
                    switch (id, ControlMessage(rawValue: method)) {
                        case (nil, .interrupt):
                            (try header.fields.decodeIfPresent(ControlParams.self, forKey: .params)?.requestId).map(Self.interrupt) ?? .ignored
                        case (nil, .ack):
                            (try header.fields.decodeIfPresent(ControlParams.self, forKey: .params)?.requestId).map(Self.ack) ?? .ignored
                        case (let id?, nil):
                            .call(
                                id: id,
                                method: method,
                                trace: Trace(version: header.version?.rawValue, traceId: header.traceId, spanId: header.spanId, sampled: header.sampled),
                                request: Self.decodeRequest(method: method, from: header),
                            )
                        default:
                            .ignored
                    }
                case .result, .failure:
                    .ignored
            }
    }

    private static func decodeRequest(method: String, from header: EnvelopeHeader) -> Result<Request, AggregateError<Reason>> {
        do {
            return .success(try Request(from: MethodDecoder(method: method, fields: header.fields, codingPath: header.codingPath, userInfo: header.userInfo)))
        } catch let error as DecodingError {
            let (path, key): ([any CodingKey], (any CodingKey)?) =
                switch error {
                    case .keyNotFound(let missing, let stated): (stated.codingPath, missing)
                    case .typeMismatch(_, let stated), .valueNotFound(_, let stated), .dataCorrupted(let stated): (stated.codingPath, nil)
                    @unknown default: ([], nil)
                }
            let keys: [any CodingKey] = Array(path.dropFirst()) + [key].compactMap(\.self)
            let subject: String = ([method] + keys.map(\.stringValue)).joined(separator: ".")
            return .failure(AggregateError(first: .fail(RPCError(subject: subject, cause: error, classifiedBy: RPCReason.malformed))))
        } catch {
            return .failure(AggregateError(first: .die(error)))
        }
    }
}

private struct MethodDecoder: Decoder {
    let method: String
    let fields: KeyedDecodingContainer<EnvelopeCodingKeys>
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    func container<Key: CodingKey>(keyedBy _: Key.Type) throws -> KeyedDecodingContainer<Key> {
        KeyedDecodingContainer(MethodContainer<Key>(method: method, base: fields, codingPath: codingPath, userInfo: userInfo))
    }

    func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
        throw DecodingError.typeMismatch([Any].self, DecodingError.Context(codingPath: codingPath, debugDescription: "Expected keyed method container"))
    }

    func singleValueContainer() throws -> any SingleValueDecodingContainer {
        throw DecodingError.typeMismatch(Any.self, DecodingError.Context(codingPath: codingPath, debugDescription: "Expected keyed method container"))
    }
}

private struct MethodContainer<Key: CodingKey>: KeyedDecodingProxy {
    typealias BaseKey = EnvelopeCodingKeys
    let method: String
    let base: KeyedDecodingContainer<BaseKey>
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    var allKeys: [Key] { [Key(stringValue: method)].compactMap(\.self) }

    func contains(_ key: Key) -> Bool { key.stringValue == method }

    func prepareKey(_ key: Key) throws -> BaseKey {
        guard contains(key) else {
            throw DecodingError.keyNotFound(key, DecodingError.Context(codingPath: codingPath, debugDescription: "Key \(key.stringValue) does not match method \(method)"))
        }
        return .params
    }

    private func isAbsentOrNil() throws -> Bool { try !base.contains(.params) || base.decodeNil(forKey: .params) }

    private var emptyObject: EmptyObjectDecoder { EmptyObjectDecoder(codingPath: base.codingPath + [EnvelopeCodingKeys.params], userInfo: userInfo) }

    func decodeNil(forKey key: Key) throws -> Bool {
        _ = try prepareKey(key)
        return try isAbsentOrNil()
    }

    func decode<Value>(_ type: Value.Type, forKey key: Key) throws -> Value where Value: Decodable {
        let key = try prepareKey(key)
        return try isAbsentOrNil()
            ? Value(from: emptyObject)
            : base.decode(type, forKey: key)
    }

    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) throws -> KeyedDecodingContainer<NestedKey> {
        let key = try prepareKey(key)
        return try isAbsentOrNil()
            ? emptyObject.container(keyedBy: type)
            : base.nestedContainer(keyedBy: type, forKey: key)
    }

    func superDecoder() throws -> any Decoder { MethodDecoder(method: method, fields: base, codingPath: codingPath, userInfo: userInfo) }

    func superDecoder(forKey key: Key) throws -> any Decoder {
        let key = try prepareKey(key)
        return try isAbsentOrNil()
            ? emptyObject
            : base.superDecoder(forKey: key)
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

private struct EmptyKeyedContainer<Key: CodingKey>: UniformKeyedDecodingContainer {
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    var allKeys: [Key] { [] }

    func contains(_: Key) -> Bool { false }

    private func missing(_ key: Key) -> DecodingError {
        DecodingError.keyNotFound(key, DecodingError.Context(codingPath: codingPath, debugDescription: "No value associated with key \(key.stringValue)"))
    }

    func decodeNil(forKey key: Key) throws -> Bool { throw missing(key) }
    func decodeValue<Value: Decodable>(_: Value.Type, forKey key: Key) throws -> Value { throw missing(key) }

    func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type, forKey key: Key) throws -> KeyedDecodingContainer<NestedKey> { throw missing(key) }
    func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer { throw missing(key) }
    func superDecoder() throws -> any Decoder { EmptyObjectDecoder(codingPath: codingPath, userInfo: userInfo) }
    func superDecoder(forKey key: Key) throws -> any Decoder { throw missing(key) }
}
