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
        var calls: [JSONValue: AsyncStream<Result<Data, RPCFailure>>.Continuation] = [:]
        var listeners: [Method: [UUID: @Sendable (Result<Data, RPCFailure>) -> Void]] = [:]
        var endings: [UUID: AsyncStream<RPCFailure>.Continuation] = [:]
        var writing: Outgoing?
        var closed: RPCFailure?
    }

    private final class Outgoing: Sendable {
        private enum Phase: Equatable {
            case waiting, writing, retired
        }

        private let phase = Mutex(Phase.waiting)
        let data: Data
        let subject: String
        let receipt: AsyncStream<Result<Void, RPCFailure>>
        let sent: AsyncStream<Result<Void, RPCFailure>>.Continuation

        init(data: Data, subject: String) {
            (self.data, self.subject) = (data, subject)
            (receipt, sent) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(1))
        }

        func begin() -> Bool {
            phase.withLock { phase in
                guard phase == .waiting else { return false }
                phase = .writing
                return true
            }
        }

        func retire() -> RPCFailure.Delivery {
            phase.withLock { phase in
                guard phase != .writing else { return .mayHaveReachedPeer }
                phase = .retired
                return .notSent
            }
        }

        func complete(_ result: Result<Void, RPCFailure>) {
            sent.yield(result)
            sent.finish()
        }
    }

    private let outgoing = AsyncChannel<Outgoing>()
    private let timeout: Duration
    private let failure: @Sendable (RPCFailure) -> Failure
    private let state: Mutex<State> = Mutex(State())
    private let encoder = JSONLines.encoder()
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
        let value = await withTaskCancellationHandler {
            await body(connection)
        } onCancel: {
            connection.finish(RPCFailure(subject: "connection", reason: .cancelled))
        }
        connection.finish(RPCFailure(subject: "connection", reason: .closed))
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
                let lines = JSONLines.chunks(execution.standardOutput.map(Data.init(buffer:)), maxBytes: maxLineBytes)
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
        let (ends, end) = AsyncStream<RPCFailure>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let id = UUID()
        end.onTermination = { [weak self] _ in self?.state.withLock { state in state.endings[id] = nil } }
        state.withLock { state in
            if let closed = state.closed { end.yield(closed) } else { state.endings[id] = end }
        }
        return failure(await ends.first { _ in true } ?? RPCFailure(subject: "connection", reason: .cancelled))
    }

    // --- [REQUESTS]

    @discardableResult
    package func request<Value: Decodable & Sendable>(
        _ method: Method,
        params: (some Encodable & Sendable)? = Never?.none,
        returning _: Value.Type = JSONValue.self,
    ) async throws(Failure) -> Value {
        let (subject, id): (String, JSONValue) = (method.rawValue, .string(UUID().uuidString))
        let outgoing = try Result(catching: { () throws(RPCFailure) in try encode(Message<_, Never>(.call(id: id, method: subject, params: params)), subject: subject) })
            .mapError(failure).get()
        let (replies, reply) = AsyncStream<Result<Data, RPCFailure>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        if let closed = state.withLock({ state -> RPCFailure? in
            if let closed = state.closed { return closed }
            state.calls[id] = reply
            return nil
        }) {
            throw failure(RPCFailure(subject: subject, reason: closed.reason, delivery: .notSent))
        }
        defer { state.withLock { state in state.calls[id] = nil } }
        return try await withinDeadline(sending: outgoing) { [decoder] () async throws(RPCFailure) in
            let line = try await (replies.first { _ in true } ?? .failure(RPCFailure(subject: subject, reason: .cancelled))).get()
            let answer = try Result { try decoder.decode(Message<Value, RPCError>.self, from: line) }
                .mapError { error in RPCFailure(subject: subject, cause: error, classifiedBy: RPCFailure.Reason.decodingFailed) }.get()
            switch answer.body {
                case .result(_, let value, false): return value
                case .failure(_, let refusal): throw RPCFailure(subject: subject, reason: .refused(refusal))
                case .result, .call:
                    let error = DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: "Expected a complete unary RPC response"))
                    throw RPCFailure(subject: subject, cause: error, classifiedBy: RPCFailure.Reason.decodingFailed)
            }
        }
    }

    package func notify(_ method: Method, params: (some Encodable & Sendable)? = Never?.none) async throws(Failure) {
        let subject = method.rawValue
        let outgoing = try Result(catching: { () throws(RPCFailure) in try encode(Message<_, Never>(.call(id: nil, method: subject, params: params)), subject: subject) })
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
        let listener: @Sendable (Result<Data, RPCFailure>) -> Void = { [decoder, failure] received in
            switch received {
                case .success(let line):
                    value.yield(
                        Result { () throws -> Value in
                            let message = try decoder.decode(Message<Value, RPCError>.self, from: line)
                            guard case .call(nil, _, let params) = message.body else {
                                throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: "Expected an RPC notification"))
                            }
                            return try params ?? decoder.decode(Value.self, from: Data("null".utf8))
                        }
                        .mapError { error in failure(RPCFailure(subject: method.rawValue, cause: error, classifiedBy: RPCFailure.Reason.decodingFailed)) }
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
                finish(RPCFailure(subject: item.subject, cause: error))
                return
            }
            state.withLock { state in state.writing = nil }
            item.complete(.success(()))
        }
    }

    private func read(_ lines: sending some AsyncSequence<Data, any Error>, handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(RPCError) -> JSONValue) async {
        await withDiscardingTaskGroup { group in
            defer { group.cancelAll() }
            let ending: RPCFailure
            do {
                for try await line in lines {
                    if let request = try receive(line) {
                        group.addTask { await self.answer(request, handler: handler) }
                    }
                    if isClosed { break }
                }
                ending = RPCFailure(subject: "connection", reason: Task.isCancelled ? .cancelled : .closed)
            } catch let refusal as RPCFailure {
                ending = refusal
            } catch let overflow as JSONLines.Overflow {
                ending = RPCFailure(subject: "connection", cause: overflow, classifiedBy: RPCFailure.Reason.decodingFailed)
            } catch {
                ending = RPCFailure(subject: "connection", cause: error)
            }
            finish(ending)
        }
    }

    private func receive(_ line: Data) throws(RPCFailure) -> (id: JSONValue, method: String, params: JSONValue?)? {
        let message = try Result { try JSONLines.decode(Message<JSONValue, RPCError>.self, from: line, using: decoder) }
            .mapError { error in RPCFailure(subject: "connection", cause: error, classifiedBy: RPCFailure.Reason.decodingFailed) }.get()
        switch message.body {
            case .call(let id?, let method, let params): return isClosed ? nil : (id, method, params)
            case .result(let id, _, _), .failure(let id?, _): state.withLock { state in state.calls.removeValue(forKey: id) }?.yield(.success(line))
            case .call(nil, let name, _):
                let listeners = Method(rawValue: name).map { method in state.withLock { state in Array(state.listeners[method, default: [:]].values) } } ?? []
                for listener in listeners { listener(.success(line)) }
            case .failure(nil, let error): finish(RPCFailure(subject: "connection", reason: .refused(error)))
        }
        return nil
    }

    private func answer(
        _ request: (id: JSONValue, method: String, params: JSONValue?),
        handler: @Sendable (_ method: String, _ params: JSONValue?) async throws(RPCError) -> JSONValue,
    ) async {
        let reply: Message<JSONValue, RPCError> =
            switch await Result(catching: { () async throws(RPCError) -> JSONValue in try await handler(request.method, request.params) }) {
                case .success(let result): Message(.result(id: request.id, value: result, chunk: false))
                case .failure(let error): Message(.failure(id: request.id, error: error))
            }
        do {
            try await send(encode(reply, subject: request.method))
        } catch {
            if !Task.isCancelled { finish(error) }
        }
    }

    private func encode(_ message: Message<some Encodable & Sendable, some Encodable & Sendable>, subject: String) throws(RPCFailure) -> Outgoing {
        let line: Data = try Result { try JSONLines.encode(message, using: encoder) }
            .mapError { error in RPCFailure(subject: subject, cause: error, classifiedBy: RPCFailure.Reason.encodingFailed, delivery: .notSent) }.get()
        return Outgoing(data: line, subject: subject)
    }

    private func withinDeadline<Value: Sendable>(
        sending item: Outgoing,
        _ receive: @escaping @Sendable () async throws(RPCFailure) -> Value,
    ) async throws(Failure) -> Value {
        do {
            return try await Task.withTimeout(timeout, expired: RPCFailure(subject: item.subject, reason: .timedOut(timeout)), clock: ContinuousClock()) { () async throws(RPCFailure) in
                try await self.send(item)
                return try await receive()
            }
        } catch {
            throw failure(RPCFailure(subject: item.subject, reason: error.reason, delivery: item.retire()))
        }
    }

    private func send(_ item: Outgoing) async throws(RPCFailure) {
        let result = await withTaskCancellationHandler {
            await outgoing.send(item)
            if let closed = state.withLock({ state in state.closed }) { item.complete(.failure(closed)) }
            return await item.receipt.first { _ in true } ?? .failure(RPCFailure(subject: item.subject, reason: .cancelled))
        } onCancel: {
            _ = item.retire()
        }
        try result.get()
    }

    private func finish(_ ending: RPCFailure) {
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
