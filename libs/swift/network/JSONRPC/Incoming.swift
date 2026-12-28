internal import Encoding
internal import Foundation
internal import Metrics
internal import OTelSemanticConventions
internal import Tracing

// --- [TYPES] ---------------------------------------------------------------------------

enum Incoming<Request: Decodable & Sendable>: DecodableWithConfiguration, Sendable {
    struct Call: Sendable {
        let method: String
        let version: String?
        let parent: String?
        let request: Result<Request, JSONRPCError>
    }

    case call(id: JSONValue, Call)
    case notification(Result<Request, JSONRPCError>)
    case interrupt(target: JSONValue)
    case ack(target: JSONValue)
    case ignored

    init(from decoder: any Decoder, configuration dialect: Dialect) throws(any Error) {
        let envelope = try Envelope(from: decoder)
        self =
            switch envelope.kind {
            case .call(nil, let method), .call(.null, let method):
                switch method {
                case dialect.cancel: try dialect.target(of: envelope).map(Self.interrupt) ?? .ignored
                case dialect.acknowledge: try dialect.target(of: envelope).map(Self.ack) ?? .ignored
                default: .notification(Self.request(method, in: envelope))
                }
            case .call(let id?, let method): try .call(id: id, Call(method: method, version: envelope.version?.rawValue, parent: envelope.traceParent, request: Self.request(method, in: envelope)))
            case .result, .failure: .ignored
            }
    }

    private static func request(_ method: String, in envelope: Envelope) -> Result<Request, JSONRPCError> {
        Result { () throws(any Error) in
            switch try envelope.fields.contains(.params) && !envelope.fields.decodeNil(forKey: .params) {
            case true: try Request(from: MethodDecoder(method: method, fields: envelope.fields, userInfo: envelope.userInfo))
            case false: try JSONDecoder.wire.decode(Request.self, from: JSONEncoder().encode([method: [String: String]()]))
            }
        }.mapError { error in .malformed(method: method, error as? DecodingError ?? .dataCorrupted(.init(codingPath: envelope.fields.codingPath, debugDescription: "", underlyingError: error))) }
    }
}

private struct MethodDecoder: Decoder {
    let method: String
    let fields: KeyedDecodingContainer<Envelope.Key>
    let userInfo: [CodingUserInfoKey: Any]

    var codingPath: [any CodingKey] { fields.codingPath }

    func container<Key: CodingKey>(keyedBy _: Key.Type) -> KeyedDecodingContainer<Key> { KeyedDecodingContainer(MethodContainer<Key>(method: method, base: fields)) }

    func unkeyedContainer() throws(any Error) -> any UnkeyedDecodingContainer { throw mismatch() }

    func singleValueContainer() throws(any Error) -> any SingleValueDecodingContainer { throw mismatch() }

    private func mismatch() -> DecodingError { .typeMismatch([String: Any].self, DecodingError.Context(codingPath: codingPath, debugDescription: "Expected keyed method container")) }
}

private struct MethodContainer<Key: CodingKey>: KeyedDecodingAdapter {
    let method: String
    let base: KeyedDecodingContainer<Envelope.Key>

    var allKeys: [Key] { [Key(stringValue: method)].compactMap(\.self) }

    func contains(_ key: Key) -> Bool { key.stringValue == method }

    func prepareKey(_ key: Key) throws(any Error) -> Envelope.Key {
        switch key.stringValue {
        case method: .params
        default: throw DecodingError.keyNotFound(key, DecodingError.Context(codingPath: codingPath, debugDescription: "Key \(key.stringValue) does not match method \(method)"))
        }
    }
}

private struct TraceContextCarrier: Extractor { func extract(key: String, from carrier: [String: String]) -> String? { carrier[key] } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Envelope {
    fileprivate var traceParent: String? {
        get throws(any Error) {
            let (trace, span, sampled) = try (
                fields.decodeIfPresent(String.self, forKey: .traceId), fields.decodeIfPresent(String.self, forKey: .spanId), fields.decodeIfPresent(Bool.self, forKey: .sampled)
            )
            return trace.flatMap { trace in span.map { span in "00-\(trace)-\(span)-\(sampled == false ? "00" : "01")" } }
        }
    }
}

extension Incoming.Call {
    func recorded<Output>(under id: JSONValue, in dialect: Dialect, _ perform: (Request) async throws(any Error) -> Output) async -> Result<Output, any Error> {
        let started = ContinuousClock.now
        let outcome = await traced(under: id, in: dialect, perform)
        let name =
            switch request {
            case .success: method
            case .failure: "_OTHER"
            }
        let failed = outcome.fault.map { error in [("error.type", String(reflecting: type(of: error)))] } ?? []
        Metrics::Timer(label: "rpc.server.call.duration", dimensions: [("rpc.system.name", "jsonrpc"), ("rpc.method", name), ("unit", "s")] + failed).record(duration: started.duration(to: .now))
        return outcome
    }

    private func traced<Output>(under id: JSONValue, in dialect: Dialect, _ perform: (Request) async throws(any Error) -> Output) async -> Result<Output, any Error> {
        var context = InstrumentationContext.current ?? .topLevel
        parent.map { parent in InstrumentationSystem.instrument.extract(["traceparent": parent], into: &context, using: TraceContextCarrier()) }
        return await Tracing.withSpan(method, context: context, ofKind: .server) { span in
            span.attributes.rpc.system.name = .init(rawValue: "jsonrpc")
            span.attributes.rpc.method = method
            span.attributes.jsonrpc.protocol.version = version
            span.attributes.jsonrpc.request.id =
                switch id {
                case .string(let text): text
                case .integer(let integer): integer.description
                case .unsignedInteger(let integer): integer.description
                case .number(let number): Int64(exactly: number)?.description ?? number.description
                case .null, .bool, .array, .object: nil
                }
            let outcome = await Result { () async throws(any Error) in
                try Task.checkCancellation()
                return try await perform(try request.get())
            }
            outcome.fault.map { error in
                span.recordError(error)
                span.setStatus(SpanStatus(code: .error))
                span.attributes.error.type = .init(rawValue: String(reflecting: type(of: error)))
                span.attributes.rpc.response.statusCode = Fault(error, in: dialect)?.code.rawValue.description
            }
            return outcome
        }
    }
}

extension Result {
    fileprivate var fault: Failure? {
        switch self {
        case .failure(let error) where !(error is CancellationError) && !Task.isCancelled: error
        case .failure, .success: nil
        }
    }
}
