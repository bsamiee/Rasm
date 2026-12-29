internal import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

struct Envelope: Decodable {
    enum Key: CodingKey {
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

    enum Version: String, Codable { case two = "2.0" }

    enum Kind {
        case call(id: JSONValue?, method: String)
        case result(id: JSONValue, isChunk: Bool)
        case failure(id: JSONValue)
    }

    let kind: Kind
    let version: Version?
    let fields: KeyedDecodingContainer<Key>
    let userInfo: [CodingUserInfoKey: Any]

    init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: Key.self)
        let (version, id, method, chunk) = try (
            fields.stated(Version.self, at: .jsonrpc), fields.stated(JSONValue.self, at: .id), fields.stated(String.self, at: .method), fields.stated(Bool.self, at: .chunk)
        )
        let invalid = DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid JSON-RPC message envelope"))
        kind =
            switch (id, method, fields.contains(.result), fields.contains(.error)) {
            case (.bool, _, _, _), (.array, _, _, _), (.object, _, _, _): throw invalid
            case (_, let method?, false, false) where chunk == nil: .call(id: id, method: method)
            case (let id?, nil, true, false) where !fields.contains(.params): .result(id: id, isChunk: chunk == true)
            case (let id?, nil, false, true) where !fields.contains(.params) && chunk != true: .failure(id: id)
            default: throw invalid
            }
        (self.version, self.fields, userInfo) = (version, fields, decoder.userInfo)
    }

    var hasParams: Bool { get throws(any Error) { try fields.contains(.params) && !fields.decodeNil(forKey: .params) } }

    var frame: JSONRPCError.Frame {
        switch kind {
        case .call(nil, _): .notification
        case .call: .call
        case .result(_, isChunk: true): .chunk
        case .result: .result
        case .failure: .failure
        }
    }

    func value<Value: Decodable>(_ type: Value.Type = Value.self, at key: Key) throws(JSONRPCError) -> Value { try JSONRPCError.catching { try fields.decode(type, forKey: key) } }

    func params<Params: Decodable>(_ type: Params.Type = Params.self) throws(JSONRPCError) -> Params {
        try JSONRPCError.catching { try fields.contains(.params) ? fields.decode(type, forKey: .params) : JSONDecoder.wire.decode(type, from: Data("null".utf8)) }
    }

    func failure() throws(JSONRPCError) -> JSONRPCError { try value(Refusal.self, at: .error).failure }
}

struct Received<Output>: DecodableWithConfiguration {
    let output: Output

    init(from decoder: any Decoder, configuration read: (Envelope) throws(JSONRPCError) -> Output) throws(any Error) { output = try read(Envelope(from: decoder)) }
}

enum Message<Payload: Encodable & Sendable>: Encodable, Sendable {
    case call(id: JSONValue?, method: String, params: Payload?)
    case result(id: JSONValue, value: Payload, isChunk: Bool = false)
    case failure(id: JSONValue, error: Fault)

    var id: JSONValue? {
        switch self {
        case .call(let id, _, _): id
        case .result(let id, _, _), .failure(let id, _): id
        }
    }

    func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: Envelope.Key.self)
        try fields.encode(Envelope.Version.two, forKey: .jsonrpc)
        try fields.encodeIfPresent(id, forKey: .id)
        switch self {
        case .call(_, let method, let params):
            try fields.encode(method, forKey: .method)
            try fields.encodeIfPresent(params, forKey: .params)
        case .result(_, let value, let isChunk):
            try fields.encode(value, forKey: .result)
            try fields.encodeIfPresent(isChunk ? true : nil, forKey: .chunk)
        case .failure(_, let error): try fields.encode(error, forKey: .error)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Wire {
    func encoded(_ value: some Encodable) throws(JSONRPCError) -> Data { try admitted(JSONRPCError.catching { try encoder.encode(value) }) }

    func result(_ id: JSONValue, _ value: some Encodable & Sendable, isChunk: Bool = false) throws(Defect) -> Data { try response(Message.result(id: id, value: value, isChunk: isChunk)) }

    func response(_ value: some Encodable) throws(Defect) -> Data { do throws(JSONRPCError) { return try encoded(value) } catch { throw Defect(error: error) } }
}

extension JSONDecoder { static var wire: JSONDecoder { JSONDecoder(dateDecodingStrategy: .iso8601) } }

extension JSONEncoder { static var wire: JSONEncoder { JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601) } }

extension KeyedDecodingContainer { func stated<Value: Decodable>(_ type: Value.Type, at key: Key) throws(any Error) -> Value? { try contains(key) ? decode(type, forKey: key) : nil } }
