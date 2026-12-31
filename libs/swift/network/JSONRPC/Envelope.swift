internal import CasePathsCore
internal import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

struct Envelope {
    enum Key: CodingKey { case jsonrpc, id, method, params, chunk, result, error, discard, traceId, spanId, sampled }

    struct ID: Codable, Hashable, Sendable {
        static let null = Self(.null)

        let value: JSONValue
        private let spelling: UTF8Key?

        init(_ value: JSONValue = .string(UUID().uuidString)) { (self.value, spelling) = (value, value[case: \.string].map(UTF8Key.init)) }

        init(from decoder: any Decoder) throws(any Error) {
            let scalar = try decoder.singleValueContainer()
            let value: JSONValue? = try scalar.decodeNil() ? .null : scalar.decodeIfMatching(String.self).map(JSONValue.string) ?? JSONValue.number(in: scalar)
            self.init(try DecodingError.require(value, or: .typeMismatch(Self.self, .init(codingPath: scalar.codingPath, debugDescription: "Expected a string, number or null ID"))))
        }

        func encode(to encoder: any Encoder) throws(any Error) { try value.encode(to: encoder) }
    }

    enum Member {
        case call(Envelope, method: String)
        case reply(Envelope)
        case interrupt(ID)
        case acknowledge(ID)
        case ping, pong, eof
        case malformedControl(DecodingError)
        case invalidRequest(DecodingError)
        case invalidReply(DecodingError)

        var replyError: DecodingError? { if case .invalidReply(let error) = self { error } else { nil } }

        var isReply: Bool { if case .reply = self { true } else { replyError != nil } }
    }

    let frame: JSONRPCError.Frame
    let id: ID?
    let discards: Bool
    let dialect: Dialect
    let fields: KeyedDecodingContainer<Key>
    let userInfo: [CodingUserInfoKey: Any]

    var isUncorrelated: Bool { frame == .failure && id == dialect.uncorrelated }

    // --- [ROUTING]

    static func members(from decoder: any Decoder, dialect: Dialect) throws(any Error) -> (members: [Member], isBatch: Bool) {
        switch Result(catching: decoder.unkeyedContainer) {
        case .failure(DecodingError.typeMismatch), .failure(DecodingError.valueNotFound): return ([try member(from: decoder, dialect: dialect)], false)
        case .failure(let error): throw error
        case .success(var list):
            let members = try (0..<(list.count ?? 0)).map { _ throws(any Error) in try member(from: list.superDecoder(), dialect: dialect) }
            let invalid = DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid JSON-RPC batch"))
            let refused: Member = members.contains(where: \.isReply) ? .invalidReply(invalid) : .invalidRequest(invalid)
            return dialect.allowsBatches && !members.isEmpty ? (members, true) : ([refused], false)
        }
    }

    private static func member(from decoder: any Decoder, dialect: Dialect) throws(any Error) -> Member {
        var isReply = false
        do {
            let fields = try decoder.container(keyedBy: Key.self)
            let (hasResult, hasError) = (fields.contains(.result), fields.contains(.error))
            isReply = hasResult || hasError || (fields.contains(.id) && !fields.contains(.method))
            let (version, id, method) = try (fields.stated(Dialect.Version.self, at: .jsonrpc), fields.stated(ID.self, at: .id), fields.stated(String.self, at: .method))
            let invalid = DecodingError.dataCorrupted(.init(codingPath: fields.codingPath, debugDescription: "Invalid JSON-RPC message envelope"))
            try DecodingError.require(version == dialect.version && !(isReply && fields.contains(.params)), invalid)
            let isAllowed = id.map(dialect.rules.allows)
            let control = try isReply || (id ?? .null) != .null ? nil : method.flatMap { method throws(any Error) in try dialect.control(method, in: fields) }
            func states(_ key: Key) throws(any Error) -> Bool { try fields.decodeIfPresent(Bool.self, forKey: key) == true }
            func envelope(_ frame: JSONRPCError.Frame, discards: Bool = false) -> Self {
                Self(frame: frame, id: id, discards: discards, dialect: dialect, fields: fields, userInfo: decoder.userInfo)
            }
            return switch (control, method, hasResult, hasError) {
            case (let control?, _, _, _): control
            case (nil, let method?, false, false) where isAllowed != false:
                .call(envelope(id == nil ? .notification : .call, discards: try dialect.rules == .effect && states(.discard)), method: method)
            case (nil, nil, true, false) where isAllowed == true: .reply(envelope(try dialect.acknowledge != nil && states(.chunk) ? .chunk : .result))
            case (nil, nil, false, true) where isAllowed == true || id == dialect.uncorrelated: .reply(envelope(.failure))
            default: throw invalid
            }
        } catch let error as DecodingError { return isReply ? .invalidReply(error) : .invalidRequest(error) }
    }

    // --- [PAYLOADS]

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

    func failure() -> JSONRPCError { do { return try fields.decode(Refusal.self, forKey: .error, configuration: self).failure } catch { return JSONRPCError(error) } }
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

private struct Projection<Output>: DecodableWithConfiguration {
    let output: Output

    init(from decoder: any Decoder, configuration read: @escaping (any Decoder) throws(any Error) -> Output) throws(any Error) { output = try read(decoder) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Wire {
    func encoded(_ value: some Encodable) throws(JSONRPCError) -> Data { try admitted(JSONRPCError.catching { try encoder.encode(value) }) }

    func call<Params: Encodable & Sendable>(_ id: Envelope.ID?, method: String, params: Params?) throws(JSONRPCError) -> Data {
        let message = try encoded(Message(jsonrpc: dialect.version, id: id, method: method, params: params))
        switch (dialect.rules, params) {
        case (.effect, _), (_, nil): return message
        case (let rules, let params?):
            do { try JSONDecoder().read(message) { decoder in try rules.requireArguments(in: decoder.container(keyedBy: Envelope.Key.self)) } } catch {
                throw .encoding(.invalidValue(params, .init(codingPath: [Envelope.Key.params], debugDescription: "Invalid JSON-RPC parameters", underlyingError: error)))
            }
            return message
        }
    }

    func control(_ method: String, _ id: Envelope.ID) throws(JSONRPCError) -> Data { try encoded(Message(jsonrpc: dialect.version, method: method, params: [dialect.idKey: id])) }

    func result(_ id: Envelope.ID, _ value: some Encodable & Sendable, isChunk: Bool = false) throws(Defect) -> Data {
        try response(Message(jsonrpc: dialect.version, id: id, result: value, chunk: isChunk ? true : nil))
    }

    func response(_ value: some Encodable) throws(Defect) -> Data { do throws(JSONRPCError) { return try encoded(value) } catch { throw Defect(error: error) } }
}

extension JSONDecoder {
    static var wire: JSONDecoder { JSONDecoder(dateDecodingStrategy: .iso8601) }

    func read<Output>(_ message: Data, _ body: @escaping (any Decoder) throws(any Error) -> Output) throws(any Error) -> Output {
        try decode(Projection<Output>.self, from: message, configuration: body).output
    }
}

extension KeyedDecodingContainer { func stated<Value: Decodable>(_ type: Value.Type, at key: Key) throws(any Error) -> Value? { try contains(key) ? decode(type, forKey: key) : nil } }
