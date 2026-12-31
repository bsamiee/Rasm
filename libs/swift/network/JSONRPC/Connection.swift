public import Concurrency
public import Encoding
internal import MemberwiseInit
public import ServiceLifecycle
public import Subprocess

// --- [TYPES] ---------------------------------------------------------------------------

public final class Connection<Failure: Error>: Service {
    @MemberwiseInit(.public) public struct Options: Sendable {
        public var timeout: Duration = .seconds(60)
        public var maxMessageBytes: Int = 64 << 20
        public var maxConcurrentCalls: Int = 256
        public var clock: any Clock<Duration> = SuspendingClock()
        public var handler: @Sendable (_ method: String, _ params: JSONValue?) async throws(any Error) -> JSONValue = { method, _ throws(any Error) in throw JSONRPCError.methodNotFound(method) }
    }

    private let transport: Transport
    private let peer: Peer
    private let failure: @Sendable (JSONRPCError) -> Failure

    public init(to transport: Transport, dialect: Dialect = .effect, options: Options = Options(), failure: @escaping @Sendable (JSONRPCError) -> Failure) {
        (self.transport, self.failure) = (transport, failure)
        let wire = Wire(dialect: dialect, maxMessageBytes: options.maxMessageBytes, maxConcurrentCalls: options.maxConcurrentCalls, timeout: options.timeout, clock: options.clock)
        peer = Peer(over: wire, grace: options.timeout) { [handler = options.handler] method, envelope throws(any Error) in
            let params = try envelope.fields.stated(JSONValue.self, at: .params)
            return Incoming { peer, id throws(any Error) in
                let output = try await handler(method, params)
                return try id.map { id throws(any Error) in try peer.wire.result(id, output) }
            }
        }
    }

    public var isClosed: Bool { peer.update { $0.input >= .ended } }

    public var processIdentifier: ProcessIdentifier? { get async throws(Failure) { try await Result(catching: peer.opened.value).mapError(failure).get() } }

    // --- [LIFECYCLE]

    public func run() async throws(Failure) {
        try converting { () throws(JSONRPCError) in try peer.update { held throws(JSONRPCError) in try held.start() } }
        let exchanged = await withGracefulShutdownHandler {
            await Result { () async throws(JSONRPCError) in try await transport.open(peer) }
        } onGracefulShutdown: { [self] in
            close()
        }
        switch exchanged {
        case .success: close()
        case .failure(.cancelled) where Task.isCancelled: peer.close(ending: .cancelled)
        case .failure(let error):
            peer.close(ending: error)
            throw failure(error)
        }
    }

    public func close() { peer.close(ending: .closed) }

    private func converting<Value>(_ body: () throws(JSONRPCError) -> Value) throws(Failure) -> Value { try Result(catching: body).mapError(failure).get() }

    private func expiring<Value: Sendable>(after limit: Duration? = nil, _ body: @escaping @Sendable () async throws(JSONRPCError) -> Value) async throws(Failure) -> Value {
        do throws(JSONRPCError) { return try await peer.wire.clock.expiring(after: limit ?? peer.wire.timeout, body) } catch { throw failure(error) }
    }

    // --- [REQUESTS]

    @discardableResult public func request<Params: Encodable & Sendable, Output: Decodable & Sendable>(
        _ method: RemoteMethod<Params, Output>, _ params: Params? = nil, within limit: Duration? = nil
    ) async throws(Failure) -> Output {
        let reply = Deferred<Output, JSONRPCError>()
        let request = Request(
            receive: { envelope, _ throws(JSONRPCError) in
                try JSONRPCError.require(envelope.frame != .chunk, .unexpected(.chunk))
                reply.resolve(try envelope.result())
            }, finish: { ending in reply.resolve(with: .failure(ending)) })
        defer { peer.update { $0.abandon(request.id) } }
        return try await expiring(after: limit) { [peer] () async throws(JSONRPCError) in
            try peer.send(request, method.name, params)
            return try await reply.value()
        }
    }

    public func stream<Params: Encodable & Sendable, Item: Decodable & Sendable, Value>(
        _ method: RemoteMethod<Params, Item>, _ params: Params? = nil, _ consume: (ThrowingStream<[Item], Failure>) async throws(Failure) -> Value
    ) async throws(Failure) -> Value { try await stream(method, params, idleLimit: peer.wire.timeout, consume) }

    public func stream<Params: Encodable & Sendable, Item: Decodable & Sendable, Value>(
        _ method: RemoteMethod<Params, Item>, _ params: Params? = nil, idleLimit: Duration?, _ consume: (ThrowingStream<[Item], Failure>) async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let responses = Responses<Item>()
        let request = Request(
            receive: { [weak responses] envelope, phase throws(JSONRPCError) in try responses?.receive(envelope, in: phase) }, finish: { [weak responses] ending in responses?.finish(ending) })
        defer {
            responses.finish()
            peer.update { $0.abandon(request.id) }
        }
        try await expiring { [peer] () async throws(JSONRPCError) in
            try peer.send(request, method.name, params)
            try await request.sent.value()
        }
        try converting(JSONRPCError.checkCancellation)
        let value = try await consume(
            ThrowingStream(unfolding: { [weak responses, peer, failure, id = request.id] () async throws(Failure) in
                do throws(JSONRPCError) { return try await responses?.next(within: idleLimit, for: id, on: peer) } catch { throw failure(error) }
            }))
        try converting(JSONRPCError.checkCancellation)
        return value
    }

    // --- [NOTIFICATIONS]

    public func notify<Params: Encodable & Sendable>(_ method: RemoteMethod<Params, Never>, _ params: Params? = nil) async throws(Failure) {
        try await expiring { [peer] () async throws(JSONRPCError) in try await peer.notify(method.name, params) }
    }

    public func subscribe<Params: Decodable & Sendable>(
        to method: RemoteMethod<Params, Never>, bufferingPolicy: AsyncStream<Result<Params, Failure>>.Continuation.BufferingPolicy = .bufferingOldest(1_024)
    ) -> ThrowingStream<Result<Params, Failure>, Failure> {
        let (stream, continuation) = ThrowingStream<Result<Params, Failure>, Failure>.makeStream(bufferingPolicy: bufferingPolicy)
        let listener = Request(
            receive: { [failure] envelope, _ throws(JSONRPCError) in
                switch (continuation.yield(Result { () throws(JSONRPCError) in try envelope.params() }.mapError(failure)), bufferingPolicy) {
                case (.dropped, .bufferingOldest(let limit)) where limit > 0: throw .atCapacity
                default: return
                }
            }, finish: { [failure] ending in continuation.finish(throwing: failure(ending)) })
        do throws(JSONRPCError) { try peer.update { held throws(JSONRPCError) in try held.listen(to: method.name, listener) } } catch { listener.end(error) }
        continuation.onTermination = { [weak peer, id = listener.id] _ in peer?.update { $0.abandon(id) } }
        return stream
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Connection where Failure == JSONRPCError {
    public convenience init(to transport: Transport, dialect: Dialect = .effect, options: Options = Options()) { self.init(to: transport, dialect: dialect, options: options) { failure in failure } }
}
