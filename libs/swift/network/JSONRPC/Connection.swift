internal import AsyncAlgorithms
internal import CasePathsCore
internal import Clocks
internal import Concurrency
internal import Darwin
public import Encoding
public import Foundation
public import Subprocess
internal import Synchronization
public import System

// --- [SERVICES] ------------------------------------------------------------------------

public final class Connection<Method: RawRepresentable<String> & Hashable & Sendable, Failure: Error>: Sendable {
    // --- [CONFIGURATION]

    public struct Configuration: Equatable, Sendable {
        public var timeout: Duration
        public var allowedUser: UserID?
        public var maxLineBytes: Int

        public init(timeout: Duration, allowedUser: UserID? = nil, maxLineBytes: Int = .max) {
            self.timeout = timeout
            self.allowedUser = allowedUser
            self.maxLineBytes = max(0, maxLineBytes)
        }

        var effectiveUser: UserID { allowedUser ?? UserID(rawValue: Darwin.geteuid()) }
    }

    // --- [STATE]

    private struct State {
        var calls: [JSONValue: Pending] = [:]
        var listeners: [Method: [UInt64: @Sendable (Result<Data, JSONRPCError>) -> Void]] = [:]
        var nextListenerID: UInt64 = 0
        var writes: [ObjectIdentifier: Outgoing] = [:]
        var closed: JSONRPCError?
    }

    private final class Outgoing: Sendable {
        enum Phase {
            case queued
            case writing
            case finished
        }

        private let phase = Mutex(Phase.queued)
        private let data: Data
        let receipt = Deferred<Result<Void, JSONRPCError>>()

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
        case unary(Deferred<Result<Data, JSONRPCError>>)
        case stream(StreamInbox)

        func finish(_ failure: JSONRPCError) {
            switch self {
            case .unary(let reply): reply.resolve(.failure(failure))
            case .stream(let inbox): inbox.deliver(.failure(failure))
            }
        }
    }

    private static var internalError: JSONRPCError.ErrorObject { JSONRPCError.ErrorObject(code: JSONRPCError.ErrorObject.Code.internalError, message: "Internal error") }

    private let outgoing = AsyncChannel<Outgoing>()
    private let timeout: Duration
    private let clock: AnyClock<Duration>
    private let failure: @Sendable (JSONRPCError) -> Failure
    private let state: Mutex<State> = Mutex(State())
    private let closed = Deferred<JSONRPCError>()
    private let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)
    private let decoder = JSONDecoder()

    private init(timeout: Duration, clock: some Clock<Duration>, failure: @escaping @Sendable (JSONRPCError) -> Failure) {
        (self.timeout, self.clock, self.failure) = (timeout, AnyClock(clock), failure)
    }

    // --- [LIFECYCLE]

    public static func run<Value, WriteFailure: Error, BodyFailure: Error>(
        reading lines: sending some AsyncSequence<Data, some Error>, writing write: @escaping @Sendable (Data) async throws(WriteFailure) -> Void, timeout: Duration,
        clock: some Clock<Duration> & Sendable = ContinuousClock(), handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(JSONRPCError) -> JSONValue,
        failure: @escaping @Sendable (JSONRPCError) -> Failure, _ body: (Connection) async throws(BodyFailure) -> Value
    ) async throws(BodyFailure) -> Value {
        let connection = Connection(timeout: timeout, clock: clock, failure: failure)
        async let _ = connection.exchangeFrames(lines, write: write, handler: handler)
        defer { connection.finish(JSONRPCError(.closed)) }
        return try await withTaskCancellationHandler { () async throws(BodyFailure) in
            try await body(connection)
        } onCancel: {
            connection.finish(JSONRPCError(.cancelled))
        }
    }

    public static func open<Value: Sendable>(
        to transport: Transport, configuration: Configuration, clock: some Clock<Duration> & Sendable = ContinuousClock(),
        handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(JSONRPCError) -> JSONValue = { method, _ throws(JSONRPCError) in
            throw JSONRPCError(.refused(JSONRPCError.ErrorObject(code: JSONRPCError.ErrorObject.Code.methodNotFound, message: "Unsupported RPC method: \(method)")))
        }, failure: @escaping @Sendable (JSONRPCError) -> Failure, _ body: @escaping @Sendable (Connection) async -> Value
    ) async throws(Failure) -> (status: TerminationStatus?, value: Value) {
        let opened = await Result { () async throws(JSONRPCError) in
            try await transport.withPeer(allowedUser: configuration.effectiveUser, maxLineBytes: configuration.maxLineBytes) { peer in
                await run(reading: peer.lines, writing: peer.write, timeout: configuration.timeout, clock: clock, handler: handler, failure: failure, body)
            }
        }
        return try opened.mapError(failure).get()
    }

    public static func open<Value: Sendable>(
        to transport: Transport, timeout: Duration, clock: some Clock<Duration> & Sendable = ContinuousClock(), allowedUser: UserID? = nil, maxLineBytes: Int = .max,
        handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(JSONRPCError) -> JSONValue = { method, _ throws(JSONRPCError) in
            throw JSONRPCError(.refused(JSONRPCError.ErrorObject(code: JSONRPCError.ErrorObject.Code.methodNotFound, message: "Unsupported RPC method: \(method)")))
        }, failure: @escaping @Sendable (JSONRPCError) -> Failure, _ body: @escaping @Sendable (Connection) async -> Value
    ) async throws(Failure) -> (status: TerminationStatus?, value: Value) {
        try await open(to: transport, configuration: Configuration(timeout: timeout, allowedUser: allowedUser, maxLineBytes: maxLineBytes), clock: clock, handler: handler, failure: failure, body)
    }

    public var isClosed: Bool { state.withLock { state in state.closed != nil } }

    public func waitUntilClosed() async -> Failure {
        switch await Result(catching: closed.wait) {
        case .success(let ending): failure(ending)
        case .failure: failure(JSONRPCError(.cancelled))
        }
    }

    // --- [REQUESTS]

    @discardableResult public func request<Value: Decodable & Sendable>(
        _ method: Method, params: (some Encodable & Sendable)? = Never?.none, returning _: Value.Type = JSONValue.self
    ) async throws(Failure) -> Value {
        let id = JSONValue.string(UUID().uuidString)
        let answered = await Result { () async throws(JSONRPCError) -> Value in
            let outgoing = try encode(Message<_, Never>(.call(id: id, method: method.rawValue, params: params)))
            let reply = Deferred<Result<Data, JSONRPCError>>()
            try register(.unary(reply), id: id)
            defer { state.withLock { state in state.calls[id] = nil } }
            return try await withinDeadline(sending: outgoing) { [decoder] () async throws(JSONRPCError) in
                let line = try await Self.wait(on: reply)
                let answer = try Self.decode(Message<Value, JSONRPCError.ErrorObject>.self, from: line, using: decoder)
                return switch answer.body {
                case .result(_, let value, .final): value
                case .failure(_, let refusal): throw JSONRPCError(.refused(refusal))
                case .result, .call: throw JSONRPCError(.unexpected(answer.body.frame))
                }
            }
        }
        return try answered.mapError(failure).get()
    }

    public func stream<Item: Decodable & Sendable, Value>(
        _ method: Method, yielding _: Item.Type, params: (some Encodable & Sendable)? = Never?.none, _ consume: (ResponseStream<Item, Failure>) async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let id = JSONValue.string(UUID().uuidString)
        let inbox = StreamInbox()
        let replies = ResponseStream<Item, Failure> { previous async throws(Failure) in
            try await Result { () async throws(JSONRPCError) in try await self.readChunk(id, from: inbox, acknowledging: previous, yielding: Item.self) }.mapError(self.failure).get()
        }
        defer {
            replies.finish()
            await interrupt(id)
        }
        let opened = await Result { () async throws(JSONRPCError) in
            let opening = try encode(Message<_, Never>(.call(id: id, method: method.rawValue, params: params)))
            try register(.stream(inbox), id: id)
            try await withinDeadline(sending: opening) {}
        }
        try opened.mapError(failure).get()
        return try await consume(replies)
    }

    private func readChunk<Item: Decodable & Sendable>(_ id: JSONValue, from inbox: StreamInbox, acknowledging previous: Bool, yielding _: Item.Type) async throws(JSONRPCError) -> [Item]? {
        let (reply, acknowledge) = inbox.next(acknowledging: previous)
        let ack = try acknowledge ? control(.ack, id: id) : nil
        let read = await Result { () async throws(JSONRPCError) -> [Item]? in
            let frame = try await withinDeadline(sending: ack) { () async throws(JSONRPCError) in
                try await JSONRPCError.catching(as: { (_: CancellationError) in .cancelled }) { () async throws(CancellationError) in try await reply.wait() }
            }
            switch frame {
            case .chunk(let line):
                let message = try Self.decode(Message<[Item], JSONRPCError.ErrorObject>.self, from: line, using: decoder)
                return switch message.body {
                case .result(_, let value, .chunk): value
                case .failure, .result, .call: throw JSONRPCError(.unexpected(message.body.frame))
                }
            case .terminal(let line):
                let message = try Self.decode(Message<JSONValue, JSONRPCError.ErrorObject>.self, from: line, using: decoder)
                return switch message.body {
                case .result(_, .null, .final): nil
                case .failure(_, let refusal): throw JSONRPCError(.refused(refusal))
                case .result, .call: throw JSONRPCError(.unexpected(message.body.frame))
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

    private func register(_ pending: Pending, id: JSONValue) throws(JSONRPCError) {
        let ended = state.withLock { held -> JSONRPCError? in
            switch held.closed {
            case let failure?: return failure
            case nil:
                held.calls[id] = pending
                return nil
            }
        }
        try (ended.map(Result<Void, JSONRPCError>.failure) ?? .success(())).get()
    }

    private func control(_ control: ControlMessage, id: JSONValue) throws(JSONRPCError) -> Outgoing {
        try encode(Message<_, Never>(.call(id: nil, method: control.rawValue, params: ControlMessage.Parameters(requestId: id))))
    }

    private func interrupt(_ id: JSONValue) async {
        switch state.withLock({ held in held.calls.removeValue(forKey: id) }) {
        case let removed?:
            removed.finish(JSONRPCError(.cancelled))
            await withTaskCancellationShield { _ = await Result { () async throws(JSONRPCError) in try await withinDeadline(sending: control(.interrupt, id: id)) {} } }
        case nil: ()
        }
    }

    public func notify(_ method: Method, params: (some Encodable & Sendable)? = Never?.none) async throws(Failure) {
        let sent = await Result { () async throws(JSONRPCError) in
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
        let listener: @Sendable (Result<Data, JSONRPCError>) -> Void = { [decoder, failure] received in
            switch received {
            case .success(let line):
                let decoded = Result { () throws(JSONRPCError) -> Value in
                    let message = try Self.decode(Message<Value, JSONRPCError.ErrorObject>.self, from: line, using: decoder)
                    return switch message.body {
                    case .call(nil, _, let params?): params
                    case .call(nil, _, nil): try Self.decode(Value.self, from: Data("null".utf8), using: decoder)
                    case .call, .result, .failure: throw JSONRPCError(.unexpected(message.body.frame))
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
        let closed = state.withLock { state -> JSONRPCError? in
            switch state.closed {
            case nil:
                state.listeners[method, default: [:]][id] = listener
                return nil
            case let ending?: return ending
            }
        }
        switch closed {
        case let ending?: listener(.failure(ending))
        case nil: ()
        }
        return values
    }

    // --- [TRANSPORT]

    private func exchangeFrames<WriteFailure: Error>(
        _ lines: sending some AsyncSequence<Data, some Error>, write: @escaping @Sendable (Data) async throws(WriteFailure) -> Void,
        handler: @escaping @Sendable (String, JSONValue?) async throws(JSONRPCError) -> JSONValue
    ) async {
        async let _ = drain(write: write)
        async let _ = read(lines, handler: handler)
        _ = await Result { () async throws(CancellationError) in try await closed.wait() }
    }

    private func drain<WriteFailure: Error>(write: @Sendable (Data) async throws(WriteFailure) -> Void) async {
        await outgoing.forEach { item in
            switch state.withLock({ held in held.closed == nil ? item.begin() : nil }) {
            case let data?:
                switch await Result(catching: { () async throws(JSONRPCError) in
                    try await JSONRPCError.catching(as: { (failure: WriteFailure) in JSONRPCError.reason(classifying: failure) }) { () async throws(WriteFailure) in try await write(data) }
                }) {
                case .success:
                    item.finish()
                    item.receipt.resolve(.success(()))
                case .failure(let failure): finish(failure)
                }
            case nil: ()
            }
        }
    }

    private func read(_ lines: sending some AsyncSequence<Data, some Error>, handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(JSONRPCError) -> JSONValue) async {
        await withDiscardingTaskGroup { group in
            defer { group.cancelAll() }
            let read = await Result { () async throws(JSONRPCError) in
                try await JSONRPCError.catching {
                    _ = try await lines.contains { line in
                        switch try receive(line) {
                        case let request?: group.addTask { await self.answer(request, handler: handler) }
                        case nil: ()
                        }
                        return isClosed
                    }
                }
            }
            let ending: JSONRPCError =
                switch read {
                case .success: JSONRPCError(Task.isCancelled ? .cancelled : .closed)
                case .failure(let failure): failure
                }
            finish(ending)
        }
    }

    private func receive(_ line: Data) throws(JSONRPCError) -> (id: JSONValue, method: String, params: JSONValue?)? {
        switch try Self.decode(EnvelopeKind.self, from: line, using: decoder) {
        case .result(let id, let delivery):
            receive(line, for: id, delivery: delivery)
            return nil
        case .failure(let id?) where id != .null:
            receive(line, for: id, delivery: .final)
            return nil
        case .call(nil, let name):
            let listeners = Method(rawValue: name).map { method in state.withLock { state in Array(state.listeners[method, default: [:]].values) } } ?? []
            listeners.forEach { listener in listener(.success(line)) }
            return nil
        case .call, .failure:
            let message = try Self.decode(Message<JSONValue, JSONRPCError.ErrorObject>.self, from: line, using: decoder)
            switch message.body {
            case .call(let id?, let method, let params) where !isClosed: return (id, method, params)
            case .failure(_, let error):
                finish(JSONRPCError(.refused(error)))
                return nil
            case .call, .result: return nil
            }
        }
    }

    private func receive(_ line: Data, for id: JSONValue, delivery: ResultDelivery) {
        let pending = state.withLock { held -> Pending? in
            switch (held.calls[id], delivery) {
            case (.stream, .chunk): held.calls[id]
            case (_, _): held.calls.removeValue(forKey: id)
            }
        }
        switch pending {
        case .unary(let reply): reply.resolve(.success(line))
        case .stream(let inbox): inbox.deliver(delivery == .chunk ? .chunk(line) : .terminal(line))
        case nil: ()
        }
    }

    private func answer(_ request: (id: JSONValue, method: String, params: JSONValue?), handler: @Sendable (_ method: String, _ params: JSONValue?) async throws(JSONRPCError) -> JSONValue) async {
        let reply: Message<JSONValue, JSONRPCError.ErrorObject> =
            switch await Result(catching: { () async throws(JSONRPCError) in try await handler(request.method, request.params) }) {
            case .success(let value): Message(.result(id: request.id, value: value, delivery: .final))
            case .failure(let failure): Message(.failure(id: request.id, error: failure.reason[case: \.refused] ?? Self.internalError))
            }
        switch await Result(catching: { () async throws(JSONRPCError) in try await send(encode(reply)) }) {
        case .failure(let failure) where !Task.isCancelled: finish(failure)
        case .success, .failure: ()
        }
    }

    private func encode(_ message: Message<some Encodable & Sendable, some Encodable & Sendable>) throws(JSONRPCError) -> Outgoing {
        Outgoing(data: try JSONRPCError.catching { try JSONLines.encode(FiniteFloatEncoder(message), using: encoder) })
    }

    private static func decode<Value: Decodable>(_ type: Value.Type, from line: Data, using decoder: JSONDecoder) throws(JSONRPCError) -> Value {
        try JSONRPCError.catching { try JSONLines.decode(type, from: line, using: decoder) }
    }

    private static func wait<Value: Sendable>(on deferred: Deferred<Result<Value, JSONRPCError>>) async throws(JSONRPCError) -> Value {
        try await JSONRPCError.catching(as: { (_: CancellationError) in .cancelled }) { () async throws(CancellationError) in try await deferred.wait() }.get()
    }

    private func withinDeadline<Value: Sendable>(sending item: Outgoing?, _ receive: @escaping @Sendable () async throws(JSONRPCError) -> Value) async throws(JSONRPCError) -> Value {
        try await Task.withTimeout(timeout, expired: JSONRPCError(.timedOut(timeout)), clock: clock) { [self] () async throws(JSONRPCError) in
            switch item {
            case let pending?: try await send(pending)
            case nil: ()
            }
            return try await receive()
        }
    }

    private func send(_ item: Outgoing) async throws(JSONRPCError) {
        let id = ObjectIdentifier(item)
        let ending = state.withLock { held -> JSONRPCError? in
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
            try await withTaskCancellationHandler { () async throws(JSONRPCError) in
                await outgoing.send(item)
                try await Self.wait(on: item.receipt)
            } onCancel: {
                switch item.finish() {
                case .writing: self.finish(JSONRPCError(.cancelled))
                case .queued, .finished: ()
                }
            }
        }
    }

    private func finish(_ ending: JSONRPCError) {
        let taken = state.withLock { held in held.closed == nil ? exchange(&held, with: State(closed: ending)) : nil }
        switch taken {
        case nil: ()
        case let saved?:
            outgoing.finish()
            saved.writes.values.forEach { write in write.receipt.resolve(.failure(ending)) }
            saved.calls.values.forEach { reply in reply.finish(ending) }
            saved.listeners.values.flatMap(\.values).forEach { listener in listener(.failure(ending)) }
            closed.resolve(ending)
        }
    }
}
