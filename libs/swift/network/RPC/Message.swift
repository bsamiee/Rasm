import Encoding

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

    private enum CodingKeys: CodingKey {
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
