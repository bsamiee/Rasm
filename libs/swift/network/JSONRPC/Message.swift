internal import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

enum ControlMessage: String {
    case interrupt = "@effect/rpc/Interrupt"
    case ack = "@effect/rpc/Ack"

    struct Parameters: Codable, Sendable { let requestId: JSONValue? }
}

enum ResultDelivery: Equatable, Sendable {
    case final
    case chunk
}

// --- [MODELS] --------------------------------------------------------------------------

struct Message<Payload: Sendable, Fault: Sendable>: Sendable {
    enum Body: Sendable {
        case call(id: JSONValue?, method: String, params: Payload?)
        case result(id: JSONValue, value: Payload, delivery: ResultDelivery)
        case failure(id: JSONValue?, error: Fault)

        var frame: JSONRPCError.Frame {
            switch self {
            case .call(nil, _, _): .notification
            case .call: .call
            case .result(_, _, .chunk): .chunk
            case .result(_, _, .final): .result
            case .failure: .failure
            }
        }
    }

    let body: Body

    init(_ body: Body) { self.body = body }
}

private enum EnvelopeVersion: String, Codable { case two = "2.0" }

private enum EnvelopeCodingKeys: CodingKey {
    case jsonrpc
    case id
    case method
    case params
    case chunk
    case result
    case error
    case traceId
    case spanId
    case sampled
}

enum EnvelopeKind: Decodable {
    case call(id: JSONValue?, method: String)
    case result(id: JSONValue, delivery: ResultDelivery)
    case failure(id: JSONValue?)

    init(from decoder: any Decoder) throws(DecodingError) { self = try EnvelopeHeader(from: decoder).kind }
}

private struct EnvelopeHeader {
    let kind: EnvelopeKind
    let version: EnvelopeVersion?
    let fields: KeyedDecodingContainer<EnvelopeCodingKeys>
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    init(from decoder: any Decoder) throws(DecodingError) {
        let fields = try DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: EnvelopeCodingKeys.self) }
        let (version, id, method, chunk) = try (
            fields.present(EnvelopeVersion.self, at: .jsonrpc), fields.present(JSONValue.self, at: .id), fields.present(String.self, at: .method), fields.present(Bool.self, at: .chunk)
        )
        let hasParams = fields.contains(.params)
        let hasResult = fields.contains(.result)
        let hasError = fields.contains(.error)
        let invalid = DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid JSON-RPC message envelope"))
        kind =
            switch (id, method) {
            case (.bool, _), (.array, _), (.object, _): throw invalid
            case (_, let method?) where chunk == nil && !hasResult && !hasError: .call(id: id, method: method)
            case (let id?, nil) where !hasParams && hasResult && !hasError: .result(id: id, delivery: chunk == true ? .chunk : .final)
            case (_, nil) where !hasParams && !hasResult && hasError && chunk != true: .failure(id: id)
            default: throw invalid
            }
        (self.version, self.fields, codingPath, userInfo) = (version, fields, decoder.codingPath, decoder.userInfo)
    }
}

extension Message: Decodable where Payload: Decodable, Fault: Decodable {
    init(from decoder: any Decoder) throws(DecodingError) {
        let header = try EnvelopeHeader(from: decoder)
        body = try DecodingError.converting(at: decoder.codingPath) { () throws(any Error) -> Body in
            switch header.kind {
            case .call(let id, let method): try .call(id: id, method: method, params: header.fields.decodeIfPresent(Payload.self, forKey: .params))
            case .result(let id, let delivery): try .result(id: id, value: header.fields.decode(Payload.self, forKey: .result), delivery: delivery)
            case .failure(let id): try .failure(id: id, error: header.fields.decode(Fault.self, forKey: .error))
            }
        }
    }
}

extension Message: Encodable where Payload: Encodable, Fault: Encodable {
    func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(self, at: encoder.codingPath) {
            var fields = encoder.container(keyedBy: EnvelopeCodingKeys.self)
            try fields.encode(EnvelopeVersion.two, forKey: .jsonrpc)
            switch body {
            case .call(let id, let method, let params):
                try fields.encodeIfPresent(id, forKey: .id)
                try fields.encode(method, forKey: .method)
                try fields.encodeIfPresent(params, forKey: .params)
            case .result(let id, let value, let delivery):
                try fields.encode(id, forKey: .id)
                try fields.encode(value, forKey: .result)
                try fields.encodeIfPresent(delivery == .chunk ? true : nil, forKey: .chunk)
            case .failure(let id, let error):
                try fields.encode(id, forKey: .id)
                try fields.encode(error, forKey: .error)
            }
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

    init(from decoder: any Decoder) throws(DecodingError) {
        let header = try EnvelopeHeader(from: decoder)
        self =
            switch header.kind {
            case .call(let id, let method):
                switch (id, ControlMessage(rawValue: method)) {
                case (nil, let control?), (.null, let control?):
                    try header.fields.ifPresent(ControlMessage.Parameters.self, at: .params)?.requestId.map { target in
                        switch control {
                        case .interrupt: .interrupt(target: target)
                        case .ack: .ack(target: target)
                        }
                    } ?? .ignored
                case (let id?, nil):
                    try .call(
                        id: id, method: method,
                        trace: Trace(
                            version: header.version?.rawValue, traceId: header.fields.ifPresent(String.self, at: .traceId), spanId: header.fields.ifPresent(String.self, at: .spanId),
                            sampled: header.fields.ifPresent(Bool.self, at: .sampled)), request: Self.decodeRequest(method: method, from: header))
                default: .ignored
                }
            case .result, .failure: .ignored
            }
    }

    private static func decodeRequest(method: String, from header: EnvelopeHeader) -> Result<Request, AggregateError<Reason>> {
        Result { try Request(from: MethodDecoder(method: method, fields: header.fields, codingPath: header.codingPath, userInfo: header.userInfo)) }.mapError { error in
            let reason: Reason =
                switch error {
                case let failure as DecodingError: .fail(error: EncodedError(error: JSONRPCError(.malformed(method: method, failure))))
                default: .die(defect: EncodedError(error: error))
                }
            return AggregateError(first: reason)
        }
    }
}

private struct MethodDecoder: Decoder {
    let method: String
    let fields: KeyedDecodingContainer<EnvelopeCodingKeys>
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    func container<Key: CodingKey>(keyedBy _: Key.Type) -> KeyedDecodingContainer<Key> {
        KeyedDecodingContainer(MethodContainer<Key>(method: method, base: fields, codingPath: codingPath, userInfo: userInfo))
    }

    func unkeyedContainer() throws(DecodingError) -> any UnkeyedDecodingContainer {
        throw .typeMismatch([Any].self, DecodingError.Context(codingPath: codingPath, debugDescription: "Expected keyed method container"))
    }

    func singleValueContainer() throws(DecodingError) -> any SingleValueDecodingContainer {
        throw .typeMismatch(Any.self, DecodingError.Context(codingPath: codingPath, debugDescription: "Expected keyed method container"))
    }
}

private struct MethodContainer<Key: CodingKey>: KeyedDecodingAdapter {
    let method: String
    let base: KeyedDecodingContainer<EnvelopeCodingKeys>
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    var allKeys: [Key] { [Key(stringValue: method)].compactMap(\.self) }

    func contains(_ key: Key) -> Bool { key.stringValue == method }

    func prepareKey(_ key: Key) throws(DecodingError) -> EnvelopeCodingKeys {
        switch key.stringValue {
        case method: .params
        case _: throw .keyNotFound(key, DecodingError.Context(codingPath: codingPath, debugDescription: "Key \(key.stringValue) does not match method \(method)"))
        }
    }

    private func isAbsentOrNil() throws(DecodingError) -> Bool { try DecodingError.converting(at: codingPath) { try !base.contains(.params) || base.decodeNil(forKey: .params) } }

    private var emptyObject: EmptyObjectDecoder { EmptyObjectDecoder(codingPath: base.codingPath + [EnvelopeCodingKeys.params], userInfo: userInfo) }

    func decodeNil(forKey key: Key) throws(DecodingError) -> Bool {
        _ = try prepareKey(key)
        return try isAbsentOrNil()
    }

    func decode(_ type: Int128.Type, forKey key: Key) throws(DecodingError) -> Int128 { try params(for: key, decodeEmpty: Int128.init(from:)) { try base.decode(type, forKey: $0) } }

    func decode(_ type: UInt128.Type, forKey key: Key) throws(DecodingError) -> UInt128 { try params(for: key, decodeEmpty: UInt128.init(from:)) { try base.decode(type, forKey: $0) } }

    func decode<Value: Decodable>(_ type: Value.Type, forKey key: Key) throws(DecodingError) -> Value { try params(for: key, decodeEmpty: Value.init(from:)) { try base.decode(type, forKey: $0) } }

    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) throws(DecodingError) -> KeyedDecodingContainer<NestedKey> {
        try params(for: key, decodeEmpty: { empty in empty.container(keyedBy: type) }, decode: { parameter in try base.nestedContainer(keyedBy: type, forKey: parameter) })
    }

    func superDecoder() -> any Decoder { MethodDecoder(method: method, fields: base, codingPath: codingPath, userInfo: userInfo) }

    func superDecoder(forKey key: Key) throws(DecodingError) -> any Decoder { try params(for: key, decodeEmpty: { empty in empty }, decode: { parameter in try base.superDecoder(forKey: parameter) }) }

    private func params<Value, EmptyFailure: Error, Failure: Error>(
        for key: Key, decodeEmpty: (EmptyObjectDecoder) throws(EmptyFailure) -> Value, decode: (EnvelopeCodingKeys) throws(Failure) -> Value
    ) throws(DecodingError) -> Value {
        let key = try prepareKey(key)
        let empty = try isAbsentOrNil()
        return try DecodingError.converting(at: codingPath) { try empty ? decodeEmpty(emptyObject) : decode(key) }
    }
}

private struct EmptyObjectDecoder: Decoder {
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    func container<Key: CodingKey>(keyedBy _: Key.Type) -> KeyedDecodingContainer<Key> { KeyedDecodingContainer(EmptyKeyedContainer<Key>(codingPath: codingPath, userInfo: userInfo)) }

    func unkeyedContainer() throws(DecodingError) -> any UnkeyedDecodingContainer {
        throw .typeMismatch([Any].self, DecodingError.Context(codingPath: codingPath, debugDescription: "Expected array but found empty object"))
    }

    func singleValueContainer() throws(DecodingError) -> any SingleValueDecodingContainer {
        throw .typeMismatch(Any.self, DecodingError.Context(codingPath: codingPath, debugDescription: "Expected value but found empty object"))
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

    func decodeNil(forKey key: Key) throws(DecodingError) -> Bool { throw missing(key) }
    func decode<Value: Decodable>(_: Value.Type, forKey key: Key) throws(DecodingError) -> Value { throw missing(key) }

    func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type, forKey key: Key) throws(DecodingError) -> KeyedDecodingContainer<NestedKey> { throw missing(key) }
    func nestedUnkeyedContainer(forKey key: Key) throws(DecodingError) -> any UnkeyedDecodingContainer { throw missing(key) }
    func superDecoder() -> any Decoder { EmptyObjectDecoder(codingPath: codingPath, userInfo: userInfo) }
    func superDecoder(forKey key: Key) throws(DecodingError) -> any Decoder { throw missing(key) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension KeyedDecodingContainer where K == EnvelopeCodingKeys {
    fileprivate func present<Value: Decodable>(_ type: Value.Type, at key: K) throws(DecodingError) -> Value? {
        try DecodingError.converting(at: codingPath + [key]) { try contains(key) ? decode(type, forKey: key) : nil }
    }

    fileprivate func ifPresent<Value: Decodable>(_ type: Value.Type, at key: K) throws(DecodingError) -> Value? {
        try DecodingError.converting(at: codingPath + [key]) { try decodeIfPresent(type, forKey: key) }
    }
}
