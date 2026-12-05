import AsyncAlgorithms
package import CasePaths
import Encoding
package import Foundation
import OTelSemanticConventions
import Synchronization
import Tracing
import W3CTraceContext

// --- [TYPES] ---------------------------------------------------------------------------

private enum ControlMessage: String {
    case interrupt = "@effect/rpc/Interrupt"
    case ack = "@effect/rpc/Ack"
}

// --- [MODELS] --------------------------------------------------------------------------

private struct TraceContextCarrier: Extractor {
    func extract(key: String, from carrier: [String: String]) -> String? { carrier[key] }
}

// --- [SERVICES] ------------------------------------------------------------------------

package enum RPCServer {
    @CasePathable
    package enum Response: Sendable {
        case value((any Encodable & Sendable)?)
        case stream(any AsyncSequence<any Encodable & Sendable, Never> & Sendable)
    }

    package static func serve<Request: Decodable & Sendable>(
        reading lines: @autoclosure @escaping @Sendable () -> any AsyncSequence<Data, any Error>,
        writing write: @escaping @Sendable (Data) async throws -> Void,
        onDrop: @escaping @Sendable (RPCFailure) -> Void,
        _ perform: @escaping @Sendable (Request) async throws -> Response,
    ) async throws(RPCFailure) {
        let runner = Runner(perform: perform, onDrop: onDrop)
        let ended = await withTaskGroup(of: Result<Void, any Error>.self) { group in
            group.addTask {
                await withTaskCancellationShield {
                    defer { runner.output.finish() }
                    return await Result { try await runner.output.reduce(()) { _, line in try await write(line) } }
                }
            }
            group.addTask {
                let read = await Result { try await lines().reduce(()) { _, line in runner.receive(line) } }
                await runner.close()
                runner.output.finish()
                return read
            }
            defer { group.cancelAll() }
            return await group.first { ending in
                switch ending {
                    case .failure: true
                    case .success: false
                }
            }
        }
        if case .failure(let error)? = ended { throw RPCFailure(subject: "connection", cause: error) }
    }
}

private final class Runner<Request: Decodable & Sendable>: Sendable {
    // --- [STATE]

    private struct Call: Sendable {
        let task: Task<Void, Never>
        let acks: AsyncStream<Void>.Continuation

        func interrupt() {
            acks.finish()
            task.cancel()
        }
    }

    let output = AsyncChannel<Data>()
    private let encoder = JSONLines.encoder
    private let decoder = JSONDecoder()
    private let perform: @Sendable (Request) async throws -> RPCServer.Response
    private let onDrop: @Sendable (RPCFailure) -> Void
    private let state = Mutex<(running: [JSONValue: Call], closed: Bool)>(([:], false))

    init(perform: @escaping @Sendable (Request) async throws -> RPCServer.Response, onDrop: @escaping @Sendable (RPCFailure) -> Void) {
        (self.perform, self.onDrop) = (perform, onDrop)
    }

    // --- [CALLS]

    func receive(_ line: Data) {
        let message: Message<JSONValue, JSONValue>
        do { message = try decoder.decode(Message<JSONValue, JSONValue>.self, from: line) } catch {
            onDrop(RPCFailure(subject: "connection", cause: error))
            return
        }
        let target: JSONValue? = if case .object(let fields)? = message.params { fields["requestId"] } else { nil }
        switch (message.id, message.method, message.method.flatMap(ControlMessage.init(rawValue:)), target) {
            case (_, _, .interrupt, .some(let target)): state.withLock { state in state.running[target] }?.interrupt()
            case (_, _, .ack, .some(let target)): state.withLock { state in state.running[target] }?.acks.yield()
            case (.some(let id), .some(let method), .none, _):
                state.withLock { state in
                    guard !state.closed, state.running[id] == nil else { return }
                    let (acks, ack) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                    state.running[id] = Call(task: Task { await self.answer(id, method, message, acknowledged: acks) }, acks: ack)
                }
            case (_, _, .some, .none), (.none, _, .none, _), (.some, .none, .none, _): break
        }
    }

    func close() async {
        let calls = state.withLock { state in
            state.closed = true
            return Array(state.running.values)
        }
        for call in calls { call.interrupt() }
        for call in calls { await call.task.value }
    }

    // --- [ANSWERS]

    private func answer(_ id: JSONValue, _ method: String, _ message: Message<JSONValue, JSONValue>, acknowledged acks: AsyncStream<Void>) async {
        let context = traceContext(for: message)
        let decoded = decodeRequest(message.params, method: method)
        let outcome = await Result { () async throws -> RPCServer.Response in
            try await withSpan(method, context: context, ofKind: .server) { span in
                span.attributes.rpc.system.name = .init(rawValue: "jsonrpc")
                span.attributes.rpc.method = method
                span.attributes.jsonrpc.protocol.version = message.jsonrpc?.rawValue
                span.attributes.jsonrpc.request.id =
                    switch id {
                        case .string(let text): text
                        case .integer(let integer): integer.description
                        case .number(let number): Int64(exactly: number)?.description ?? number.description
                        case .null, .bool, .array, .object: nil
                    }
                return try await perform(try decoded.get())
            }
        }
        .mapError { error in error as? AggregateError<Reason> ?? AggregateError(failing: error) }
        switch outcome {
            case .success(.value(let value)): await send(id, answering: method) { try value.map { value in try encodeResult(id, value) } ?? encodeResult(id, JSONValue.null) }
            case .success(.stream(let chunks)): await stream(id, method: method, chunks: chunks, acks: acks)
            case .failure(let cause): await send(id, answering: method) { try encodeExit(id, cause) }
        }
        state.withLock { state in state.running[id] = nil }
    }

    private func traceContext(for message: Message<JSONValue, JSONValue>) -> InstrumentationContext {
        var context = InstrumentationContext.current ?? .topLevel
        guard let trace = message.traceId, let span = message.spanId else { return context }
        let flags: TraceFlags = message.sampled == false ? [] : .sampled
        if case .success(let parsed) = Result(catching: { try TraceContext(traceParentHeaderValue: "00-\(trace)-\(span)-\(flags)") }) {
            InstrumentationSystem.instrument.extract(["traceparent": parsed.traceParentHeaderValue], into: &context, using: TraceContextCarrier())
        }
        return context
    }

    private func decodeRequest(_ params: JSONValue?, method: String) -> Result<Request, AggregateError<Reason>> {
        do {
            return .success(try JSONValue.object([method: params ?? .object([:])]).decode(Request.self))
        } catch let error as DecodingError {
            let (path, key): ([any CodingKey], (any CodingKey)?) =
                switch error {
                    case .keyNotFound(let missing, let stated): (stated.codingPath, missing)
                    case .typeMismatch(_, let stated), .valueNotFound(_, let stated), .dataCorrupted(let stated): (stated.codingPath, nil)
                    @unknown default: ([], nil)
                }
            let keys: [any CodingKey] = Array(path.dropFirst()) + [key].compactMap(\.self)
            let subject: String = ([method] + keys.map(\.stringValue)).joined(separator: ".")
            return .failure(AggregateError(first: .fail(RPCFailure(subject: subject, reason: .malformed(error as NSError)))))
        } catch {
            return .failure(AggregateError(first: .die(error)))
        }
    }

    private func stream(_ id: JSONValue, method: String, chunks: any AsyncSequence<any Encodable & Sendable, Never> & Sendable, acks: AsyncStream<Void>) async {
        guard !state.withLock({ state in state.closed }) else { return }
        var acknowledgements = acks.makeAsyncIterator()
        let interrupted = await chunks.contains { chunk in
            await send(id, answering: method) { try encodeResult(id, chunk, chunk: true) }
            return await acknowledgements.next() == nil
        }
        if !interrupted, !Task.isCancelled { await send(id, answering: method) { try encodeResult(id, JSONValue.null) } }
    }

    private func send(_ id: JSONValue, answering method: String, _ line: () throws -> Data) async {
        do { await output.send(try line()) } catch {
            do { await output.send(try encodeExit(id, AggregateError(first: .die(error)))) } catch { onDrop(RPCFailure(subject: method, cause: error)) }
        }
    }

    private func encodeResult(_ id: JSONValue, _ value: some Encodable & Sendable, chunk: Bool = false) throws -> Data {
        try chunk
            ? JSONLines.encode(Message<_, Never>(id: id, chunk: true, result: [value]), using: encoder)
            : JSONLines.encode(Message<_, Never>(id: id, result: value), using: encoder)
    }

    private func encodeExit(_ id: JSONValue, _ reasons: AggregateError<Reason>) throws -> Data {
        try JSONLines.encode(Message<Never, Cause>(id: id, error: Cause(reasons: reasons)), using: encoder)
    }
}
