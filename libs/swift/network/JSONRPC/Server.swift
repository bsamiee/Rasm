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
        fileprivate enum Body: Sendable {
            case value(any Encodable & Sendable)
            case chunks(any AsyncSequence<Values, any Error> & Sendable)
        }

        fileprivate struct Values: Encodable, Sendable {
            let values: [any Encodable & Sendable]

            func encode(to encoder: any Encoder) throws(any Error) {
                var list = encoder.unkeyedContainer()
                try values.forEach { value in try list.encode(value) }
            }
        }

        fileprivate let body: Body

        public static func value(_ value: (any Encodable & Sendable)?) -> Self { Self(body: .value(value ?? JSONValue.null)) }

        public static func stream(_ values: some AsyncSequence<some Encodable & Sendable, some Error> & Sendable) -> Self { stream(batches: values.map { value in [value] }) }

        public static func stream(batches: some AsyncSequence<[any Encodable & Sendable], some Error> & Sendable) -> Self {
            Self(
                body: .chunks(
                    batches.compactMap { batch throws(any Error) in
                        try Task.checkCancellation()
                        return batch.isEmpty ? nil : Values(values: batch)
                    }))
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
                return Incoming { peer, id throws(any Error) in try await perform(request).encoded(for: id, on: peer) }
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
        try await cancelWhenGracefulShutdown {
            await Result { () async throws(JSONRPCError) in
                do throws(JSONRPCError) { try await serve() } catch .cancelled where Task.isCancelled {}
            }
        }.get()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Server.Response {
    fileprivate func encoded(for id: Envelope.ID?, on peer: Peer) async throws(any Error) -> Data? {
        switch (id, body) {
        case (nil, .chunks(let chunks)) where peer.wire.dialect.rules == .effect:
            try await chunks.forEach { _ in try Task.checkCancellation() }
            return nil
        case (nil, _): return nil
        case (let id?, .value(let value)): return try peer.wire.result(id, value)
        case (let id?, .chunks(let chunks)) where peer.wire.dialect.acknowledge == nil: return try await Self.whole(chunks, for: id, over: peer.wire)
        case (let id?, .chunks(let chunks)): return try await peer.update({ $0.beginStream(id) }) ? Self.acknowledged(chunks, for: id, on: peer) : nil
        }
    }

    private static func acknowledged(_ chunks: some AsyncSequence<Values, any Error> & Sendable, for id: Envelope.ID, on peer: Peer) async throws(any Error) -> Data {
        try await chunks.forEach { chunk in
            let (message, acknowledgement) = (try peer.wire.result(id, chunk, isChunk: true), Deferred<Void, Never>())
            peer.update { $0.stream(message, acknowledgement, for: id) }
            try await acknowledgement.value()
        }
        return try peer.wire.result(id, JSONValue.null)
    }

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
}
