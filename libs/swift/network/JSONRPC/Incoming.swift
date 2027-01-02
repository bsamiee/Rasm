internal import Concurrency
internal import Encoding
internal import Foundation
internal import Instrumentation
internal import Metrics
internal import OTelSemanticConventions
internal import Tracing

// --- [TYPES] ---------------------------------------------------------------------------

struct Incoming: Sendable {
    struct Call: Sendable {
        let method: String
        let version: String?
        let context: InstrumentationContext
    }

    let perform: @Sendable () async throws(any Error) -> Server.Response
}

private struct TraceContextCarrier: Extractor { func extract(key: String, from parent: String) -> String? { key == "traceparent" ? parent : nil } }

extension Incoming.Call {
    init(_ method: String?, in envelope: Envelope) {
        var context = InstrumentationContext.current ?? .topLevel
        let fields = envelope.dialect.rules == .effect ? envelope.fields : nil
        switch (try? fields?.decodeIfPresent(String.self, forKey: .traceId), try? fields?.decodeIfPresent(String.self, forKey: .spanId)) {
        case (let trace?, let span?):
            let flags = (try? fields?.decodeIfPresent(Bool.self, forKey: .sampled)) == false ? "00" : "01"
            InstrumentationSystem.instrument.extract("00-\(trace)-\(span)-\(flags)", into: &context, using: TraceContextCarrier())
        default: break
        }
        self.init(method: method ?? "_OTHER", version: envelope.dialect.version?.rawValue, context: context)
    }

    func recorded(under id: Envelope.ID, _ respond: () async -> (error: any Error, code: JSONRPCError.ErrorObject.Code?)?) async {
        await Tracing.withSpan(method, context: context, ofKind: .server) { span in
            let started = ContinuousClock.now
            await record(respond(), on: span, under: id, since: started)
        }
    }

    func record(_ failure: (error: any Error, code: JSONRPCError.ErrorObject.Code?), under id: Envelope.ID) {
        Tracing.withSpan(method, context: context, ofKind: .server) { span in record(failure, on: span, under: id, since: .now) }
    }

    private func record(_ failure: (error: any Error, code: JSONRPCError.ErrorObject.Code?)?, on span: any Tracing::Span, under id: Envelope.ID, since started: ContinuousClock.Instant) {
        let system = "jsonrpc"
        let status = failure?.code.map { String($0.rawValue) }
        let cause: (any Error)? = failure.flatMap { failure in
            let error = (failure.error as? Defect)?.error ?? failure.error
            return error.isCancellation ? nil : error
        }
        let errorType = cause.map { cause in status ?? JSONRPCError(cause).reason.name }
        let recording = span.isRecording ? span : nil
        recording?.updateAttributes { attributes in
            attributes.rpc.system.name = .init(rawValue: system)
            attributes.rpc.method = method
            attributes.rpc.response.statusCode = status
            attributes.jsonrpc.protocol.version = version
            attributes.jsonrpc.request.id =
                switch id.value {
                case .string(let text): text
                case .integer(let integer): String(integer)
                case .unsignedInteger(let integer): String(integer)
                case .number(let number): String(number)
                case .decimal(let number): number.description
                case .null, .bool, .array, .object: nil
                }
            attributes.error.type = errorType.map { name in .init(rawValue: name) }
        }
        switch cause {
        case let cause?:
            recording?.recordError(cause)
            recording?.setStatus(SpanStatus(code: .error, message: cause.encodedMessage))
        case nil: ()
        }
        let dimensions: [(String, String)?] = [
            (OTelAttribute.rpc.system.name, system), (OTelAttribute.rpc.method, method), ("unit", "s"), errorType.map { (OTelAttribute.error.type, $0) },
            status.map { (OTelAttribute.rpc.response.statusCode, $0) }
        ]
        Metrics::Timer(label: "rpc.server.call.duration", dimensions: dimensions.compactMap(\.self)).record(duration: started.duration(to: .now))
    }
}

private final class MethodDecoder: Decoder {
    let method: String
    let fields: KeyedDecodingContainer<Envelope.Key>
    let arguments: any Decoder
    private(set) var isRecognized: Bool?

    init(_ method: String, in envelope: Envelope) throws(any Error) {
        (self.method, fields) = (method, envelope.fields)
        let stated = fields.contains(.params)
        let isNull = try stated && fields.decodeNil(forKey: .params)
        arguments = try stated && !isNull ? fields.superDecoder(forKey: .params) : EmptyArguments<Envelope.Key>(base: fields, userInfo: envelope.userInfo, isNull: isNull)
    }

    var codingPath: [any CodingKey] { fields.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { arguments.userInfo }
    private var mismatch: DecodingError { .typeMismatch([String: Any].self, .init(codingPath: codingPath, debugDescription: "Expected a keyed method container")) }

    func matches(_ key: some CodingKey) -> Bool {
        let isExact = key.stringValue.utf8.elementsEqual(method.utf8)
        isRecognized = isRecognized == true || isExact
        return isExact
    }

    func container<Key: CodingKey>(keyedBy _: Key.Type) -> KeyedDecodingContainer<Key> {
        isRecognized = isRecognized ?? false
        let keys = Key(stringValue: method).map { matches($0) ? [$0] : [] } ?? []
        return KeyedDecodingContainer(MethodContainer(decoder: self, allKeys: keys))
    }

    func unkeyedContainer() throws(DecodingError) -> any UnkeyedDecodingContainer { throw mismatch }
    func singleValueContainer() throws(DecodingError) -> any SingleValueDecodingContainer { throw mismatch }
}

private struct MethodContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let decoder: MethodDecoder
    let allKeys: [Key]

    var codingPath: [any CodingKey] { decoder.codingPath }

    func contains(_ key: Key) -> Bool { decoder.matches(key) }

    func superDecoder(forKey key: Key) throws(DecodingError) -> any Decoder {
        try DecodingError.require(contains(key), .keyNotFound(key, .init(codingPath: codingPath, debugDescription: "Key \(key.stringValue) does not match method \(decoder.method)")))
        return decoder.arguments
    }

    func superDecoder() -> any Decoder { decoder.arguments }

    func decodeNil(forKey key: Key) throws(DecodingError) -> Bool {
        _ = try superDecoder(forKey: key)
        return false
    }

    func decode(_ type: Int128.Type, forKey key: Key) throws(any Error) -> Int128 { try superDecoder(forKey: key).singleValueContainer().decode(type) }
    func decode(_ type: UInt128.Type, forKey key: Key) throws(any Error) -> UInt128 { try superDecoder(forKey: key).singleValueContainer().decode(type) }

    func decode<Value: Decodable>(_ type: Value.Type, forKey key: Key) throws(any Error) -> Value { try superDecoder(forKey: key).singleValueContainer().decode(type) }
    func decodeIfPresent<Value: Decodable>(_ type: Value.Type, forKey key: Key) throws(any Error) -> Value? { try contains(key) ? decoder.arguments.singleValueContainer().decode(type) : nil }

    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) throws(any Error) -> KeyedDecodingContainer<NestedKey> {
        try superDecoder(forKey: key).container(keyedBy: type)
    }

    func nestedUnkeyedContainer(forKey key: Key) throws(any Error) -> any UnkeyedDecodingContainer { try superDecoder(forKey: key).unkeyedContainer() }
}

private struct EmptyArguments<Key: CodingKey>: Decoder, KeyedDecodingAdapter, SingleValueDecodingContainer {
    let base: KeyedDecodingContainer<Envelope.Key>
    let userInfo: [CodingUserInfoKey: Any]
    let isNull: Bool

    var codingPath: [any CodingKey] { base.codingPath + [Envelope.Key.params] }
    var allKeys: [Key] { [] }

    func contains(_: Key) -> Bool { false }

    func prepareKey(_ key: Key) throws(DecodingError) -> Envelope.Key { throw .keyNotFound(key, .init(codingPath: codingPath, debugDescription: "Missing parameter \(key.stringValue)")) }

    func superDecoder() -> any Decoder { self }

    func container<Nested: CodingKey>(keyedBy _: Nested.Type) -> KeyedDecodingContainer<Nested> { KeyedDecodingContainer(EmptyArguments<Nested>(base: base, userInfo: userInfo, isNull: isNull)) }

    func unkeyedContainer() throws(DecodingError) -> any UnkeyedDecodingContainer { throw mismatch([Any].self) }
    func singleValueContainer() -> any SingleValueDecodingContainer { self }
    func decodeNil() -> Bool { isNull }
    func decode(_ type: Int128.Type) throws(DecodingError) -> Int128 { throw mismatch(type) }
    func decode(_ type: UInt128.Type) throws(DecodingError) -> UInt128 { throw mismatch(type) }
    func decode<Value: Decodable>(_ type: Value.Type) throws(any Error) -> Value {
        try DecodingError.require(!Envelope.isScalar(type), mismatch(type))
        return try type.init(from: self)
    }

    private func mismatch(_ type: Any.Type) -> DecodingError { .typeMismatch(type, .init(codingPath: codingPath, debugDescription: "Cannot decode \(type) from empty parameters")) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Envelope {
    func incoming(_ method: String, _ read: (String, Self) throws(any Error) -> Incoming) -> Result<Incoming, JSONRPCError> {
        Result { () throws(any Error) in
            try JSONRPCError.require(!method.utf8.starts(with: "rpc.".utf8), .methodNotFound(method))
            try dialect.rules.requireArguments(in: fields)
            return try read(method, self)
        }.mapError { error in
            switch JSONRPCError(error) {
            case .refused(let object): .refused(object)
            case .decoding(let failure), .malformed(_, let failure): .malformed(method: method, failure)
            default: .malformed(method: method, .dataCorrupted(.init(codingPath: fields.codingPath + [Key.params], debugDescription: "Invalid parameters", underlyingError: error)))
            }
        }
    }

    func request<Request: Decodable>(_ type: Request.Type = Request.self, method: String) throws(any Error) -> Request {
        let decoder = try MethodDecoder(method, in: self)
        do { return try type.init(from: decoder) } catch where decoder.isRecognized == false && dialect.failures != .causes && !(error is JSONRPCError) { throw JSONRPCError.methodNotFound(method) }
    }
}
