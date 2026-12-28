internal import AsyncAlgorithms
internal import CasePathsCore
public import Concurrency
public import Encoding
public import Foundation
internal import MemberwiseInit
public import ServiceLifecycle
public import Subprocess
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class Connection<Failure: Error>: Service {
    @MemberwiseInit(.public) public struct Options: Sendable {
        public var timeout: Duration = .seconds(60)
        public var maxMessageBytes: Int = 64 << 20
        public var maxConcurrentCalls: Int = 256
        public var clock: any Clock<Duration> = SuspendingClock()
        public var handler: @Sendable (_ method: String, _ params: JSONValue?) async throws(any Error) -> JSONValue = { method, _ throws(any Error) in throw JSONRPCError.methodNotFound(method) }
    }

    private struct Reader: Sendable {
        let receive: @Sendable (Envelope) -> Void
        let end: @Sendable (JSONRPCError) -> Void
    }

    private struct State {
        var hasStarted = false
        var ending: JSONRPCError?
        var peer: Peer?
        var calls: [JSONValue: Reader] = [:]
        var listeners: [String: [UUID: Reader]] = [:]
        var answering: [JSONValue: Deferred<Void, Never>] = [:]
    }

    private let transport: Transport
    private let options: Options
    private let wire: Wire
    private let failure: @Sendable (JSONRPCError) -> Failure
    private let state = Mutex(State())
    private let opened = Deferred<Peer, JSONRPCError>()
    private let closing = Deferred<Void, JSONRPCError>()
    private let abandoned: (stream: AsyncStream<JSONValue>, continuation: AsyncStream<JSONValue>.Continuation)
    private let decoder = JSONDecoder.wire

    public init(to transport: Transport, dialect: Dialect = .effect, options: Options = Options(), failure: @escaping @Sendable (JSONRPCError) -> Failure) {
        (self.transport, self.options, self.failure) = (transport, options, failure)
        wire = Wire(dialect: dialect, maxMessageBytes: options.maxMessageBytes, timeout: options.timeout, clock: options.clock)
        abandoned = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(options.maxConcurrentCalls))
    }

    public var isClosed: Bool { closing.isResolved }

    public var processIdentifier: ProcessIdentifier? { get async throws(Failure) { try await converting { () async throws(JSONRPCError) in try await opened.value().processIdentifier } } }

    // --- [LIFECYCLE]

    public func run() async throws(Failure) {
        try await converting { () throws(JSONRPCError) in try start() }
        let exchanged = await withGracefulShutdownHandler {
            await Result { () async throws(JSONRPCError) in
                try await transport.withPeer(wire) { peer async throws(JSONRPCError) in
                    try self.open(peer)
                    try await Task.race({ () async throws(JSONRPCError) in try await self.serve(peer) }, against: self.closing.outcome)
                }
            }
        } onGracefulShutdown: {
            self.close()
        }
        let ending: JSONRPCError =
            switch (Task.isCancelled, exchanged) {
            case (true, _): .cancelled
            case (false, .success): .closed
            case (false, .failure(let failure)): failure
            }
        finish(ending)
        switch state.withLock(\.ending) {
        case nil, .closed, .cancelled: ()
        case let ending?: throw failure(ending)
        }
    }

    public func close() { finish(.closed) }

    private func start() throws(JSONRPCError) {
        try state.withLock { held throws(JSONRPCError) in
            held.hasStarted =
                switch (held.ending, held.hasStarted) {
                case (let ending?, _): throw ending
                case (nil, true): throw .alreadyRunning
                case (nil, false): true
                }
        }
    }

    private func finish(_ proposed: JSONRPCError) {
        let held = state.withLock { held in exchange(&held, with: State(hasStarted: held.hasStarted, ending: held.ending ?? proposed)) }
        let ending = held.ending ?? proposed
        opened.resolve(with: .failure(ending))
        closing.resolve(with: ending.is(\.closed) ? .success(()) : .failure(ending))
        held.peer?.outgoing.finish()
        abandoned.continuation.finish()
        held.calls.values.forEach { reader in reader.end(ending) }
        held.listeners.values.lazy.flatMap(\.values).forEach { reader in reader.end(ending) }
    }

    private func open(_ peer: Peer) throws(JSONRPCError) {
        try state.withLock { held throws(JSONRPCError) in
            switch held.ending {
            case let ending?: throw ending
            case nil: held.peer = peer
            }
        }
        opened.resolve(peer)
    }

    // --- [REQUESTS]

    @discardableResult public func request<Params: Encodable & Sendable, Output: Decodable & Sendable>(
        _ method: RemoteMethod<Params, Output>, _ params: Params? = nil, within limit: Duration? = nil
    ) async throws(Failure) -> Output {
        try await converting { () async throws(JSONRPCError) in
            let (id, reply) = (JSONValue.string(UUID().uuidString), Deferred<Output, JSONRPCError>())
            let reader = Reader(
                receive: { envelope in
                    reply.resolve(
                        with: Result { () throws(JSONRPCError) in
                            switch envelope.kind {
                            case .result(_, isChunk: false): try envelope.value(at: .result)
                            case .failure: throw try envelope.failure()
                            case .result, .call: throw .unexpected(envelope.frame)
                            }
                        })
                }, end: { ending in reply.resolve(with: .failure(ending)) })
            defer { abandon(id) }
            return try await wire.clock.expiring(after: limit ?? wire.timeout) { () async throws(JSONRPCError) in
                try await self.call(id, method.name, params, receiving: reader)
                return try await reply.value()
            }
        }
    }

    public func stream<Params: Encodable & Sendable, Item: Decodable & Sendable, Value>(
        _ method: RemoteMethod<Params, Item>, _ params: Params? = nil, _ consume: (ResponseStream<Item, Failure>) async throws(Failure) -> Value
    ) async throws(Failure) -> Value { try await stream(method, params, idleLimit: wire.timeout, consume) }

    public func stream<Params: Encodable & Sendable, Item: Decodable & Sendable, Value>(
        _ method: RemoteMethod<Params, Item>, _ params: Params? = nil, idleLimit: Duration?, _ consume: (ResponseStream<Item, Failure>) async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let id = JSONValue.string(UUID().uuidString)
        let responses = Responses<Item>()
        let acknowledge = { @Sendable [weak self, wire] () async throws(JSONRPCError) -> Void in
            let active = self?.state.withLock { held in held.calls[id] }
            try await self?.send(active.flatMap { _ in wire.dialect.message(wire.dialect.acknowledge, about: id) })
        }
        let stream = ResponseStream<Item, Failure> { [wire, failure] () async throws(Failure) in
            do throws(JSONRPCError) { return try await responses.next(within: idleLimit, on: wire, acknowledge: acknowledge) } catch { throw failure(error) }
        }
        defer {
            responses.finish()
            abandon(id)
        }
        try await converting { () async throws(JSONRPCError) in
            try await wire.clock.expiring(after: wire.timeout) { () async throws(JSONRPCError) in
                try await self.call(id, method.name, params, receiving: Reader(receive: responses.receive, end: responses.end))
            }
        }
        return try await consume(stream)
    }

    private func call<Params: Encodable & Sendable>(_ id: JSONValue, _ method: String, _ params: Params?, receiving reader: Reader) async throws(JSONRPCError) {
        try requireOpen()
        let message = try wire.encoded(Message.call(id: id, method: method, params: params))
        let peer = try await opened.value()
        try JSONRPCError.checkCancellation()
        try state.withLock { held throws(JSONRPCError) in
            switch held.ending {
            case let ending?: throw ending
            case nil: held.calls[id] = reader
            }
        }
        await peer.outgoing.send((message, {}))
        try JSONRPCError.checkCancellation()
    }

    private func abandon(_ id: JSONValue) {
        switch state.withLock({ held in held.calls.removeValue(forKey: id) }) {
        case .some: abandoned.continuation.yield(id)
        case nil: ()
        }
    }

    // --- [NOTIFICATIONS]

    public func notify<Params: Encodable & Sendable>(_ method: RemoteMethod<Params, Never>, _ params: Params? = nil) async throws(Failure) {
        try await converting { () async throws(JSONRPCError) in
            try await wire.clock.expiring(after: wire.timeout) { () async throws(JSONRPCError) in try await self.send(Message.call(id: nil, method: method.name, params: params)) }
        }
    }

    public func subscribe<Params: Decodable & Sendable>(
        to method: RemoteMethod<Params, Never>, bufferingPolicy: AsyncStream<Result<Params, Failure>>.Continuation.BufferingPolicy = .bufferingOldest(1_024)
    ) -> ThrowingStream<Result<Params, Failure>, Failure> {
        let (stream, continuation) = ThrowingStream<Result<Params, Failure>, Failure>.makeStream(bufferingPolicy: bufferingPolicy)
        let (id, failure) = (UUID(), failure)
        let reader = Reader(
            receive: { envelope in
                switch (continuation.yield(Result { () throws(JSONRPCError) in try envelope.params() }.mapError(failure)), bufferingPolicy) {
                case (.dropped, .bufferingOldest): continuation.finish(throwing: failure(.atCapacity))
                default: ()
                }
            }, end: { ending in continuation.finish(throwing: failure(ending)) })
        continuation.onTermination = { [weak self] _ in
            _ = self?.state.withLock { held in
                let removed = held.listeners[method.name]?.removeValue(forKey: id)
                held.listeners[method.name] = held.listeners[method.name].flatMap { $0.isEmpty ? nil : $0 }
                return removed
            }
        }
        _ = state.withLock { held -> JSONRPCError? in
            switch held.ending {
            case let ending?: return ending
            case nil:
                held.listeners[method.name, default: [:]][id] = reader
                return nil
            }
        }.map(reader.end)
        return stream
    }

    // --- [PEER]

    private struct Call: Sendable {
        let id: JSONValue
        let method: String
        let params: JSONValue?
    }

    private func serve(_ peer: Peer) async throws(JSONRPCError) {
        do throws(JSONRPCError) {
            try await withDiscardingTaskGroup { group in
                defer { group.cancelAll() }
                group.addTask {
                    await self.abandoned.stream.forEach { id in
                        _ = await Result { () async throws(JSONRPCError) in try await self.send(self.wire.dialect.message(self.wire.dialect.cancel, about: id)) }
                    }
                }
                return await Result { () async throws(JSONRPCError) in
                    try await JSONRPCError.catching {
                        try await peer.messages.forEach { message in
                            try Task.checkCancellation()
                            switch try decoder.decode(Received<Call?>.self, from: message, configuration: route).output.map({ call in (call, Result { () throws(JSONRPCError) in try admit(call) }) }) {
                            case (let call, .success(let stop?))?: group.addTask { await self.answer(call, until: stop) }
                            case (let call, .failure(let refusal))?: await reply(to: call, .failure(refusal)) {}
                            case (_, .success(nil))?, nil: ()
                            }
                        }
                    }
                }
            }.get()
        } catch where !error.isDisconnection && !error.is(\.cancelled) {
            finish(error)
            throw error
        }
    }

    private func route(_ envelope: Envelope) throws(JSONRPCError) -> Call? {
        switch envelope.kind {
        case .call(let id?, let method): return Call(id: id, method: method, params: try JSONRPCError.catching { try envelope.fields.decodeIfPresent(JSONValue.self, forKey: .params) })
        case .call(nil, let method):
            state.withLock { held in held.listeners[method]?.values }?.forEach { reader in reader.receive(envelope) }
            switch method {
            case wire.dialect.cancel:
                let target = try JSONRPCError.catching { try wire.dialect.target(of: envelope) }
                target.flatMap { id in state.withLock { held in held.answering[id] } }?.resolve()
            default: return nil
            }
        case .failure(nil), .failure(.null): throw try envelope.failure()
        case .result(let id, isChunk: true): state.withLock { held in held.calls[id] }?.receive(envelope)
        case .result(let id, isChunk: false), .failure(let id?): state.withLock { held in held.calls.removeValue(forKey: id) }?.receive(envelope)
        }
        return nil
    }

    private func admit(_ call: Call) throws(JSONRPCError) -> Deferred<Void, Never>? {
        try state.withLock { held throws(JSONRPCError) in
            switch (held.ending, held.answering[call.id], held.answering.count) {
            case (.some, _, _), (_, .some, _): return nil
            case (nil, nil, ..<options.maxConcurrentCalls):
                let stop = Deferred<Void, Never>()
                held.answering[call.id] = stop
                return stop
            case (nil, nil, _): throw .atCapacity
            }
        }
    }

    private func answer(_ call: Call, until stop: Deferred<Void, Never>) async {
        let answer = await Task.race(
            {
                await Result { () async throws(any Error) in
                    try Task.checkCancellation()
                    return try await self.options.handler(call.method, call.params)
                }
            }, against: { await stop.outcome().map { _ in .success(.failure(CancellationError())) } })
        let release = { @Sendable in
            self.state.withLock { held in
                switch held.answering[call.id] === stop {
                case true: held.answering[call.id] = nil
                case false: ()
                }
            }
        }
        defer { release() }
        await reply(to: call, answer, whenTaken: release)
    }

    private func reply(to call: Call, _ answer: Result<JSONValue, any Error>, whenTaken: @escaping @Sendable () -> Void) async {
        let message = Result { () throws(any Error) -> Data? in try wire.result(call.id, answer.get()) }.flatMapError { error in
            Result { () throws(JSONRPCError) in try wire.refusal(call.id, by: error) }
        }
        switch message {
        case .success(let data): _ = await Result { () async throws(JSONRPCError) in try await enqueue(data, whenTaken: whenTaken) }
        case .failure(let error): finish(error)
        }
    }

    // --- [SENDING]

    private func send(_ message: Message<some Encodable & Sendable>?) async throws(JSONRPCError) {
        switch message {
        case nil: return
        case let message?:
            try requireOpen()
            try await enqueue(wire.encoded(message)) {}
            try requireOpen()
        }
    }

    private func enqueue(_ data: Data?, whenTaken: @escaping @Sendable () -> Void) async throws(JSONRPCError) {
        switch data {
        case let message?:
            let peer = try await opened.value()
            try requireOpen()
            await peer.outgoing.send((message, whenTaken))
        case nil: whenTaken()
        }
    }

    private func requireOpen() throws(JSONRPCError) {
        try JSONRPCError.checkCancellation()
        switch state.withLock(\.ending) {
        case let ending?: throw ending
        case nil: return
        }
    }

    private func converting<Value>(_ body: () async throws(JSONRPCError) -> Value) async throws(Failure) -> Value { try await Result(catching: body).mapError(failure).get() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Connection where Failure == JSONRPCError {
    public convenience init(to transport: Transport, dialect: Dialect = .effect, options: Options = Options()) { self.init(to: transport, dialect: dialect, options: options) { failure in failure } }
}
