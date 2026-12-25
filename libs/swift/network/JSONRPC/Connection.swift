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
        var calls: [JSONValue: Reader] = [:]
        var listeners: [String: [UUID: Reader]] = [:]
        var answering: [JSONValue: Deferred<Void, Never>] = [:]
    }

    private let transport: Transport
    private let dialect: Dialect
    private let options: Options
    private let wire: Wire
    private let failure: @Sendable (JSONRPCError) -> Failure
    private let state = Mutex(State())
    private let opened = Deferred<Peer, JSONRPCError>()
    private let closing = Deferred<Void, JSONRPCError>()
    private let ended = Deferred<Void, JSONRPCError>()
    private let abandoned: (stream: AsyncStream<JSONValue>, continuation: AsyncStream<JSONValue>.Continuation)
    private let encoder = JSONEncoder.wire
    private let decoder = JSONDecoder.wire

    public init(to transport: Transport, dialect: Dialect = .effect, options: Options = Options(), failure: @escaping @Sendable (JSONRPCError) -> Failure) {
        (self.transport, self.dialect, self.options, self.failure) = (transport, dialect, options, failure)
        wire = Wire(framing: dialect.framing, maxMessageBytes: options.maxMessageBytes, timeout: options.timeout, clock: options.clock)
        abandoned = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(options.maxConcurrentCalls))
    }

    public var isClosed: Bool { ended.isResolved }

    public var processIdentifier: ProcessIdentifier? { get async throws(Failure) { try await converting { () async throws(JSONRPCError) in try await opened.value().processIdentifier } } }

    // --- [LIFECYCLE]

    public func run() async throws(Failure) {
        try await converting { () throws(JSONRPCError) in try start() }
        let exchanged = await withGracefulShutdownHandler {
            await Result { () async throws(JSONRPCError) in
                try await transport.withPeer(wire) { peer async throws(JSONRPCError) in
                    self.opened.resolve(peer)
                    try await Task.race({ () async throws(JSONRPCError) in try await self.serve(peer) }, against: self.closing.outcome)
                }
            }
        } onGracefulShutdown: {
            self.close()
        }
        switch (Task.isCancelled, exchanged) {
        case (true, _): finish(.cancelled)
        case (false, .success): finish(.closed)
        case (false, .failure(let failure)): finish(failure)
        }
        switch state.withLock({ held in held.ending }) {
        case nil, .closed, .cancelled: ()
        case let ending?: throw failure(ending)
        }
    }

    public func close() { finish(.closed) }

    private func start() throws(JSONRPCError) {
        try state.withLock { held throws(JSONRPCError) in
            switch exchange(&held.hasStarted, with: true) {
            case false: ()
            case true: throw held.ending ?? .alreadyRunning
            }
        }
    }

    private func finish(_ proposed: JSONRPCError) {
        let held = state.withLock { held in exchange(&held, with: State(hasStarted: held.hasStarted, ending: held.ending ?? proposed)) }
        let ending = held.ending ?? proposed
        opened.resolve(with: .failure(ending))
        closing.resolve(with: ending.is(\.closed) ? .success(()) : .failure(ending))
        ended.resolve(with: .failure(ending))
        abandoned.continuation.finish()
        (Array(held.calls.values) + held.listeners.values.flatMap(\.values)).forEach { reader in reader.end(ending) }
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
            return try await calling(id, reader) { () async throws(JSONRPCError) in
                try await wire.expiring(after: limit ?? options.timeout) { () async throws(JSONRPCError) in
                    try await self.send(Message.call(id: id, method: method.name, params: params))
                    return try await reply.value()
                }
            }
        }
    }

    public func stream<Params: Encodable & Sendable, Item: Decodable & Sendable, Value>(
        _ method: RemoteMethod<Params, Item>, _ params: Params? = nil, idleLimit: Duration? = .seconds(60), _ consume: (ResponseStream<Item, Failure>) async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let id = JSONValue.string(UUID().uuidString)
        let (chunks, arrival) = ThrowingStream<[Item], JSONRPCError>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let hasUnacknowledged = Mutex(false)
        let consumed = try await converting { () async throws(JSONRPCError) in
            try await calling(id, Reader(receive: { envelope in Self.receive(envelope, into: arrival) }, end: { ending in arrival.finish(throwing: ending) })) { () async throws(JSONRPCError) in
                try await wire.expiring(after: options.timeout) { () async throws(JSONRPCError) in try await self.send(Message.call(id: id, method: method.name, params: params)) }
                return await Result { () async throws(Failure) in
                    try await consume(
                        ResponseStream { () async throws(Failure) in
                            try await self.converting { () async throws(JSONRPCError) in
                                try await self.send(hasUnacknowledged.withLock { held in exchange(&held, with: true) } ? self.dialect.message(self.dialect.acknowledge, about: id) : nil)
                                return try await Self.next(of: chunks, within: idleLimit, on: self.wire)
                            }
                        })
                }
            }
        }
        return try consumed.get()
    }

    private static func next<Item: Sendable>(of chunks: ThrowingStream<[Item], JSONRPCError>, within limit: Duration?, on wire: Wire) async throws(JSONRPCError) -> [Item]? {
        let pull = { @Sendable () async throws(JSONRPCError) -> [Item]? in
            var iterator = chunks.makeAsyncIterator()
            let chunk = try await iterator.next(isolation: nil)
            try JSONRPCError.checkCancellation()
            return chunk
        }
        return switch limit {
        case let limit?: try await wire.expiring(after: limit, pull)
        case nil: try await pull()
        }
    }

    private static func receive<Item: Decodable>(_ envelope: Envelope, into arrival: ThrowingStream<[Item], JSONRPCError>.Continuation) {
        do throws(JSONRPCError) {
            switch envelope.kind {
            case .result(_, let isChunk):
                switch (try envelope.value([Item]?.self, at: .result).map { items in arrival.yield(items) }, isChunk) {
                case (.dropped?, _): throw .unexpected(envelope.frame)
                case (_, false): arrival.finish()
                case (_, true): ()
                }
            case .failure: throw try envelope.failure()
            case .call: throw .unexpected(envelope.frame)
            }
        } catch { arrival.finish(throwing: error) }
    }

    private func calling<Value>(_ id: JSONValue, _ reader: Reader, _ body: () async throws(JSONRPCError) -> Value) async throws(JSONRPCError) -> Value {
        try state.withLock { held throws(JSONRPCError) in
            switch held.ending {
            case let ending?: throw ending
            case nil: held.calls[id] = reader
            }
        }
        defer { abandon(id) }
        return try await body()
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
            try await wire.expiring(after: options.timeout) { () async throws(JSONRPCError) in try await self.send(Message.call(id: nil, method: method.name, params: params)) }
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
        let ending = state.withLock { held in
            held.listeners[method.name, default: [:]][id] = held.ending == nil ? reader : nil
            return held.ending
        }
        continuation.onTermination = { [weak self] _ in self?.state.withLock { held in held.listeners[method.name]?[id] = nil } }
        ending.map(reader.end)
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
                    await self.abandoned.stream.forEach { id in _ = await Result { () async throws(JSONRPCError) in try await self.send(self.dialect.message(self.dialect.cancel, about: id)) } }
                }
                return await Result { () async throws(JSONRPCError) in
                    try await JSONRPCError.catching {
                        try await peer.messages.forEach { message in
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
        let readers = state.withLock { held -> [Reader] in
            switch envelope.kind {
            case .call(_?, _), .failure(nil): []
            case .call(nil, let method): Array((held.listeners[method] ?? [:]).values)
            case .result(let id, isChunk: true): [held.calls[id]].compactMap(\.self)
            case .result(let id, isChunk: false), .failure(let id?): [held.calls.removeValue(forKey: id)].compactMap(\.self)
            }
        }
        readers.forEach { reader in reader.receive(envelope) }
        switch envelope.kind {
        case .call(let id?, let method): return Call(id: id, method: method, params: try JSONRPCError.catching { try envelope.fields.decodeIfPresent(JSONValue.self, forKey: .params) })
        case .call(nil, dialect.cancel):
            let target = try JSONRPCError.catching { try dialect.target(of: envelope) }
            target.flatMap { id in state.withLock { held in held.answering[id] } }?.resolve()
            return nil
        case .failure(nil), .failure(.null): throw try envelope.failure()
        case .call, .result, .failure: return nil
        }
    }

    private func admit(_ call: Call) throws(JSONRPCError) -> Deferred<Void, Never>? {
        try state.withLock { held throws(JSONRPCError) in
            switch (held.answering[call.id], held.answering.count) {
            case (.some, _): return nil
            case (nil, ..<options.maxConcurrentCalls):
                let stop = Deferred<Void, Never>()
                held.answering[call.id] = stop
                return stop
            case (nil, _): throw .atCapacity
            }
        }
    }

    private func answer(_ call: Call, until stop: Deferred<Void, Never>) async {
        let answer = await Task.race(
            { await Result { () async throws(any Error) in try await self.options.handler(call.method, call.params) } },
            against: { await stop.outcome().map { _ in .success(.failure(CancellationError())) } })
        await reply(to: call, answer) { self.state.withLock { held in held.answering[call.id] = nil } }
    }

    private func reply(to call: Call, _ answer: Result<JSONValue, any Error>, whenTaken: @escaping @Sendable () -> Void) async {
        let message: Message<JSONValue>? =
            switch answer {
            case .success(let value): .result(id: call.id, value: value)
            case .failure(let error): Fault(error, in: dialect).map { fault in .failure(id: call.id, error: fault) }
            }
        _ = await Result { () async throws(JSONRPCError) in try await send(message, whenTaken: whenTaken) }
    }

    // --- [SENDING]

    private func send(_ message: Message<some Encodable & Sendable>?, whenTaken: @escaping @Sendable () -> Void = {}) async throws(JSONRPCError) {
        switch try JSONRPCError.catching({ try message.map { message in try encoder.encode(message) } }) {
        case let message?:
            try await opened.value().outgoing.send((message, whenTaken))
            try JSONRPCError.checkCancellation()
            try state.withLock({ held in held.ending }).map { ending throws(JSONRPCError) in throw ending }
        case nil: whenTaken()
        }
    }

    private func converting<Value>(_ body: () async throws(JSONRPCError) -> Value) async throws(Failure) -> Value { do throws(JSONRPCError) { return try await body() } catch { throw failure(error) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Connection where Failure == JSONRPCError {
    public convenience init(to transport: Transport, dialect: Dialect = .effect, options: Options = Options()) { self.init(to: transport, dialect: dialect, options: options) { failure in failure } }
}
