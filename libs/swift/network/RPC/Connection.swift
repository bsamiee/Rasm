internal import AsyncAlgorithms
internal import CasePathsCore
internal import Clocks
internal import Concurrency
public import Darwin
public import Encoding
public import Foundation
public import Subprocess
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

public final class RPCConnection<Method: RawRepresentable<String> & Hashable & Sendable, Failure: Error>: Sendable {
    // --- [STATE]

    private struct State {
        var calls: [JSONValue: Pending] = [:]
        var listeners: [Method: [UInt64: @Sendable (Result<Data, RPCError>) -> Void]] = [:]
        var nextListenerID: UInt64 = 0
        var writes: [ObjectIdentifier: Outgoing] = [:]
        var closed: RPCError?
    }

    private final class Outgoing: Sendable {
        enum Phase { case queued, writing, finished }

        private let phase = Mutex(Phase.queued)
        private let data: Data
        let receipt = Deferred<Result<Void, RPCError>>()

        init(data: Data) { self.data = data }

        func begin() -> Data? {
            phase.withLock { held in
                switch held {
                case .queued:
                    held = .writing
                    return data
                case .writing, .finished: return nil
                }
            }
        }

        @discardableResult func finish() -> Phase { phase.withLock { held in exchange(&held, with: .finished) } }
    }

    private enum Pending {
        case unary(Deferred<Result<Data, RPCError>>)
        case stream(StreamInbox)

        func finish(_ failure: RPCError) {
            switch self {
            case .unary(let reply): reply.resolve(.failure(failure))
            case .stream(let inbox): inbox.deliver(.failure(failure))
            }
        }
    }

    private static var internalError: JSONRPCError { JSONRPCError(code: -32_603, message: "Internal error") }

    private let outgoing = AsyncChannel<Outgoing>()
    private let timeout: Duration
    private let clock: AnyClock<Duration>
    private let failure: @Sendable (RPCError) -> Failure
    private let state: Mutex<State> = Mutex(State())
    private let closed = Deferred<RPCError>()
    private let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)
    private let decoder = JSONDecoder()

    private init(timeout: Duration, clock: some Clock<Duration>, failure: @escaping @Sendable (RPCError) -> Failure) { (self.timeout, self.clock, self.failure) = (timeout, AnyClock(clock), failure) }

    // --- [LIFECYCLE]

    public static func run<Value, WriteFailure: Error, BodyFailure: Error>(
        reading lines: sending some AsyncSequence<Data, some Error>, writing write: @escaping @Sendable (Data) async throws(WriteFailure) -> Void, timeout: Duration,
        clock: some Clock<Duration> & Sendable = ContinuousClock(), handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(RPCError) -> JSONValue,
        failure: @escaping @Sendable (RPCError) -> Failure, _ body: (RPCConnection) async throws(BodyFailure) -> Value
    ) async throws(BodyFailure) -> Value {
        let connection = RPCConnection(timeout: timeout, clock: clock, failure: failure)
        async let _ = connection.exchangeFrames(lines, write: write, handler: handler)
        defer { connection.finish(RPCError(.closed)) }
        return try await withTaskCancellationHandler { () async throws(BodyFailure) in
            try await body(connection)
        } onCancel: {
            connection.finish(RPCError(.cancelled))
        }
    }

    public static func open<Value: Sendable>(
        to transport: RPCTransport, timeout: Duration, clock: some Clock<Duration> & Sendable = ContinuousClock(), allowedUID: uid_t = Darwin.geteuid(), maxLineBytes: Int = .max,
        handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(RPCError) -> JSONValue = { method, _ throws(RPCError) in
            throw RPCError(.refused(JSONRPCError(code: -32_601, message: "Unsupported RPC method: \(method)")))
        }, failure: @escaping @Sendable (RPCError) -> Failure, _ body: @escaping @Sendable (RPCConnection) async -> Value
    ) async throws(Failure) -> (status: TerminationStatus?, value: Value) {
        let opened = await Result { () async throws(RPCError) in
            try await transport.withPeer(allowedUID: allowedUID, maxLineBytes: maxLineBytes) { peer in
                await run(reading: peer.lines, writing: peer.write, timeout: timeout, clock: clock, handler: handler, failure: failure, body)
            }
        }
        return try opened.mapError(failure).get()
    }

    public var isClosed: Bool { state.withLock { state in state.closed != nil } }

    public func waitUntilClosed() async -> Failure {
        switch await Result(catching: closed.wait) {
        case .success(let ending): failure(ending)
        case .failure: failure(RPCError(.cancelled))
        }
    }

    // --- [REQUESTS]

    @discardableResult public func request<Value: Decodable & Sendable>(
        _ method: Method, params: (some Encodable & Sendable)? = Never?.none, returning _: Value.Type = JSONValue.self
    ) async throws(Failure) -> Value {
        let id = JSONValue.string(UUID().uuidString)
        let answered = await Result { () async throws(RPCError) -> Value in
            let outgoing = try encode(Message<_, Never>(.call(id: id, method: method.rawValue, params: params)))
            let reply = Deferred<Result<Data, RPCError>>()
            try register(.unary(reply), id: id)
            defer { state.withLock { state in state.calls[id] = nil } }
            return try await withinDeadline(sending: outgoing) { [decoder] () async throws(RPCError) in
                let line = try await Self.wait(on: reply)
                let answer = try Self.decode(Message<Value, JSONRPCError>.self, from: line, using: decoder)
                return switch answer.body {
                case .result(_, let value, false): value
                case .failure(_, let refusal): throw RPCError(.refused(refusal))
                case .result, .call: throw RPCError(.unexpected(answer.body.frame))
                }
            }
        }
        return try answered.mapError(failure).get()
    }

    public func stream<Item: Decodable & Sendable, Value>(
        _ method: Method, yielding _: Item.Type, params: (some Encodable & Sendable)? = Never?.none, _ consume: (RPCStream<Item, Failure>) async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let id = JSONValue.string(UUID().uuidString)
        let inbox = StreamInbox()
        let replies = RPCStream<Item, Failure> { previous async throws(Failure) in
            try await Result { () async throws(RPCError) in try await self.readChunk(id, from: inbox, acknowledging: previous, yielding: Item.self) }.mapError(self.failure).get()
        }
        defer {
            replies.finish()
            await interrupt(id)
        }
        let opened = await Result { () async throws(RPCError) in
            let opening = try encode(Message<_, Never>(.call(id: id, method: method.rawValue, params: params)))
            try register(.stream(inbox), id: id)
            try await withinDeadline(sending: opening) {}
        }
        try opened.mapError(failure).get()
        return try await consume(replies)
    }

    private func readChunk<Item: Decodable & Sendable>(_ id: JSONValue, from inbox: StreamInbox, acknowledging previous: Bool, yielding _: Item.Type) async throws(RPCError) -> [Item]? {
        let (reply, acknowledge) = inbox.next(acknowledging: previous)
        let ack = try acknowledge ? control(.ack, id: id) : nil
        let read = await Result { () async throws(RPCError) -> [Item]? in
            let frame = try await withinDeadline(sending: ack) { () async throws(RPCError) in
                try await RPCError.catching(as: { (_: CancellationError) in .cancelled }) { () async throws(CancellationError) in try await reply.wait() }
            }
            switch frame {
            case .chunk(let line):
                let message = try Self.decode(Message<[Item], JSONRPCError>.self, from: line, using: decoder)
                return switch message.body {
                case .result(_, let value, true): value
                case .failure, .result, .call: throw RPCError(.unexpected(message.body.frame))
                }
            case .terminal(let line):
                let message = try Self.decode(Message<JSONValue, JSONRPCError>.self, from: line, using: decoder)
                return switch message.body {
                case .result(_, .null, false): nil
                case .failure(_, let refusal): throw RPCError(.refused(refusal))
                case .result, .call: throw RPCError(.unexpected(message.body.frame))
                }
            case .failure(let failure): throw failure
            }
        }
        switch read {
        case .success(let items): return items
        case .failure(let failure):
            await interrupt(id)
            throw failure
        }
    }

    private func register(_ pending: Pending, id: JSONValue) throws(RPCError) {
        let ended = state.withLock { held -> RPCError? in
            switch held.closed {
            case let failure?: return failure
            case nil:
                held.calls[id] = pending
                return nil
            }
        }
        switch ended {
        case let failure?: throw failure
        case nil: break
        }
    }

    private func control(_ control: ControlMessage, id: JSONValue) throws(RPCError) -> Outgoing {
        try encode(Message<_, Never>(.call(id: nil, method: control.rawValue, params: ControlMessage.Parameters(requestId: id))))
    }

    private func interrupt(_ id: JSONValue) async {
        switch state.withLock({ held in held.calls.removeValue(forKey: id) }) {
        case let removed?:
            removed.finish(RPCError(.cancelled))
            await withTaskCancellationShield { _ = await Result { () async throws(RPCError) in try await withinDeadline(sending: control(.interrupt, id: id)) {} } }
        case nil: break
        }
    }

    public func notify(_ method: Method, params: (some Encodable & Sendable)? = Never?.none) async throws(Failure) {
        let sent = await Result { () async throws(RPCError) in
            let outgoing = try encode(Message<_, Never>(.call(id: nil, method: method.rawValue, params: params)))
            try await withinDeadline(sending: outgoing) {}
        }
        try sent.mapError(failure).get()
    }

    // --- [NOTIFICATIONS]

    public func subscribe<Value: Decodable & Sendable>(
        _ method: Method, to _: Value.Type, bufferingPolicy: AsyncStream<Result<Value, Failure>>.Continuation.BufferingPolicy = .unbounded
    ) -> AsyncStream<Result<Value, Failure>> {
        let (values, value) = AsyncStream<Result<Value, Failure>>.makeStream(bufferingPolicy: bufferingPolicy)
        let id = state.withLock { state in
            defer { state.nextListenerID += 1 }
            return state.nextListenerID
        }
        let listener: @Sendable (Result<Data, RPCError>) -> Void = { [decoder, failure] received in
            switch received {
            case .success(let line):
                let decoded = Result { () throws(RPCError) -> Value in
                    let message = try Self.decode(Message<Value, JSONRPCError>.self, from: line, using: decoder)
                    return switch message.body {
                    case .call(nil, _, let params?): params
                    case .call(nil, _, nil): try Self.decode(Value.self, from: Data("null".utf8), using: decoder)
                    case .call, .result, .failure: throw RPCError(.unexpected(message.body.frame))
                    }
                }
                value.yield(decoded.mapError(failure))
            case .failure(let ending):
                value.yield(.failure(failure(ending)))
                value.finish()
            }
        }
        value.onTermination = { [weak self] _ in
            self?.state.withLock { state in
                state.listeners[method]?[id] = nil
                state.listeners[method] = state.listeners[method]?.isEmpty == true ? nil : state.listeners[method]
            }
        }
        let closed = state.withLock { state in
            switch state.closed {
            case nil: state.listeners[method, default: [:]][id] = listener
            case .some: break
            }
            return state.closed
        }
        _ = closed.map { ending in listener(.failure(ending)) }
        return values
    }

    // --- [TRANSPORT]

    private func exchangeFrames<WriteFailure: Error>(
        _ lines: sending some AsyncSequence<Data, some Error>, write: @escaping @Sendable (Data) async throws(WriteFailure) -> Void,
        handler: @escaping @Sendable (String, JSONValue?) async throws(RPCError) -> JSONValue
    ) async {
        async let _ = drain(write: write)
        async let _ = read(lines, handler: handler)
        _ = await Result { () async throws(CancellationError) in try await closed.wait() }
    }

    private func drain<WriteFailure: Error>(write: @Sendable (Data) async throws(WriteFailure) -> Void) async {
        await outgoing.forEach { item in
            switch state.withLock({ held in held.closed == nil ? item.begin() : nil }) {
            case let data?:
                switch await Result(catching: { () async throws(RPCError) in
                    try await RPCError.catching(as: { (failure: WriteFailure) in RPCError.reason(classifying: failure) }) { () async throws(WriteFailure) in try await write(data) }
                }) {
                case .success:
                    item.finish()
                    item.receipt.resolve(.success(()))
                case .failure(let failure): finish(failure)
                }
            case nil: break
            }
        }
    }

    private func read(_ lines: sending some AsyncSequence<Data, some Error>, handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(RPCError) -> JSONValue) async {
        await withDiscardingTaskGroup { group in
            defer { group.cancelAll() }
            let read = await Result { () async throws(RPCError) in
                try await RPCError.catching {
                    _ = try await lines.contains { line in
                        _ = try receive(line).map { request in group.addTask { await self.answer(request, handler: handler) } }
                        return isClosed
                    }
                }
            }
            let ending: RPCError =
                switch read {
                case .success: RPCError(Task.isCancelled ? .cancelled : .closed)
                case .failure(let failure): failure
                }
            finish(ending)
        }
    }

    private func receive(_ line: Data) throws(RPCError) -> (id: JSONValue, method: String, params: JSONValue?)? {
        switch try Self.decode(EnvelopeKind.self, from: line, using: decoder) {
        case .result(let id, let chunk):
            receive(line, for: id, chunk: chunk)
            return nil
        case .failure(let id?) where id != .null:
            receive(line, for: id, chunk: false)
            return nil
        case .call(nil, let name):
            let listeners = Method(rawValue: name).map { method in state.withLock { state in Array(state.listeners[method, default: [:]].values) } } ?? []
            listeners.forEach { listener in listener(.success(line)) }
            return nil
        case .call, .failure:
            let message = try Self.decode(Message<JSONValue, JSONRPCError>.self, from: line, using: decoder)
            switch message.body {
            case .call(let id?, let method, let params) where !isClosed: return (id, method, params)
            case .failure(_, let error):
                finish(RPCError(.refused(error)))
                return nil
            case .call, .result: return nil
            }
        }
    }

    private func receive(_ line: Data, for id: JSONValue, chunk: Bool) {
        let pending = state.withLock { held -> Pending? in
            switch (held.calls[id], chunk) {
            case (.stream, true): held.calls[id]
            case (_, _): held.calls.removeValue(forKey: id)
            }
        }
        switch pending {
        case .unary(let reply): reply.resolve(.success(line))
        case .stream(let inbox): inbox.deliver(chunk ? .chunk(line) : .terminal(line))
        case nil: break
        }
    }

    private func answer(_ request: (id: JSONValue, method: String, params: JSONValue?), handler: @Sendable (_ method: String, _ params: JSONValue?) async throws(RPCError) -> JSONValue) async {
        let reply: Message<JSONValue, JSONRPCError> =
            switch await Result(catching: { () async throws(RPCError) in try await handler(request.method, request.params) }) {
            case .success(let value): Message(.result(id: request.id, value: value, chunk: false))
            case .failure(let failure): Message(.failure(id: request.id, error: failure.reason[case: \.refused] ?? Self.internalError))
            }
        switch await Result(catching: { () async throws(RPCError) in try await send(encode(reply)) }) {
        case .failure(let failure) where !Task.isCancelled: finish(failure)
        case .success, .failure: break
        }
    }

    private func encode(_ message: Message<some Encodable & Sendable, some Encodable & Sendable>) throws(RPCError) -> Outgoing {
        Outgoing(data: try RPCError.catching { try JSONLines.encode(FiniteFloatEncoder(message), using: encoder) })
    }

    private static func decode<Value: Decodable>(_ type: Value.Type, from line: Data, using decoder: JSONDecoder) throws(RPCError) -> Value {
        try RPCError.catching { try JSONLines.decode(type, from: line, using: decoder) }
    }

    private static func wait<Value: Sendable>(on deferred: Deferred<Result<Value, RPCError>>) async throws(RPCError) -> Value {
        try await RPCError.catching(as: { (_: CancellationError) in .cancelled }) { () async throws(CancellationError) in try await deferred.wait() }.get()
    }

    private func withinDeadline<Value: Sendable>(sending item: Outgoing?, _ receive: @escaping @Sendable () async throws(RPCError) -> Value) async throws(RPCError) -> Value {
        try await Task.withTimeout(timeout, expired: RPCError(.timedOut(timeout)), clock: clock) { [self] () async throws(RPCError) in
            switch item {
            case let pending?: try await send(pending)
            case nil: break
            }
            return try await receive()
        }
    }

    private func send(_ item: Outgoing) async throws(RPCError) {
        let id = ObjectIdentifier(item)
        let ending = state.withLock { held -> RPCError? in
            switch held.closed {
            case let failure?: return failure
            case nil:
                held.writes[id] = item
                return nil
            }
        }
        switch ending {
        case let failure?: throw failure
        case nil:
            defer { _ = state.withLock { held in held.writes.removeValue(forKey: id) } }
            try await withTaskCancellationHandler { () async throws(RPCError) in
                await outgoing.send(item)
                try await Self.wait(on: item.receipt)
            } onCancel: {
                switch item.finish() {
                case .writing: self.finish(RPCError(.cancelled))
                case .queued, .finished: break
                }
            }
        }
    }

    private func finish(_ ending: RPCError) {
        let taken = state.withLock { held in held.closed == nil ? exchange(&held, with: State(closed: ending)) : nil }
        _ = taken.map { saved in
            outgoing.finish()
            saved.writes.values.forEach { write in write.receipt.resolve(.failure(ending)) }
            saved.calls.values.forEach { reply in reply.finish(ending) }
            saved.listeners.values.flatMap(\.values).forEach { listener in listener(.failure(ending)) }
            closed.resolve(ending)
        }
    }
}
