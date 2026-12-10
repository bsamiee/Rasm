internal import AsyncAlgorithms
internal import Concurrency
package import Encoding
internal import Errors
package import Foundation
package import Subprocess
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

package final class RPCConnection<Method: RawRepresentable<String> & Hashable & Sendable, Failure: Error>: Sendable {
    // --- [STATE]

    private struct State {
        var calls: [JSONValue: Deferred<Result<Data, RPCError>>] = [:]
        var listeners: [Method: [UInt64: @Sendable (Result<Data, RPCError>) -> Void]] = [:]
        var nextListenerID: UInt64 = 0
        var writing: Outgoing?
        var closed: RPCError?
    }

    private final class Outgoing: Sendable {
        private let cancelled = Atomic<Bool>(false)
        let data: Data
        let subject: String
        let receipt = Deferred<Result<Void, RPCError>>()

        init(data: Data, subject: String) {
            (self.data, self.subject) = (data, subject)
        }

        var isCancelled: Bool { cancelled.load(ordering: .acquiring) }

        func cancel() { cancelled.store(true, ordering: .releasing) }
    }

    private let outgoing = AsyncChannel<Outgoing>()
    private let timeout: Duration
    private let clock: any Clock<Duration>
    private let failure: @Sendable (RPCError) -> Failure
    private let state: Mutex<State> = Mutex(State())
    private let closed = Deferred<RPCError>()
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
        do {
            let result = try await Subprocess.run(configuration, input: .inputWriter, output: .sequence, error: .discarded) { execution in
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
            return (result.terminationStatus, result.closureResult)
        } catch {
            throw failure(RPCError(subject: "\(configuration.executable)", cause: error))
        }
    }

    package var isClosed: Bool { state.withLock { state in state.closed != nil } }

    package func waitUntilClosed() async -> Failure {
        do {
            return failure(try await closed.wait())
        } catch {
            return failure(RPCError(subject: "connection", reason: .cancelled))
        }
    }

    // --- [REQUESTS]

    @discardableResult
    package func request<Value: Decodable & Sendable>(
        _ method: Method,
        params: (some Encodable & Sendable)? = Never?.none,
        returning _: Value.Type = JSONValue.self,
    ) async throws(Failure) -> Value {
        let (subject, id): (String, JSONValue) = (method.rawValue, .string(UUID().uuidString))
        do throws(RPCError) {
            let outgoing = try encode(Message<_, Never>(.call(id: id, method: subject, params: params)), subject: subject)
            let reply = Deferred<Result<Data, RPCError>>()
            if let closed = state.withLock({ state -> RPCError? in
                guard state.closed == nil else { return state.closed }
                state.calls[id] = reply
                return nil
            }) {
                throw RPCError(subject: subject, reason: closed.reason)
            }
            defer { state.withLock { state in state.calls[id] = nil } }
            return try await withinDeadline(sending: outgoing) { [decoder] () async throws(RPCError) in
                let line = try await Self.wait(on: reply, subject: subject)
                let answer = try Self.decode(Message<Value, JSONRPCError>.self, from: line, using: decoder, subject: subject)
                switch answer.body {
                    case .result(_, let value, false): return value
                    case .failure(_, let refusal): throw RPCError(subject: subject, reason: .refused(refusal))
                    case .result, .call:
                        let error = DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: "Expected a complete unary RPC response"))
                        throw RPCError(subject: subject, cause: error, classifiedBy: RPCReason.decodingFailed)
                }
            }
        } catch {
            throw failure(error)
        }
    }

    package func notify(_ method: Method, params: (some Encodable & Sendable)? = Never?.none) async throws(Failure) {
        let subject = method.rawValue
        do throws(RPCError) {
            let outgoing = try encode(Message<_, Never>(.call(id: nil, method: subject, params: params)), subject: subject)
            try await withinDeadline(sending: outgoing) {}
        } catch {
            throw failure(error)
        }
    }

    // --- [NOTIFICATIONS]

    package func subscribe<Value: Decodable & Sendable>(
        _ method: Method,
        to _: Value.Type,
        bufferingPolicy: AsyncStream<Result<Value, Failure>>.Continuation.BufferingPolicy = .unbounded,
    ) -> AsyncStream<Result<Value, Failure>> {
        let (values, value) = AsyncStream<Result<Value, Failure>>.makeStream(bufferingPolicy: bufferingPolicy)
        let id = state.withLock { state in
            defer { state.nextListenerID += 1 }
            return state.nextListenerID
        }
        let listener: @Sendable (Result<Data, RPCError>) -> Void = { [decoder, failure] received in
            switch received {
                case .success(let line):
                    do {
                        let message = try decoder.decode(Message<Value, JSONRPCError>.self, from: line)
                        guard case .call(nil, _, let params) = message.body else {
                            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: "Expected an RPC notification"))
                        }
                        value.yield(.success(try params ?? decoder.decode(Value.self, from: Data("null".utf8))))
                    } catch {
                        value.yield(.failure(failure(RPCError(subject: method.rawValue, cause: error, classifiedBy: RPCReason.decodingFailed))))
                    }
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
                    guard state.closed == nil, !item.isCancelled else { return false }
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
            item.receipt.resolve(.success(()))
        }
    }

    private func read(
        _ lines: sending some AsyncSequence<Data, any Error>,
        handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(JSONRPCError) -> JSONValue,
    ) async {
        await withDiscardingTaskGroup { group in
            defer { group.cancelAll() }
            let ending: RPCError
            do {
                for try await line in lines {
                    if let request = try receive(line) {
                        group.addTask { await self.answer(request, handler: handler) }
                    }
                    if isClosed { break }
                }
                ending = RPCError(subject: "connection", reason: Task.isCancelled ? .cancelled : .closed)
            } catch let refusal as RPCError {
                ending = refusal
            } catch let overflow as LineOverflowError {
                ending = RPCError(subject: "connection", cause: overflow, classifiedBy: RPCReason.decodingFailed)
            } catch {
                ending = RPCError(subject: "connection", cause: error)
            }
            finish(ending)
        }
    }

    private func receive(_ line: Data) throws(RPCError) -> (id: JSONValue, method: String, params: JSONValue?)? {
        let message = try Self.decode(Message<JSONValue, JSONRPCError>.self, from: line, using: decoder, subject: "connection")
        switch message.body {
            case .call(let id?, let method, let params):
                return isClosed ? nil : (id, method, params)
            case .result(let id, _, _), .failure(let id?, _):
                state.withLock { state in state.calls.removeValue(forKey: id) }?.resolve(.success(line))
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
        let reply: Message<JSONValue, JSONRPCError>
        do throws(JSONRPCError) {
            reply = Message(.result(id: request.id, value: try await handler(request.method, request.params), chunk: false))
        } catch {
            reply = Message(.failure(id: request.id, error: error))
        }
        do throws(RPCError) {
            try await send(encode(reply, subject: request.method))
        } catch  where !Task.isCancelled {
            finish(error)
        } catch {
            return
        }
    }

    private func encode(_ message: Message<some Encodable & Sendable, some Encodable & Sendable>, subject: String) throws(RPCError) -> Outgoing {
        do {
            return Outgoing(data: try JSONLines.encode(message, using: encoder), subject: subject)
        } catch {
            throw RPCError(subject: subject, cause: error, classifiedBy: RPCReason.encodingFailed)
        }
    }

    private static func decode<Value: Decodable>(_ type: Value.Type, from line: Data, using decoder: JSONDecoder, subject: String) throws(RPCError) -> Value {
        do {
            return try JSONLines.decode(type, from: line, using: decoder)
        } catch {
            throw RPCError(subject: subject, cause: error, classifiedBy: RPCReason.decodingFailed)
        }
    }

    private static func wait<Value: Sendable>(on deferred: Deferred<Result<Value, RPCError>>, subject: String) async throws(RPCError) -> Value {
        do {
            return try await deferred.wait().get()
        } catch let error as RPCError {
            throw error
        } catch {
            throw RPCError(subject: subject, cause: error)
        }
    }

    private func withinDeadline<Value: Sendable>(
        sending item: Outgoing,
        _ receive: @escaping @Sendable () async throws(RPCError) -> Value,
    ) async throws(RPCError) -> Value {
        let timeout = timeout
        let clock = clock
        do throws(RPCError) {
            return try await Task.withTimeout(timeout, expired: RPCError(subject: item.subject, reason: .timedOut(timeout)), clock: clock) { () async throws(RPCError) in
                try await self.send(item)
                return try await receive()
            }
        } catch {
            item.cancel()
            throw RPCError(subject: item.subject, reason: error.reason)
        }
    }

    private func send(_ item: Outgoing) async throws(RPCError) {
        try await withTaskCancellationHandler { () async throws(RPCError) in
            await outgoing.send(item)
            if let closed = state.withLock({ state in state.closed }) { item.receipt.resolve(.failure(closed)) }
            try await Self.wait(on: item.receipt, subject: item.subject)
        } onCancel: {
            item.cancel()
        }
    }

    private func finish(_ ending: RPCError) {
        guard let taken = state.withLock({ state in state.closed == nil ? exchange(&state, with: State(closed: ending)) : nil }) else { return }
        outgoing.finish()
        taken.writing?.receipt.resolve(.failure(ending))
        for reply in taken.calls.values {
            reply.resolve(.failure(ending))
        }
        for listener in taken.listeners.values.flatMap(\.values) { listener(.failure(ending)) }
        closed.resolve(ending)
    }
}
