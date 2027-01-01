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
        private struct Values: Encodable, Sendable {
            let values: [any Encodable & Sendable]

            func encode(to encoder: any Encoder) throws(any Error) {
                var list = encoder.unkeyedContainer()
                try values.forEach { value in try list.encode(value) }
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
                let chunks = batches.compactMap { batch throws(any Error) -> Values? in
                    try Task.checkCancellation()
                    return batch.isEmpty ? nil : Values(values: batch)
                }
                switch id {
                case nil where peer.wire.dialect.rules == .effect:
                    try await chunks.forEach { _ in try Task.checkCancellation() }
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
        onReady: @escaping @Sendable () -> Void = {}, onDrop: @escaping @Sendable (JSONRPCError) -> Void = { _ in }, _ perform: @escaping @Sendable (Request) async throws(Failure) -> Response
    ) {
        let wire = Wire(dialect: dialect, maxMessageBytes: configuration.maxMessageBytes, maxConcurrentCalls: configuration.maxConcurrentCalls, timeout: configuration.timeout, clock: clock)
        let connect = { @Sendable (onOpen: @escaping @Sendable () -> Void) in
            Peer(over: wire, grace: configuration.inputEndGrace, onDrop: onDrop, onOpen: onOpen) { method, envelope throws(any Error) in
                let request = try envelope.request(Request.self, method: method)
                return Incoming { try await perform(request) }
            }
        }
        serve = { () async throws(JSONRPCError) in
            switch transport.socket {
            case let url?: try await SocketListener(at: url, configuration: configuration, onDrop: onDrop) { connect {} }.serve(onReady: onReady)
            case nil: try await transport.open(connect(onReady))
            }
        }
    }

    public func run() async throws(JSONRPCError) {
        try await cancelWhenGracefulShutdown { await Result { () async throws(JSONRPCError) in do throws(JSONRPCError) { try await serve() } catch .cancelled where Task.isCancelled {} } }.get()
    }
}

extension Server.Response {
    private static func whole(_ chunks: some AsyncSequence<Values, any Error> & Sendable, for id: Envelope.ID, over wire: Wire) async throws(any Error) -> Data {
        var remaining = try wire.maxMessageBytes - wire.result(id, Values(values: [])).count
        var values: [any Encodable & Sendable] = []
        try await chunks.forEach { chunk in
            try Task.checkCancellation()
            remaining -= try wire.response(chunk).count - (values.isEmpty ? 2 : 1)
            try JSONRPCError.require(remaining >= 0, .overflow(limit: wire.maxMessageBytes))
            values += chunk.values
        }
        return try wire.result(id, Values(values: values))
    }

    private static func acknowledged(_ chunks: some AsyncSequence<Values, any Error> & Sendable, for id: Envelope.ID, on peer: Peer) async throws(any Error) -> Data {
        try await chunks.forEach { chunk in
            let (message, acknowledgement) = (try peer.wire.result(id, chunk, isChunk: true), Deferred<Void, Never>())
            peer.update { $0.stream(message, acknowledgement, for: id) }
            try await acknowledgement.value()
        }
        return try peer.wire.result(id, JSONValue.null)
    }
}
