internal import AsyncAlgorithms
public import Darwin
internal import Concurrency
public import Encoding
public import Foundation
public import Subprocess
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

public final class RPCConnection<Method: RawRepresentable<String> & Hashable & Sendable, Failure: Error>: Sendable {
    // --- [STATE]

    private struct State {
        var calls: [JSONValue: Pending] = [:]
        var listeners: [Method: [UInt64: @Sendable (Result<Data, DomainError<RPCReason>>) -> Void]] = [:]
        var nextListenerID: UInt64 = 0
        var writes: [ObjectIdentifier: Outgoing] = [:]
        var closed: DomainError<RPCReason>?
    }

    private final class Outgoing: Sendable {
        enum Phase { case queued, writing, finished }

        private let phase = Mutex(Phase.queued)
        private let data: Data
        let subject: String
        let receipt = Deferred<Result<Void, DomainError<RPCReason>>>()

        init(data: Data, subject: String) { (self.data, self.subject) = (data, subject) }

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
        case unary(Deferred<Result<Data, DomainError<RPCReason>>>)
        case stream(StreamInbox)

        func finish(_ failure: DomainError<RPCReason>) {
            switch self {
            case .unary(let reply): reply.resolve(.failure(failure))
            case .stream(let inbox): inbox.deliver(.failure(failure))
            }
        }
    }

    private let outgoing = AsyncChannel<Outgoing>()
    private let timeout: Duration
    private let clock: any Clock<Duration>
    private let failure: @Sendable (DomainError<RPCReason>) -> Failure
    private let state: Mutex<State> = Mutex(State())
    private let closed = Deferred<DomainError<RPCReason>>()
    private let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)
    private let decoder = JSONDecoder()

    private init(timeout: Duration, clock: any Clock<Duration>, failure: @escaping @Sendable (DomainError<RPCReason>) -> Failure) {
        (self.timeout, self.clock, self.failure) = (timeout, clock, failure)
    }

    // --- [LIFECYCLE]

    public static func run<Value, BodyFailure: Error>(
        reading lines: sending some AsyncSequence<Data, some Error>, writing write: @escaping @Sendable (Data) async throws -> Void, timeout: Duration,
        clock: some Clock<Duration> & Sendable = ContinuousClock(), handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(JSONRPCError) -> JSONValue,
        failure: @escaping @Sendable (DomainError<RPCReason>) -> Failure, _ body: (RPCConnection) async throws(BodyFailure) -> Value
    ) async throws(BodyFailure) -> Value {
        let connection = RPCConnection(timeout: timeout, clock: clock, failure: failure)
        async let _ = connection.exchangeFrames(lines, write: write, handler: handler)
        defer { connection.finish(DomainError<RPCReason>(subject: "connection", reason: .closed)) }
        return try await withTaskCancellationHandler { () async throws(BodyFailure) in
            try await body(connection)
        } onCancel: {
            connection.finish(DomainError<RPCReason>(subject: "connection", reason: .cancelled))
        }
    }

    public static func open<Value: Sendable>(
        to transport: RPCTransport, timeout: Duration, clock: some Clock<Duration> & Sendable = ContinuousClock(), allowedUID: uid_t = Darwin.geteuid(), maxLineBytes: Int = .max,
        handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(JSONRPCError) -> JSONValue = { method, _ throws(JSONRPCError) in
            throw JSONRPCError(code: -32_601, message: "Unsupported RPC method: \(method)")
        }, failure: @escaping @Sendable (DomainError<RPCReason>) -> Failure, _ body: @escaping @Sendable (RPCConnection) async -> Value
    ) async throws(Failure) -> (status: TerminationStatus?, value: Value) {
        do throws(DomainError<RPCReason>) {
            return try await transport.withPeer(allowedUID: allowedUID, maxLineBytes: maxLineBytes) { peer async throws(DomainError<RPCReason>) in
                await run(reading: peer.lines, writing: peer.write, timeout: timeout, clock: clock, handler: handler, failure: failure, body)
            }
        } catch { throw failure(error) }
    }

    public var isClosed: Bool { state.withLock { state in state.closed != nil } }

    public func waitUntilClosed() async -> Failure { do { return failure(try await closed.wait()) } catch { return failure(DomainError<RPCReason>(subject: "connection", reason: .cancelled)) } }

    // --- [REQUESTS]

    @discardableResult public func request<Value: Decodable & Sendable>(
        _ method: Method, params: (some Encodable & Sendable)? = Never?.none, returning _: Value.Type = JSONValue.self
    ) async throws(Failure) -> Value {
        let (subject, id): (String, JSONValue) = (method.rawValue, .string(UUID().uuidString))
        do throws(DomainError<RPCReason>) {
            let outgoing = try encode(Message<_, Never>(.call(id: id, method: subject, params: params)), subject: subject)
            let reply = Deferred<Result<Data, DomainError<RPCReason>>>()
            try register(.unary(reply), id: id, subject: subject)
            defer { state.withLock { state in state.calls[id] = nil } }
            return try await withinDeadline(sending: outgoing) { [decoder] () async throws(DomainError<RPCReason>) in
                let line = try await Self.wait(on: reply, subject: subject)
                let answer = try Self.decode(Message<Value, JSONRPCError>.self, from: line, using: decoder, subject: subject)
                switch answer.body {
                case .result(_, let value, false): return value
                case .failure(_, let refusal): throw DomainError<RPCReason>(subject: subject, reason: .refused(refusal))
                case .result, .call: throw Self.unexpected("Expected a complete unary RPC response", subject: subject)
                }
            }
        } catch { throw failure(error) }
    }

    public func stream<Item: Decodable & Sendable, Value>(
        _ method: Method, yielding _: Item.Type, params: (some Encodable & Sendable)? = Never?.none, _ consume: (RPCStream<Item, Failure>) async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let (subject, id): (String, JSONValue) = (method.rawValue, .string(UUID().uuidString))
        let inbox = StreamInbox(subject: subject)
        let replies = RPCStream<Item, Failure> { previous async throws(Failure) in
            do throws(DomainError<RPCReason>) { return try await self.readChunk(id, from: inbox, acknowledging: previous, yielding: Item.self) } catch { throw self.failure(error) }
        }
        defer {
            replies.finish()
            await interrupt(id, subject: subject)
        }
        do throws(DomainError<RPCReason>) {
            let opening = try encode(Message<_, Never>(.call(id: id, method: subject, params: params)), subject: subject)
            try register(.stream(inbox), id: id, subject: subject)
            try await withinDeadline(sending: opening) {}
        } catch { throw failure(error) }
        return try await consume(replies)
    }

    private func readChunk<Item: Decodable & Sendable>(_ id: JSONValue, from inbox: StreamInbox, acknowledging previous: Bool, yielding _: Item.Type) async throws(DomainError<RPCReason>) -> [Item]? {
        let subject = inbox.subject
        let (reply, acknowledge) = inbox.next(acknowledging: previous)
        let ack = try acknowledge ? control(.ack, id: id, subject: subject) : nil
        do throws(DomainError<RPCReason>) {
            let frame = try await withinDeadline(sending: ack, subject: subject) { () async throws(DomainError<RPCReason>) in
                do throws(CancellationError) { return try await reply.wait() } catch { throw DomainError(subject: subject, cause: error) }
            }
            switch frame {
            case .chunk(let line):
                let message = try Self.decode(Message<[Item], JSONRPCError>.self, from: line, using: decoder, subject: subject)
                return switch message.body {
                case .result(_, let value, true): value
                case .failure, .result, .call: throw Self.unexpected("Expected an RPC stream chunk", subject: subject)
                }
            case .terminal(let line):
                let message = try Self.decode(Message<JSONValue, JSONRPCError>.self, from: line, using: decoder, subject: subject)
                return switch message.body {
                case .result(_, .null, false): nil
                case .failure(_, let refusal): throw DomainError(subject: subject, reason: .refused(refusal))
                case .result, .call: throw Self.unexpected("Expected an RPC stream completion", subject: subject)
                }
            case .failure(let failure): throw DomainError(subject: subject, reason: failure.reason)
            }
        } catch {
            await interrupt(id, subject: subject)
            throw error
        }
    }

    private static func unexpected(_ message: String, subject: String) -> DomainError<RPCReason> {
        let cause = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: message))
        return DomainError(subject: subject, cause: cause, classifiedBy: RPCReason.decodingFailed)
    }

    private func register(_ pending: Pending, id: JSONValue, subject: String) throws(DomainError<RPCReason>) {
        let ended = state.withLock { held -> DomainError<RPCReason>? in
            switch held.closed {
            case let failure?: return failure
            case nil:
                held.calls[id] = pending
                return nil
            }
        }
        _ = try ended.map { failure throws(DomainError<RPCReason>) in throw DomainError(subject: subject, reason: failure.reason) }
    }

    private func control(_ control: ControlMessage, id: JSONValue, subject: String) throws(DomainError<RPCReason>) -> Outgoing {
        try encode(Message<_, Never>(.call(id: nil, method: control.rawValue, params: ControlMessage.Parameters(requestId: id))), subject: subject)
    }

    private func interrupt(_ id: JSONValue, subject: String) async {
        switch state.withLock({ held in held.calls.removeValue(forKey: id) }) {
        case let removed?:
            removed.finish(DomainError(subject: subject, reason: .cancelled))
            await withTaskCancellationShield { _ = try? await withinDeadline(sending: control(.interrupt, id: id, subject: subject)) {} }
        case nil: break
        }
    }

    public func notify(_ method: Method, params: (some Encodable & Sendable)? = Never?.none) async throws(Failure) {
        let subject = method.rawValue
        do throws(DomainError<RPCReason>) {
            let outgoing = try encode(Message<_, Never>(.call(id: nil, method: subject, params: params)), subject: subject)
            try await withinDeadline(sending: outgoing) {}
        } catch { throw failure(error) }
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
        let listener: @Sendable (Result<Data, DomainError<RPCReason>>) -> Void = { [decoder, failure] received in
            switch received {
            case .success(let line):
                do {
                    let message = try JSONLines.decode(Message<Value, JSONRPCError>.self, from: line, using: decoder)
                    let decoded: Value =
                        switch message.body {
                        case .call(nil, _, let params): try params ?? decoder.decode(Value.self, from: Data("null".utf8))
                        case .call, .result, .failure: throw Self.unexpected("Expected an RPC notification", subject: method.rawValue)
                        }
                    value.yield(.success(decoded))
                } catch let ending as DomainError<RPCReason> { value.yield(.failure(failure(ending))) } catch {
                    value.yield(.failure(failure(DomainError(subject: method.rawValue, cause: error, classifiedBy: RPCReason.decodingFailed))))
                }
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
        _ = closed.map { listener(.failure($0)) }
        return values
    }

    // --- [TRANSPORT]

    private func exchangeFrames(
        _ lines: sending some AsyncSequence<Data, some Error>, write: @escaping @Sendable (Data) async throws -> Void,
        handler: @escaping @Sendable (String, JSONValue?) async throws(JSONRPCError) -> JSONValue
    ) async {
        async let _ = drain(write: write)
        async let _ = read(lines, handler: handler)
        _ = try? await closed.wait()
    }

    private func drain(write: @Sendable (Data) async throws -> Void) async {
        await outgoing.forEach { item in
            switch state.withLock({ held in held.closed == nil ? item.begin() : nil }) {
            case let data?:
                do {
                    try await write(data)
                    item.finish()
                    item.receipt.resolve(.success(()))
                } catch { finish(DomainError(subject: item.subject, cause: error)) }
            case nil: break
            }
        }
    }

    private func read(_ lines: sending some AsyncSequence<Data, some Error>, handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(JSONRPCError) -> JSONValue) async {
        await withDiscardingTaskGroup { group in
            defer { group.cancelAll() }
            let ending: DomainError<RPCReason>
            do {
                _ = try await lines.contains { line in
                    _ = try receive(line).map { request in group.addTask { await self.answer(request, handler: handler) } }
                    return isClosed
                }
                ending = DomainError<RPCReason>(subject: "connection", reason: Task.isCancelled ? .cancelled : .closed)
            } catch let refusal as DomainError<RPCReason> { ending = refusal } catch let overflow as LineOverflowError {
                ending = DomainError<RPCReason>(subject: "connection", cause: overflow, classifiedBy: RPCReason.decodingFailed)
            } catch { ending = DomainError<RPCReason>(subject: "connection", cause: error) }
            finish(ending)
        }
    }

    private func receive(_ line: Data) throws(DomainError<RPCReason>) -> (id: JSONValue, method: String, params: JSONValue?)? {
        switch try Self.decode(EnvelopeKind.self, from: line, using: decoder, subject: "connection") {
        case .result(let id, let chunk): receive(line, for: id, chunk: chunk)
        case .failure(let id?) where id != .null: receive(line, for: id, chunk: false)
        case .call(nil, let name):
            let listeners = Method(rawValue: name).map { method in state.withLock { state in Array(state.listeners[method, default: [:]].values) } } ?? []
            listeners.forEach { listener in listener(.success(line)) }
        case .call, .failure:
            let message = try Self.decode(Message<JSONValue, JSONRPCError>.self, from: line, using: decoder, subject: "connection")
            switch message.body {
            case .call(let id?, let method, let params) where !isClosed: return (id, method, params)
            case .failure(_, let error): finish(DomainError<RPCReason>(subject: "connection", reason: .refused(error)))
            case .call, .result: break
            }
        }
        return nil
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

    private func answer(_ request: (id: JSONValue, method: String, params: JSONValue?), handler: @Sendable (_ method: String, _ params: JSONValue?) async throws(JSONRPCError) -> JSONValue) async {
        let reply: Message<JSONValue, JSONRPCError>
        do throws(JSONRPCError) { reply = Message(.result(id: request.id, value: try await handler(request.method, request.params), chunk: false)) } catch {
            reply = Message(.failure(id: request.id, error: error))
        }
        do throws(DomainError<RPCReason>) { try await send(encode(reply, subject: request.method)) } catch  where !Task.isCancelled { finish(error) } catch { return }
    }

    private func encode(_ message: Message<some Encodable & Sendable, some Encodable & Sendable>, subject: String) throws(DomainError<RPCReason>) -> Outgoing {
        do { return Outgoing(data: try JSONLines.encode(FiniteFloatEncoder(message), using: encoder), subject: subject) } catch {
            throw DomainError<RPCReason>(subject: subject, cause: error, classifiedBy: RPCReason.encodingFailed)
        }
    }

    private static func decode<Value: Decodable>(_ type: Value.Type, from line: Data, using decoder: JSONDecoder, subject: String) throws(DomainError<RPCReason>) -> Value {
        do { return try JSONLines.decode(type, from: line, using: decoder) } catch { throw DomainError<RPCReason>(subject: subject, cause: error, classifiedBy: RPCReason.decodingFailed) }
    }

    private static func wait<Value: Sendable>(on deferred: Deferred<Result<Value, DomainError<RPCReason>>>, subject: String) async throws(DomainError<RPCReason>) -> Value {
        do { return try await deferred.wait().get() } catch let error as DomainError<RPCReason> { throw error } catch { throw DomainError<RPCReason>(subject: subject, cause: error) }
    }

    private func withinDeadline<Value: Sendable>(
        sending item: Outgoing?, subject: String? = nil, _ receive: @escaping @Sendable () async throws(DomainError<RPCReason>) -> Value
    ) async throws(DomainError<RPCReason>) -> Value {
        let method = subject ?? item?.subject ?? "connection"
        let timeout = timeout
        let clock = clock
        do throws(DomainError<RPCReason>) {
            return try await Task.withTimeout(timeout, expired: DomainError<RPCReason>(subject: method, reason: .timedOut(timeout)), clock: clock) { () async throws(DomainError<RPCReason>) in
                switch item {
                case let pending?: try await self.send(pending)
                case nil: break
                }
                return try await receive()
            }
        } catch { throw DomainError(subject: method, reason: error.reason) }
    }

    private func send(_ item: Outgoing) async throws(DomainError<RPCReason>) {
        let id = ObjectIdentifier(item)
        let ending = state.withLock { held -> DomainError<RPCReason>? in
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
            try await withTaskCancellationHandler { () async throws(DomainError<RPCReason>) in
                await outgoing.send(item)
                try await Self.wait(on: item.receipt, subject: item.subject)
            } onCancel: {
                switch item.finish() {
                case .writing: self.finish(DomainError<RPCReason>(subject: item.subject, reason: .cancelled))
                case .queued, .finished: break
                }
            }
        }
    }

    private func finish(_ ending: DomainError<RPCReason>) {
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
