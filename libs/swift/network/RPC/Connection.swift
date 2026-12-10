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
        var calls: [JSONValue: AsyncStream<Result<Data, RPCError>>.Continuation] = [:]
        var listeners: [Method: [UUID: @Sendable (Result<Data, RPCError>) -> Void]] = [:]
        var endings: [UUID: AsyncStream<RPCError>.Continuation] = [:]
        var writing: Outgoing?
        var closed: RPCError?
    }

    private final class Outgoing: Sendable {
        private enum Phase: UInt8, AtomicRepresentable {
            case waiting, writing, retired
        }

        private let phase = Atomic<Phase>(.waiting)
        let data: Data
        let subject: String
        let receipt: AsyncStream<Result<Void, RPCError>>
        let sent: AsyncStream<Result<Void, RPCError>>.Continuation

        init(data: Data, subject: String) {
            (self.data, self.subject) = (data, subject)
            (receipt, sent) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(1))
        }

        func begin() -> Bool {
            phase.compareExchange(expected: .waiting, desired: .writing, ordering: .acquiringAndReleasing).exchanged
        }

        func retire() -> RPCError.Delivery {
            phase.compareExchange(expected: .waiting, desired: .retired, ordering: .acquiringAndReleasing).original == .writing
                ? .mayHaveReachedPeer
                : .notSent
        }

        func complete(_ result: Result<Void, RPCError>) {
            sent.yield(result)
            sent.finish()
        }
    }

    private let outgoing = AsyncChannel<Outgoing>()
    private let timeout: Duration
    private let clock: any Clock<Duration>
    private let failure: @Sendable (RPCError) -> Failure
    private let state: Mutex<State> = Mutex(State())
    private let encoder = JSONLines.encoder()
    private let decoder = JSONDecoder()

    private init(
        timeout: Duration,
        clock: any Clock<Duration>,
        failure: @escaping @Sendable (RPCError) -> Failure,
    ) {
        (self.timeout, self.clock, self.failure) = (timeout, clock, failure)
    }

    // --- [LIFECYCLE]

    package static func run<Value>(
        reading lines: sending some AsyncSequence<Data, any Error>,
        writing write: @escaping @Sendable (Data) async throws -> Void,
        timeout: Duration,
        clock: some Clock<Duration> & Sendable = ContinuousClock(),
        handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(JSONRPCError) -> JSONValue,
        failure: @escaping @Sendable (RPCError) -> Failure,
        _ body: (RPCConnection) async -> Value,
    ) async -> Value {
        let connection = RPCConnection(timeout: timeout, clock: clock, failure: failure)
        async let _ = connection.drain(write: write)
        async let _ = connection.read(lines, handler: handler)
        let value = await withTaskCancellationHandler {
            await body(connection)
        } onCancel: {
            connection.finish(RPCError(subject: "connection", reason: .cancelled))
        }
        connection.finish(RPCError(subject: "connection", reason: .closed))
        return value
    }

    package static func runProcess<Value: Sendable>(
        _ configuration: Subprocess.Configuration,
        timeout: Duration,
        clock: some Clock<Duration> & Sendable = ContinuousClock(),
        maxLineBytes: Int = .max,
        handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(JSONRPCError) -> JSONValue,
        failure: @escaping @Sendable (RPCError) -> Failure,
        _ body: @escaping @Sendable (RPCConnection) async -> Value,
    ) async throws(Failure) -> (status: TerminationStatus, value: Value) {
        let result = try await Result {
            try await Subprocess.run(configuration, input: .inputWriter, output: .sequence, error: .discarded) { execution in
                let input = execution.standardInputWriter
                let lines = JSONLines.chunks(execution.standardOutput.map(Data.init(buffer:)), maxBytes: maxLineBytes)
                let value = await run(
                    reading: lines,
                    writing: { line in _ = try await input.write(line) },
                    timeout: timeout,
                    clock: clock,
                    handler: handler,
                    failure: failure,
                    body,
                )
                try await input.finish()
                return value
            }
        }
        .mapError { error in failure(RPCError(subject: "\(configuration.executable)", cause: error)) }
        .get()
        return (result.terminationStatus, result.closureResult)
    }

    package var isClosed: Bool { state.withLock { state in state.closed != nil } }

    package func waitUntilClosed() async -> Failure {
        let (ends, end) = AsyncStream<RPCError>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let id = UUID()
        end.onTermination = { [weak self] _ in self?.state.withLock { state in state.endings[id] = nil } }
        state.withLock { state in
            if let closed = state.closed { end.yield(closed) } else { state.endings[id] = end }
        }
        return failure(await ends.first { _ in true } ?? RPCError(subject: "connection", reason: .cancelled))
    }

    // --- [REQUESTS]

    @discardableResult
    package func request<Value: Decodable & Sendable>(
        _ method: Method,
        params: (some Encodable & Sendable)? = Never?.none,
        returning _: Value.Type = JSONValue.self,
    ) async throws(Failure) -> Value {
        let (subject, id): (String, JSONValue) = (method.rawValue, .string(UUID().uuidString))
        let outgoing = try Result(catching: { () throws(RPCError) in try encode(Message<_, Never>(.call(id: id, method: subject, params: params)), subject: subject) })
            .mapError(failure).get()
        let (replies, reply) = AsyncStream<Result<Data, RPCError>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        if let closed = state.withLock({ state -> RPCError? in
            if let closed = state.closed { return closed }
            state.calls[id] = reply
            return nil
        }) {
            throw failure(RPCError(subject: subject, reason: closed.reason, delivery: .notSent))
        }
        defer { state.withLock { state in state.calls[id] = nil } }
        return try await withinDeadline(sending: outgoing) { [decoder] () async throws(RPCError) in
            let line = try await (replies.first { _ in true } ?? .failure(RPCError(subject: subject, reason: .cancelled))).get()
            let answer = try Result { try decoder.decode(Message<Value, JSONRPCError>.self, from: line) }
                .mapError { error in RPCError(subject: subject, cause: error, classifiedBy: RPCError.Reason.decodingFailed) }.get()
            switch answer.body {
                case .result(_, let value, false): return value
                case .failure(_, let refusal): throw RPCError(subject: subject, reason: .refused(refusal))
                case .result, .call:
                    let error = DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: "Expected a complete unary RPC response"))
                    throw RPCError(subject: subject, cause: error, classifiedBy: RPCError.Reason.decodingFailed)
            }
        }
    }

    package func notify(_ method: Method, params: (some Encodable & Sendable)? = Never?.none) async throws(Failure) {
        let subject = method.rawValue
        let outgoing = try Result(catching: { () throws(RPCError) in try encode(Message<_, Never>(.call(id: nil, method: subject, params: params)), subject: subject) })
            .mapError(failure).get()
        try await withinDeadline(sending: outgoing) {}
    }

    // --- [NOTIFICATIONS]

    package func subscribe<Value: Decodable & Sendable>(
        _ method: Method,
        to _: Value.Type,
        bufferingPolicy: AsyncStream<Result<Value, Failure>>.Continuation.BufferingPolicy = .unbounded,
    ) -> AsyncStream<Result<Value, Failure>> {
        let (values, value) = AsyncStream<Result<Value, Failure>>.makeStream(bufferingPolicy: bufferingPolicy)
        let id = UUID()
        let listener: @Sendable (Result<Data, RPCError>) -> Void = { [decoder, failure] received in
            switch received {
                case .success(let line):
                    value.yield(
                        Result { () throws -> Value in
                            let message = try decoder.decode(Message<Value, JSONRPCError>.self, from: line)
                            guard case .call(nil, _, let params) = message.body else {
                                throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: "Expected an RPC notification"))
                            }
                            return try params ?? decoder.decode(Value.self, from: Data("null".utf8))
                        }
                        .mapError { error in failure(RPCError(subject: method.rawValue, cause: error, classifiedBy: RPCError.Reason.decodingFailed)) }
                    )
                case .failure(let ending):
                    value.yield(.failure(failure(ending)))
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

    private func drain(write: @Sendable (Data) async throws -> Void) async {
        for await item in outgoing {
            guard
                state.withLock({ state in
                    guard state.closed == nil, item.begin() else { return false }
                    state.writing = item
                    return true
                })
            else {
                continue
            }
            do {
                try await write(item.data)
            } catch {
                finish(RPCError(subject: item.subject, cause: error))
                return
            }
            state.withLock { state in state.writing = nil }
            item.complete(.success(()))
        }
    }

    private func read(
        _ lines: sending some AsyncSequence<Data, any Error>,
        handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(JSONRPCError) -> JSONValue,
    ) async {
        await withDiscardingTaskGroup { group in
            defer { group.cancelAll() }
            let outcome = await Result {
                for try await line in lines {
                    if let request = try receive(line) {
                        group.addTask { await self.answer(request, handler: handler) }
                    }
                    if isClosed { break }
                }
            }
            let ending: RPCError =
                switch outcome {
                    case .success:
                        RPCError(subject: "connection", reason: Task.isCancelled ? .cancelled : .closed)
                    case .failure(let refusal as RPCError):
                        refusal
                    case .failure(let overflow as LineOverflowError):
                        RPCError(subject: "connection", cause: overflow, classifiedBy: RPCError.Reason.decodingFailed)
                    case .failure(let error):
                        RPCError(subject: "connection", cause: error)
                }
            finish(ending)
        }
    }

    private func receive(_ line: Data) throws(RPCError) -> (id: JSONValue, method: String, params: JSONValue?)? {
        let message = try Result { try JSONLines.decode(Message<JSONValue, JSONRPCError>.self, from: line, using: decoder) }
            .mapError { error in RPCError(subject: "connection", cause: error, classifiedBy: RPCError.Reason.decodingFailed) }.get()
        switch message.body {
            case .call(let id?, let method, let params):
                return isClosed ? nil : (id, method, params)
            case .result(let id, _, _), .failure(let id?, _):
                state.withLock { state in state.calls.removeValue(forKey: id) }?.yield(.success(line))
            case .call(nil, let name, _):
                let listeners = Method(rawValue: name).map { method in state.withLock { state in Array(state.listeners[method, default: [:]].values) } } ?? []
                for listener in listeners { listener(.success(line)) }
            case .failure(nil, let error):
                finish(RPCError(subject: "connection", reason: .refused(error)))
        }
        return nil
    }

    private func answer(
        _ request: (id: JSONValue, method: String, params: JSONValue?),
        handler: @Sendable (_ method: String, _ params: JSONValue?) async throws(JSONRPCError) -> JSONValue,
    ) async {
        let reply: Message<JSONValue, JSONRPCError> =
            switch await Result(catching: { () async throws(JSONRPCError) -> JSONValue in try await handler(request.method, request.params) }) {
                case .success(let result): Message(.result(id: request.id, value: result, chunk: false))
                case .failure(let error): Message(.failure(id: request.id, error: error))
            }
        if case .failure(let error) = await Result(catching: { () async throws(RPCError) in try await send(encode(reply, subject: request.method)) }), !Task.isCancelled {
            finish(error)
        }
    }

    private func encode(_ message: Message<some Encodable & Sendable, some Encodable & Sendable>, subject: String) throws(RPCError) -> Outgoing {
        let line: Data = try Result { try JSONLines.encode(message, using: encoder) }
            .mapError { error in RPCError(subject: subject, cause: error, classifiedBy: RPCError.Reason.encodingFailed, delivery: .notSent) }.get()
        return Outgoing(data: line, subject: subject)
    }

    private func withinDeadline<Value: Sendable>(
        sending item: Outgoing,
        _ receive: @escaping @Sendable () async throws(RPCError) -> Value,
    ) async throws(Failure) -> Value {
        let timeout = timeout
        let clock = clock
        do {
            return try await Task.race(
                { () async throws(RPCError) in
                    try await self.send(item)
                    return try await receive()
                },
                until: {
                    switch await Result(catching: { try await clock.sleep(for: timeout) }) {
                        case .success: .failure(RPCError(subject: item.subject, reason: .timedOut(timeout)))
                        case .failure: nil
                    }
                },
            )
        } catch {
            throw failure(RPCError(subject: item.subject, reason: error.reason, delivery: item.retire()))
        }
    }

    private func send(_ item: Outgoing) async throws(RPCError) {
        let result = await withTaskCancellationHandler {
            await outgoing.send(item)
            if let closed = state.withLock({ state in state.closed }) { item.complete(.failure(closed)) }
            return await item.receipt.first { _ in true } ?? .failure(RPCError(subject: item.subject, reason: .cancelled))
        } onCancel: {
            _ = item.retire()
        }
        try result.get()
    }

    private func finish(_ ending: RPCError) {
        let taken = state.withLock { state in state.closed == nil ? exchange(&state, with: State(closed: ending)) : State() }
        outgoing.finish()
        taken.writing?.complete(.failure(ending))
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
