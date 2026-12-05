import AsyncAlgorithms
import Concurrency
package import Encoding
package import Foundation
package import Subprocess
import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

package final class RPCConnection<Method: RawRepresentable<String> & Hashable & Sendable, Failure: Error>: Sendable {
    // --- [STATE]

    private struct State {
        var calls: [JSONValue: AsyncStream<Result<Data, Failure>>.Continuation] = [:]
        var listeners: [Method: [UUID: @Sendable (Result<Data, Failure>) -> Void]] = [:]
        var endings: [UUID: AsyncStream<Failure>.Continuation] = [:]
        var closed: Failure?
    }

    private final class Outgoing: Sendable {
        let data: Data
        let subject: String
        let sent: AsyncStream<Result<Void, Failure>>.Continuation

        init(data: Data, subject: String, sent: AsyncStream<Result<Void, Failure>>.Continuation) {
            (self.data, self.subject, self.sent) = (data, subject, sent)
        }

        deinit {
            sent.finish()
        }
    }

    private let outgoing = AsyncChannel<Outgoing>()
    private let timeout: Duration
    private let failure: @Sendable (RPCFailure) -> Failure
    private let state: Mutex<State> = Mutex(State())
    private let encoder = JSONLines.encoder
    private let decoder = JSONDecoder()

    private init(timeout: Duration, failure: @escaping @Sendable (RPCFailure) -> Failure) {
        (self.timeout, self.failure) = (timeout, failure)
    }

    // --- [LIFECYCLE]

    package static func run<Value>(
        reading lines: sending some AsyncSequence<Data, any Error>,
        writing write: @escaping @Sendable (Data) async throws -> Void,
        timeout: Duration,
        handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(RPCError) -> JSONValue,
        failure: @escaping @Sendable (RPCFailure) -> Failure,
        _ body: (RPCConnection) async -> Value,
    ) async -> Value {
        let connection = RPCConnection(timeout: timeout, failure: failure)
        async let _ = connection.drain(write: write)
        async let _ = connection.read(lines, handler: handler)
        let value = await body(connection)
        connection.finish(failure(RPCFailure(subject: "connection", reason: .closed)))
        return value
    }

    package static func runProcess<Value: Sendable>(
        _ configuration: Subprocess.Configuration,
        timeout: Duration,
        maxLineBytes: Int = JSONLines.defaultMaxBytes,
        handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(RPCError) -> JSONValue,
        failure: @escaping @Sendable (RPCFailure) -> Failure,
        _ body: @escaping @Sendable (RPCConnection) async -> Value,
    ) async throws(Failure) -> (status: TerminationStatus, value: Value) {
        let result: ExecutionResult<Value, SequenceOutput, DiscardedOutput>
        do {
            result = try await Subprocess.run(configuration, input: .inputWriter, output: .sequence, error: .discarded) { execution in
                let input = execution.standardInputWriter
                let lines = JSONLines.chunks(execution.standardOutput.map { buffer in unsafe buffer.withUnsafeBytes { bytes in unsafe Data(bytes) } }, maxBytes: maxLineBytes)
                let value = await run(
                    reading: lines,
                    writing: { line in _ = try await input.write(line) },
                    timeout: timeout,
                    handler: handler,
                    failure: failure,
                    body,
                )
                try await input.finish()
                return value
            }
        } catch {
            throw failure(RPCFailure(subject: "\(configuration.executable)", cause: error))
        }
        return (result.terminationStatus, result.closureResult)
    }

    package var isClosed: Bool { state.withLock { state in state.closed != nil } }

    package func waitUntilClosed() async -> Failure {
        let (ends, end) = AsyncStream<Failure>.makeStream()
        let id = UUID()
        end.onTermination = { [weak self] _ in self?.state.withLock { state in state.endings[id] = nil } }
        state.withLock { state in
            if let closed = state.closed { end.yield(closed) } else { state.endings[id] = end }
        }
        return await ends.first { _ in true } ?? failure(RPCFailure(subject: "connection", reason: .cancelled))
    }

    // --- [REQUESTS]

    @discardableResult
    package func request<Value: Decodable & Sendable>(
        _ method: Method,
        params: (some Encodable & Sendable)? = Never?.none,
        returning _: Value.Type = JSONValue.self,
    ) async throws(Failure) -> Value {
        let (subject, id): (String, JSONValue) = (method.rawValue, .string(UUID().uuidString))
        let (replies, reply) = AsyncStream<Result<Data, Failure>>.makeStream()
        if let closed = state.withLock({ state -> Failure? in
            if let closed = state.closed { return closed }
            state.calls[id] = reply
            return nil
        }) {
            throw closed
        }
        defer { state.withLock { state in state.calls[id] = nil } }
        try await send(Message<_, Never>(id: id, method: subject, params: params), subject: subject)
        let line: Data = try await Task.withTimeout(timeout, expired: failure(RPCFailure(subject: subject, reason: .timedOut(timeout)))) { [failure] () async throws(Failure) in
            try await (replies.first { _ in true } ?? .failure(failure(RPCFailure(subject: subject, reason: .cancelled)))).get()
        }
        let answer: Result<Value, RPCError> = try Result { () throws -> Result<Value, RPCError> in
            let answer = try decoder.decode(Message<Value, RPCError>.self, from: line)
            return try answer.error.map(Result.failure) ?? .success(answer.result ?? JSONValue.null.decode(Value.self))
        }
        .mapError { error in failure(RPCFailure(subject: subject, cause: error)) }.get()
        return try answer.mapError { error in failure(RPCFailure(subject: subject, reason: .refused(error))) }.get()
    }

    package func notify(_ method: Method, params: (some Encodable & Sendable)? = Never?.none) async throws(Failure) {
        try await send(Message<_, Never>(method: method.rawValue, params: params), subject: method.rawValue)
    }

    // --- [NOTIFICATIONS]

    package func subscribe<Value: Decodable & Sendable>(
        _ method: Method,
        to _: Value.Type,
        bufferingPolicy: AsyncStream<Result<Value, Failure>>.Continuation.BufferingPolicy = .unbounded,
    ) -> AsyncStream<Result<Value, Failure>> {
        let (values, value) = AsyncStream<Result<Value, Failure>>.makeStream(bufferingPolicy: bufferingPolicy)
        let id = UUID()
        let listener: @Sendable (Result<Data, Failure>) -> Void = { [decoder, failure] received in
            switch received {
                case .success(let line):
                    value.yield(
                        Result { () throws -> Value in try decoder.decode(Message<Value, RPCError>.self, from: line).params ?? JSONValue.null.decode(Value.self) }
                            .mapError { error in failure(RPCFailure(subject: method.rawValue, cause: error)) }
                    )
                case .failure(let ending):
                    value.yield(.failure(ending))
                    value.finish()
            }
        }
        value.onTermination = { [weak self] _ in
            self?.state.withLock { state in
                state.listeners[method]?[id] = nil
                if state.listeners[method]?.isEmpty == true { state.listeners[method] = nil }
            }
        }
        let closed = state.withLock { state in
            if state.closed == nil { state.listeners[method, default: [:]][id] = listener }
            return state.closed
        }
        if let closed { listener(.failure(closed)) }
        return values
    }

    // --- [TRANSPORT]

    private func drain(write: @escaping @Sendable (Data) async throws -> Void) async {
        for await item in outgoing {
            if let closed = state.withLock({ state in state.closed }) {
                item.sent.yield(.failure(closed))
                continue
            }
            let outcome = await Result { try await write(item.data) }.mapError { error in failure(RPCFailure(subject: item.subject, cause: error)) }
            item.sent.yield(outcome)
        }
    }

    private func read(_ lines: sending some AsyncSequence<Data, any Error>, handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(RPCError) -> JSONValue) async {
        let ending = await withDiscardingTaskGroup { group in
            defer { group.cancelAll() }
            do {
                for try await request in lines.compactMap(receive) {
                    group.addTask { await self.answer(request, handler: handler) }
                }
                return RPCFailure(subject: "connection", reason: .closed)
            } catch {
                return RPCFailure(subject: "connection", cause: error)
            }
        }
        finish(failure(ending))
    }

    private func receive(_ line: Data) throws -> (id: JSONValue, method: String, params: JSONValue?)? {
        let message = try decoder.decode(Message<JSONValue, RPCError>.self, from: line)
        switch (message.id, message.method) {
            case (.some(let id), .some(let method)): return isClosed ? nil : (id, method, message.params)
            case (.some(let id), .none): state.withLock { state in state.calls.removeValue(forKey: id) }?.yield(.success(line))
            case (.none, .some(let name)):
                let listeners = Method(rawValue: name).map { method in state.withLock { state in Array(state.listeners[method, default: [:]].values) } } ?? []
                for listener in listeners { listener(.success(line)) }
            case (.none, .none):
                if let error = message.error { finish(failure(RPCFailure(subject: "connection", reason: .refused(error)))) }
        }
        return nil
    }

    private func answer(
        _ request: (id: JSONValue, method: String, params: JSONValue?),
        handler: @Sendable (_ method: String, _ params: JSONValue?) async throws(RPCError) -> JSONValue,
    ) async {
        let reply: Message<JSONValue, RPCError> =
            switch await Result(catching: { () async throws(RPCError) -> JSONValue in try await handler(request.method, request.params) }) {
                case .success(let result): Message(id: request.id, result: result)
                case .failure(let error): Message(id: request.id, error: error)
            }
        do { try await send(reply, subject: request.method) } catch { finish(error) }
    }

    private func send(_ message: Message<some Encodable & Sendable, some Encodable & Sendable>, subject: String) async throws(Failure) {
        if let closed = state.withLock({ state in state.closed }) { throw closed }
        let line: Data = try Result { try JSONLines.encode(message, using: encoder) }.mapError { error in failure(RPCFailure(subject: subject, cause: error)) }.get()
        let (results, sent) = AsyncStream<Result<Void, Failure>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        await outgoing.send(Outgoing(data: line, subject: subject, sent: sent))
        let outcome =
            await results.first { _ in true }
            ?? .failure(state.withLock { state in state.closed } ?? failure(RPCFailure(subject: subject, reason: Task.isCancelled ? .cancelled : .closed)))
        try outcome.get()
    }

    private func finish(_ ending: Failure) {
        let taken = state.withLock { state in state.closed == nil ? exchange(&state, with: State(closed: ending)) : State() }
        outgoing.finish()
        for reply in taken.calls.values {
            reply.yield(.failure(ending))
            reply.finish()
        }
        for listener in taken.listeners.values.flatMap(\.values) { listener(.failure(ending)) }
        for end in taken.endings.values {
            end.yield(ending)
            end.finish()
        }
    }
}
