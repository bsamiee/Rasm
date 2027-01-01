public import Concurrency
public import Encoding
internal import MemberwiseInit
public import ServiceLifecycle
public import Subprocess

// --- [TYPES] ---------------------------------------------------------------------------

public final class Connection<Failure: Error>: Service {
    @MemberwiseInit(.public) public struct Options: Sendable {
        public var timeout: Duration = Server.Configuration().timeout
        public var maxMessageBytes: Int = Server.Configuration().maxMessageBytes
        public var maxConcurrentCalls: Int = Server.Configuration().maxConcurrentCalls
        public var clock: any Clock<Duration> = SuspendingClock()
        public var userInfo: [CodingUserInfoKey: any Sendable] = [:]
        public var handler: @Sendable (_ method: String, _ params: JSONValue?) async throws(any Error) -> JSONValue = { method, _ throws(any Error) in throw JSONRPCError.methodNotFound(method) }
    }

    private let transport: Transport
    private let peer: Peer
    private let failure: @Sendable (JSONRPCError) -> Failure

    public init(to transport: Transport, dialect: Dialect = .effect, options: Options = Options(), failure: @escaping @Sendable (JSONRPCError) -> Failure) {
        (self.transport, self.failure) = (transport, failure)
        let wire = Wire(
            dialect: dialect, maxMessageBytes: options.maxMessageBytes, maxConcurrentCalls: options.maxConcurrentCalls, timeout: options.timeout, clock: options.clock, userInfo: options.userInfo)
        peer = Peer(over: wire, grace: options.timeout) { [handler = options.handler] method, envelope throws(any Error) in
            let params = try envelope.fields.stated(JSONValue.self, at: .params)
            return Incoming { try await .value(handler(method, params)) }
        }
    }

    deinit { close() }

    public var isClosed: Bool { peer.input >= .ended }
    public var processIdentifier: ProcessIdentifier? { get async throws(Failure) { try await Result(catching: peer.opened.value).mapError(failure).get() } }

    // --- [LIFECYCLE] -------------------------------------------------------------------

    public func run() async throws(Failure) {
        try start()
        try await serve().get()
    }

    public func run<Value: Sendable>(_ use: @escaping @Sendable (Connection) async throws(Failure) -> Value) async throws(Failure) -> Value {
        try start()
        let finished = Deferred<Void, Failure>()
        return try await Task.race(
            { [self] () async throws(Failure) in
                let result = await Result { () async throws(Failure) in
                    try checkCancellation()
                    return try await use(self)
                }
                peer.close(ending: Task.isCancelled ? .cancelled : .closed)
                let value = try result.get()
                try await finished.wait().get()
                try checkCancellation()
                return value
            },
            against: { [self] in
                let result = await serve()
                finished.resolve(with: result)
                return result.failure.map(Result.failure)
            })
    }

    public func close() { peer.close(ending: .closed) }

    private func start() throws(Failure) { do throws(JSONRPCError) { try peer.update { held throws(JSONRPCError) in try held.start() } } catch { throw failure(error) } }

    private func serve() async -> Result<Void, Failure> {
        let ending = await withGracefulShutdownHandler {
            await JSONRPCError.failure { () async throws(JSONRPCError) in
                try JSONRPCError.checkCancellation()
                try await transport.open(peer)
            }
        } onGracefulShutdown: { [self] in
            close()
        }
        peer.close(ending: ending ?? .closed)
        return switch ending {
        case .cancelled? where Task.isCancelled: .success(())
        case let error?: .failure(failure(error))
        case nil: .success(())
        }
    }

    private func checkCancellation() throws(Failure) { try Failure.require(!Task.isCancelled, failure(.cancelled)) }

    private func send<Params: Encodable & Sendable, Value: Sendable>(
        _ request: Request?, _ method: String, _ params: Params?, within limit: Duration? = nil, then receive: @escaping @Sendable () async throws(JSONRPCError) -> Value = {}
    ) async throws(Failure) -> Value {
        do throws(JSONRPCError) {
            return try await peer.wire.clock.expiring(after: limit ?? peer.wire.timeout) { [peer] () async throws(JSONRPCError) in
                try await peer.send(request, method, params)
                return try await receive()
            }
        } catch { throw failure(error) }
    }

    // --- [REQUESTS] --------------------------------------------------------------------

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
        return try await send(request, method.name, params, within: limit, then: reply.value)
    }

    public func stream<Params: Encodable & Sendable, Item: Decodable & Sendable, Value>(
        _ method: RemoteMethod<Params, Item>, _ params: Params? = nil, _ consume: (ThrowingStream<[Item], Failure>) async throws(Failure) -> Value
    ) async throws(Failure) -> Value { try await stream(method, params, idleLimit: peer.wire.timeout, consume) }

    public func stream<Params: Encodable & Sendable, Item: Decodable & Sendable, Value>(
        _ method: RemoteMethod<Params, Item>, _ params: Params? = nil, idleLimit: Duration?, _ consume: (ThrowingStream<[Item], Failure>) async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let responses = Responses<Item>(on: peer)
        defer { responses.abandon() }
        try await send(responses.request, method.name, params)
        return try await withTaskCancellationHandler { () async throws(Failure) in
            try checkCancellation()
            let value = try await consume(
                ThrowingStream(pulling: { [weak responses, failure] in await Result { () async throws(JSONRPCError) in try await responses?.next(within: idleLimit) }.mapError(failure) }))
            try checkCancellation()
            return value
        } onCancel: {
            responses.abandon(throwing: .cancelled)
        }
    }

    // --- [NOTIFICATIONS] ---------------------------------------------------------------

    public func notify<Params: Encodable & Sendable>(_ method: RemoteMethod<Params, Never>, _ params: Params? = nil) async throws(Failure) { try await send(nil, method.name, params) }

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
        continuation.onTermination = { [weak peer, id = listener.id] _ in peer?.update { $0.removeListener(id, from: method.name) } }
        do throws(JSONRPCError) { try peer.update { held throws(JSONRPCError) in try held.listen(to: method.name, listener) } } catch { listener.end(error) }
        return stream
    }
}

extension Connection where Failure == JSONRPCError {
    public convenience init(to transport: Transport, dialect: Dialect = .effect, options: Options = Options()) { self.init(to: transport, dialect: dialect, options: options) { failure in failure } }
}
