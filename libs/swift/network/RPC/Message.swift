internal import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

enum ControlMessage: String {
    case interrupt = "@effect/rpc/Interrupt"
    case ack = "@effect/rpc/Ack"

    struct Parameters: Codable, Sendable { let requestId: JSONValue? }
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

    init(_ body: Body) { self.body = body }
}

private enum EnvelopeVersion: String, Codable { case two = "2.0" }

private enum EnvelopeCodingKeys: CodingKey { case jsonrpc, id, method, params, chunk, result, error, traceId, spanId, sampled }

enum EnvelopeKind: Decodable {
    case call(id: JSONValue?, method: String)
    case result(id: JSONValue, chunk: Bool)
    case failure(id: JSONValue?)

    init(from decoder: any Decoder) throws { self = try EnvelopeHeader(from: decoder).kind }
}

private struct EnvelopeHeader {
    let kind: EnvelopeKind
    let version: EnvelopeVersion?
    let fields: KeyedDecodingContainer<EnvelopeCodingKeys>
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    init(from decoder: any Decoder) throws {
        fields = try decoder.container(keyedBy: EnvelopeCodingKeys.self)
        codingPath = decoder.codingPath
        userInfo = decoder.userInfo
        version = fields.contains(.jsonrpc) ? try fields.decode(EnvelopeVersion.self, forKey: .jsonrpc) : nil
        let id = fields.contains(.id) ? try fields.decode(JSONValue.self, forKey: .id) : nil
        let method = fields.contains(.method) ? try fields.decode(String.self, forKey: .method) : nil
        let chunk = fields.contains(.chunk) ? try fields.decode(Bool.self, forKey: .chunk) : nil
        kind =
            switch (id, method, fields.contains(.params), chunk, fields.contains(.result), fields.contains(.error)) {
            case (.bool, _, _, _, _, _), (.array, _, _, _, _, _), (.object, _, _, _, _, _): throw Self.invalidEnvelope(at: codingPath)
            case (_, let method?, _, nil, false, false): .call(id: id, method: method)
            case (let id?, nil, false, _, true, false): .result(id: id, chunk: chunk == true)
            case (_, nil, false, nil, false, true), (_, nil, false, false?, false, true): .failure(id: id)
            default: throw Self.invalidEnvelope(at: codingPath)
            }
    }

    private static func invalidEnvelope(at path: [any CodingKey]) -> DecodingError { .dataCorrupted(.init(codingPath: path, debugDescription: "Invalid JSON-RPC message envelope")) }
}

extension Message: Decodable where Payload: Decodable, Fault: Decodable {
    init(from decoder: any Decoder) throws {
        let header = try EnvelopeHeader(from: decoder)
        body =
            switch header.kind {
            case .call(let id, let method): try .call(id: id, method: method, params: header.fields.decodeIfPresent(Payload.self, forKey: .params))
            case .result(let id, let chunk): try .result(id: id, value: header.fields.decode(Payload.self, forKey: .result), chunk: chunk)
            case .failure(let id): try .failure(id: id, error: header.fields.decode(Fault.self, forKey: .error))
            }
    }
}

extension Message: Encodable where Payload: Encodable, Fault: Encodable {
    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: EnvelopeCodingKeys.self)
        try fields.encode(EnvelopeVersion.two, forKey: .jsonrpc)
        switch body {
        case .call(let id, let method, let params):
            try fields.encodeIfPresent(id, forKey: .id)
            try fields.encode(method, forKey: .method)
            try fields.encodeIfPresent(params, forKey: .params)
        case .result(let id, let value, let chunk):
            try fields.encode(id, forKey: .id)
            try fields.encode(value, forKey: .result)
            try fields.encodeIfPresent(chunk ? true : nil, forKey: .chunk)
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

    case call(id: JSONValue, method: String, trace: Trace, request: Result<Request, AggregateError<Reason>>)
    case interrupt(target: JSONValue)
    case ack(target: JSONValue)
    case ignored

    init(from decoder: any Decoder) throws {
        let header = try EnvelopeHeader(from: decoder)
        self =
            switch header.kind {
            case .call(let id, let method):
                switch (id, ControlMessage(rawValue: method)) {
                case (nil, .interrupt), (.null, .interrupt): (try header.fields.decodeIfPresent(ControlMessage.Parameters.self, forKey: .params)?.requestId).map(Self.interrupt) ?? .ignored
                case (nil, .ack), (.null, .ack): (try header.fields.decodeIfPresent(ControlMessage.Parameters.self, forKey: .params)?.requestId).map(Self.ack) ?? .ignored
                case (let id?, nil):
                    try .call(
                        id: id, method: method,
                        trace: Trace(
                            version: header.version?.rawValue, traceId: header.fields.decodeIfPresent(String.self, forKey: .traceId),
                            spanId: header.fields.decodeIfPresent(String.self, forKey: .spanId), sampled: header.fields.decodeIfPresent(Bool.self, forKey: .sampled)),
                        request: Self.decodeRequest(method: method, from: header))
                default: .ignored
                }
            case .result, .failure: .ignored
            }
    }

    private static func decodeRequest(method: String, from header: EnvelopeHeader) -> Result<Request, AggregateError<Reason>> {
        do { return .success(try Request(from: MethodDecoder(method: method, fields: header.fields, codingPath: header.codingPath, userInfo: header.userInfo))) } catch let error as DecodingError {
            let (path, key): ([any CodingKey], (any CodingKey)?) =
                switch error {
                case .keyNotFound(let missing, let stated): (stated.codingPath, missing)
                case .typeMismatch(_, let stated), .valueNotFound(_, let stated), .dataCorrupted(let stated): (stated.codingPath, nil)
                @unknown default: ([], nil)
                }
            let keys: [any CodingKey] = Array(path.dropFirst()) + [key].compactMap(\.self)
            let subject: String = ([method] + keys.map(\.stringValue)).joined(separator: ".")
            return .failure(AggregateError(first: .fail(error: EncodedError(error: DomainError<RPCReason>(subject: subject, cause: error, classifiedBy: RPCReason.malformed)))))
        } catch { return .failure(AggregateError(first: .die(defect: EncodedError(error: error)))) }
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

private struct MethodContainer<Key: CodingKey>: KeyedDecodingAdapter {
    let method: String
    let base: KeyedDecodingContainer<EnvelopeCodingKeys>
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    var allKeys: [Key] { [Key(stringValue: method)].compactMap(\.self) }

    func contains(_ key: Key) -> Bool { key.stringValue == method }

    func prepareKey(_ key: Key) throws -> EnvelopeCodingKeys {
        switch key.stringValue {
        case method: .params
        case _: throw DecodingError.keyNotFound(key, DecodingError.Context(codingPath: codingPath, debugDescription: "Key \(key.stringValue) does not match method \(method)"))
        }
    }

    private func isAbsentOrNil() throws -> Bool { try !base.contains(.params) || base.decodeNil(forKey: .params) }

    private var emptyObject: EmptyObjectDecoder { EmptyObjectDecoder(codingPath: base.codingPath + [EnvelopeCodingKeys.params], userInfo: userInfo) }

    func decodeNil(forKey key: Key) throws -> Bool {
        _ = try prepareKey(key)
        return try isAbsentOrNil()
    }

    func decode(_ type: Int128.Type, forKey key: Key) throws -> Int128 { try params(for: key, decodeEmpty: Int128.init(from:)) { try base.decode(type, forKey: $0) } }

    func decode(_ type: UInt128.Type, forKey key: Key) throws -> UInt128 { try params(for: key, decodeEmpty: UInt128.init(from:)) { try base.decode(type, forKey: $0) } }

    func decode<Value: Decodable>(_ type: Value.Type, forKey key: Key) throws -> Value { try params(for: key, decodeEmpty: Value.init(from:)) { try base.decode(type, forKey: $0) } }

    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) throws -> KeyedDecodingContainer<NestedKey> {
        try params(for: key, decodeEmpty: { (empty: EmptyObjectDecoder) in empty.container(keyedBy: type) }) { try base.nestedContainer(keyedBy: type, forKey: $0) }
    }

    func superDecoder() throws -> any Decoder { MethodDecoder(method: method, fields: base, codingPath: codingPath, userInfo: userInfo) }

    func superDecoder(forKey key: Key) throws -> any Decoder { try params(for: key, decodeEmpty: { $0 }) { try base.superDecoder(forKey: $0) } }

    private func params<Value>(for key: Key, decodeEmpty: (EmptyObjectDecoder) throws -> Value, _ decode: (EnvelopeCodingKeys) throws -> Value) throws -> Value {
        let key = try prepareKey(key)
        return try isAbsentOrNil() ? decodeEmpty(emptyObject) : decode(key)
    }
}

private struct EmptyObjectDecoder: Decoder {
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    func container<Key: CodingKey>(keyedBy _: Key.Type) -> KeyedDecodingContainer<Key> { KeyedDecodingContainer(EmptyKeyedContainer<Key>(codingPath: codingPath, userInfo: userInfo)) }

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
    func decode<Value: Decodable>(_: Value.Type, forKey key: Key) throws -> Value { throw missing(key) }

    func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type, forKey key: Key) throws -> KeyedDecodingContainer<NestedKey> { throw missing(key) }
    func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer { throw missing(key) }
    func superDecoder() throws -> any Decoder { EmptyObjectDecoder(codingPath: codingPath, userInfo: userInfo) }
    func superDecoder(forKey key: Key) throws -> any Decoder { throw missing(key) }
}
