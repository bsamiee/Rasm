internal import Concurrency
internal import Darwin
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import ServiceLifecycle

// --- [TYPES] ---------------------------------------------------------------------------

public struct Server: Service {
    @DefaultedCodable @MemberwiseInit(.public) public struct Configuration: Equatable, Sendable {
        public var timeout: Duration = .seconds(60)
        public var inputEndGrace: Duration = .seconds(10)
        public var maxMessageBytes: Int = 64 << 20
        public var maxConcurrentCalls: Int = 256
        public var maxConnections: Int = 128
        public var backlog: Int32 = SOMAXCONN
    }

    public struct Response: Sendable {
        private struct Position: CodingKey {
            let intValue: Int?
            let stringValue: String

            init(intValue: Int) { (self.intValue, stringValue) = (intValue, "Index \(intValue)") }
            init?(stringValue _: String) { nil }
        }

        private enum Values: Encodable, Sendable {
            case chunk([any Encodable & Sendable])
            case element(Position, any Encodable & Sendable)

            func encode(to encoder: any Encoder) throws(any Error) {
                switch self {
                case .element(let key, let value):
                    var fields = encoder.container(keyedBy: Position.self)
                    try fields.encode(value, forKey: key)
                case .chunk(let values):
                    var list = encoder.unkeyedContainer()
                    try values.forEach { value in
                        try Task.checkCancellation()
                        try list.encode(value)
                    }
                }
            }
        }

        let encoded: @Sendable (Envelope.ID?, Peer) async throws(any Error) -> Data?

        public static func value(_ value: (any Encodable & Sendable)?) -> Self {
            let payload: any Encodable & Sendable = value ?? JSONValue.null
            return Self { id, peer in try id.map { try peer.wire.result($0, payload) } }
        }

        public static func stream(_ values: some AsyncSequence<some Encodable & Sendable, some Error> & Sendable) -> Self { stream(batches: values.map { value in [value] }) }

        public static func stream(batches: some AsyncSequence<[any Encodable & Sendable], some Error> & Sendable) -> Self {
            Self { id, peer in
                try Task.checkCancellation()
                let chunks = batches.filter { batch throws(any Error) in
                    try Task.checkCancellation()
                    return !batch.isEmpty
                }
                switch id {
                case nil where peer.wire.dialect.rules == .effect:
                    try await chunks.forEach { _ in }
                    return nil
                case nil: return nil
                case let id? where peer.wire.dialect.acknowledge == nil: return try await whole(chunks, for: id, over: peer.wire)
                case let id?: return try await peer.update({ $0.beginStream(id) }) ? acknowledged(chunks, for: id, on: peer) : nil
                }
            }
        }
    }

    private let serve: @Sendable () async throws(JSONRPCError) -> Void

    public init<Request: Decodable & Sendable, Failure: Error>(
        on transport: Transport, dialect: Dialect = .effect, configuration: Configuration = Configuration(), clock: any Clock<Duration> = SuspendingClock(),
        userInfo: [CodingUserInfoKey: any Sendable] = [:], onReady: @escaping @Sendable () -> Void = {}, onDrop: @escaping @Sendable (JSONRPCError) -> Void = { _ in },
        _ perform: @escaping @Sendable (Request) async throws(Failure) -> Response
    ) {
        self.init(on: transport, dialect: dialect, configuration: configuration, clock: clock, userInfo: userInfo, onReady: onReady, onDrop: onDrop) { method, envelope in
            let request = try envelope.request(Request.self, method: method)
            return Incoming { try await perform(request) }
        }
    }

    init(
        on transport: Transport, dialect: Dialect, configuration: Configuration, clock: any Clock<Duration>, userInfo: [CodingUserInfoKey: any Sendable], onReady: @escaping @Sendable () -> Void,
        onDrop: @escaping @Sendable (JSONRPCError) -> Void, accepting: @escaping @Sendable (String, Envelope) throws(any Error) -> Incoming
    ) {
        let wire = Wire(
            dialect: dialect, maxMessageBytes: configuration.maxMessageBytes, maxConcurrentCalls: configuration.maxConcurrentCalls, timeout: configuration.timeout, clock: clock, userInfo: userInfo)
        let connect = { @Sendable (onOpen: @escaping @Sendable () -> Void) in Peer(over: wire, grace: configuration.inputEndGrace, onDrop: onDrop, onOpen: onOpen, accepting) }
        serve = { () async throws(JSONRPCError) in
            try JSONRPCError.checkCancellation()
            switch transport.socket {
            case let socket?: try await SocketListener(at: socket, configuration: configuration, onDrop: onDrop) { connect {} }.serve(onReady: onReady)
            case nil: try await transport.open(connect(onReady))
            }
        }
    }

    public func run() async throws(JSONRPCError) {
        let failure: JSONRPCError? = await cancelWhenGracefulShutdown {
            switch await JSONRPCError.failure(of: serve) {
            case .cancelled? where Task.isCancelled: nil
            case let error: error
            }
        }
        try failure?.raise()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Server.Response {
    private static func whole(_ chunks: some AsyncSequence<[any Encodable & Sendable], any Error> & Sendable, for id: Envelope.ID, over wire: Wire) async throws(any Error) -> Data {
        var message = try wire.response(Message<Never>(jsonrpc: wire.dialect.version, id: id)).dropLast()
        let result = try wire.response(Message(jsonrpc: nil, result: [Never]()))
        let closing = result.suffix(2)
        let opening = result.dropLast(closing.count)
        message.append(UInt8(ascii: ","))
        message.append(opening.dropFirst())
        let limit = wire.maxMessageBytes - closing.count
        let overflow = JSONRPCError.overflow(limit: wire.maxMessageBytes)
        try JSONRPCError.require(message.count <= limit, overflow)
        let prefix = opening.count + "\"\":".utf8.count
        var index = 0
        func append(_ value: any Encodable & Sendable) throws(any Error) {
            try Task.checkCancellation()
            let separator = (index == 0 ? "" : ",").utf8
            let remaining = limit - message.count - separator.count
            try JSONRPCError.require(remaining > 0, overflow)
            let key = Position(intValue: index)
            let element = Message(jsonrpc: nil, result: Values.element(key, value))
            let encoded = try Result { () throws(any Error) in try wire.encoder.encode(element) }.mapError { Defect(error: JSONRPCError($0)) }.get()
            let bytes = encoded.dropFirst(prefix + key.stringValue.utf8.count).dropLast(closing.count)
            try JSONRPCError.require(bytes.count <= remaining, overflow)
            message.append(contentsOf: separator)
            message.append(bytes)
            index += 1
        }
        try await chunks.forEach { chunk in try chunk.forEach(append) }
        try Task.checkCancellation()
        message.append(closing)
        return message
    }

    private static func acknowledged(_ chunks: some AsyncSequence<[any Encodable & Sendable], any Error> & Sendable, for id: Envelope.ID, on peer: Peer) async throws(any Error) -> Data {
        try await chunks.forEach { chunk in
            let (message, acknowledgement) = (try peer.wire.result(id, Values.chunk(chunk), isChunk: true), Deferred<Void, Never>())
            try Task.checkCancellation()
            peer.update { $0.stream(message, acknowledgement, for: id) }
            try await acknowledgement.value()
        }
        try Task.checkCancellation()
        return try peer.wire.result(id, JSONValue.null)
    }
}
