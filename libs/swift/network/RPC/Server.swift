import AsyncAlgorithms
package import CasePaths
import Encoding
import Errors
package import Foundation
import OTelSemanticConventions
import Synchronization
import Tracing
import W3CTraceContext

// --- [MODELS] --------------------------------------------------------------------------

private struct TraceContextCarrier: Extractor {
    func extract(key: String, from carrier: [String: String]) -> String? { carrier[key] }
}

private struct ChunkValues: Encodable, Sendable {
    let values: [any Encodable & Sendable]

    func encode(to encoder: any Encoder) throws {
        var listed = encoder.unkeyedContainer()
        for value in values { try listed.encode(value) }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package enum RPCServer {
    @CasePathable
    package enum Response: Sendable {
        case value((any Encodable & Sendable)?)
        case stream(any AsyncSequence<any Encodable & Sendable, Never> & Sendable)
        case chunks(any AsyncSequence<[any Encodable & Sendable], Never> & Sendable)
    }

    package static func serve<Request: Decodable & Sendable>(
        reading lines: @autoclosure @escaping @Sendable () -> any AsyncSequence<Data, any Error>,
        writing write: @escaping @Sendable (Data) async throws -> Void,
        maxConcurrentCalls: Int? = nil,
        onDrop: @escaping @Sendable (RPCError) -> Void,
        _ perform: @escaping @Sendable (Request) async throws -> Response,
    ) async throws(RPCError) {
        let runner = Runner(maxConcurrentCalls: maxConcurrentCalls, perform: perform, onDrop: onDrop)
        let ended = await withTaskGroup(of: Result<Void, RPCError>.self) { group in
            group.addTask {
                defer { runner.output.finish() }
                do {
                    for await line in runner.output { try await write(line) }
                    return .success(())
                } catch {
                    return .failure(RPCError(subject: "connection", cause: error))
                }
            }
            group.addTask {
                let read = await Result { try await lines().reduce(()) { _, line in await runner.receive(line) } }
                if case .failure = read { runner.output.finish() }
                await runner.close()
                runner.output.finish()
                return read.mapError { error in
                    let classify = error is LineOverflowError ? RPCError.Reason.decodingFailed : RPCError.Reason.transport
                    return RPCError(subject: "connection", cause: error, classifiedBy: classify)
                }
            }
            defer { group.cancelAll() }
            return await group.first { ending in
                if case .failure = ending { true } else { false }
            }
        }
        if let ended { try ended.get() }
    }
}

private final class Runner<Request: Decodable & Sendable>: Sendable {
    // --- [STATE]

    private struct Call: Sendable {
        let task: Task<Void, Never>
        let acks: AsyncStream<Void>.Continuation
        var clientInterrupted = false

        func interrupt() {
            task.cancel()
            acks.finish()
        }
    }

    let output = AsyncChannel<Data>()
    private let encoder = JSONLines.encoder()
    private let decoder = JSONDecoder()
    private let maxConcurrentCalls: Int?
    private let perform: @Sendable (Request) async throws -> RPCServer.Response
    private let onDrop: @Sendable (RPCError) -> Void
    private let state = Mutex<(running: [JSONValue: Call], closed: Bool)>(([:], false))

    init(
        maxConcurrentCalls: Int?,
        perform: @escaping @Sendable (Request) async throws -> RPCServer.Response,
        onDrop: @escaping @Sendable (RPCError) -> Void,
    ) {
        (self.maxConcurrentCalls, self.perform, self.onDrop) = (maxConcurrentCalls, perform, onDrop)
    }

    // --- [CALLS]

    func receive(_ line: Data) async {
        let incoming: Incoming<Request>
        switch Result(catching: { try JSONLines.decode(Incoming<Request>.self, from: line, using: decoder) }) {
            case .success(let decoded):
                incoming = decoded
            case .failure(let error):
                onDrop(RPCError(subject: "connection", cause: error, classifiedBy: RPCError.Reason.decodingFailed))
                return
        }
        switch incoming {
            case .interrupt(let target):
                let call = state.withLock { state in
                    state.running[target]?.clientInterrupted = true
                    return state.running[target]
                }
                call?.interrupt()
            case .ack(let target):
                state.withLock { state in state.running[target] }?.acks.yield()
            case .call(let id, let method, let trace, let request):
                let (acks, ack) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let atCapacity = state.withLock { state in
                    guard !state.closed, state.running[id] == nil else { return false }
                    if let maxConcurrentCalls, state.running.count >= maxConcurrentCalls { return true }
                    state.running[id] = Call(task: Task { await self.answer(id, method, trace, request, acknowledged: acks) }, acks: ack)
                    return false
                }
                if atCapacity {
                    await send(id, answering: method) { try encodeExit(id, RPCError(subject: method, reason: .atCapacity)) }
                }
            case .ignored:
                break
        }
    }

    func close() async {
        let calls = state.withLock { state in
            state.closed = true
            for id in state.running.keys { state.running[id]?.clientInterrupted = true }
            return Array(state.running.values)
        }
        for call in calls { call.interrupt() }
        for call in calls { await call.task.value }
    }

    // --- [ANSWERS]

    private func answer(
        _ id: JSONValue,
        _ method: String,
        _ trace: Incoming<Request>.Trace,
        _ request: Result<Request, AggregateError<Reason>>,
        acknowledged acks: AsyncStream<Void>,
    ) async {
        defer { state.withLock { state in state.running[id] = nil } }
        let context = traceContext(for: trace)
        let outcome = await Result { () async throws -> RPCServer.Response in
            try await withSpan(method, context: context, ofKind: .server) { span in
                span.attributes.rpc.system.name = .init(rawValue: "jsonrpc")
                span.attributes.rpc.method = method
                span.attributes.jsonrpc.protocol.version = trace.version
                span.attributes.jsonrpc.request.id =
                    switch id {
                        case .string(let text): text
                        case .integer(let integer): integer.description
                        case .unsignedInteger(let integer): integer.description
                        case .number(let number): Int64(exactly: number)?.description ?? number.description
                        case .null, .bool, .array, .object: nil
                    }
                try Task.checkCancellation()
                return try await perform(try request.get())
            }
        }
        switch (outcome, Task.isCancelled) {
            case (.success(.stream), true), (.success(.chunks), true):
                break
            case (_, true):
                if state.withLock({ state in state.running[id]?.clientInterrupted == true }) {
                    await withTaskCancellationShield {
                        _ = await send(id, answering: method) { try encodeExit(id, CancellationError()) }
                    }
                }
            case (.success(.value(let value)), false):
                await send(id, answering: method) { try value.map { value in try encodeResult(id, value) } ?? encodeResult(id, JSONValue.null) }
            case (.success(.stream(let values)), false):
                await stream(id, method: method, chunks: values, values: { value in [value] }, acks: acks)
            case (.success(.chunks(let chunks)), false):
                await stream(id, method: method, chunks: chunks, values: { values in values }, acks: acks)
            case (.failure(let cause), false):
                await send(id, answering: method) { try encodeExit(id, cause) }
        }
    }

    private func traceContext(for trace: Incoming<Request>.Trace) -> InstrumentationContext {
        var context = InstrumentationContext.current ?? .topLevel
        guard let traceId = trace.traceId, let spanId = trace.spanId else { return context }
        let flags: TraceFlags = trace.sampled == false ? [] : .sampled
        if case .success(let parsed) = Result(catching: { try TraceContext(traceParentHeaderValue: "00-\(traceId)-\(spanId)-\(flags)") }) {
            InstrumentationSystem.instrument.extract(["traceparent": parsed.traceParentHeaderValue], into: &context, using: TraceContextCarrier())
        }
        return context
    }

    private func stream<Chunk: Sendable>(
        _ id: JSONValue,
        method: String,
        chunks: some AsyncSequence<Chunk, Never> & Sendable,
        values: @Sendable (Chunk) -> [any Encodable & Sendable],
        acks: AsyncStream<Void>,
    ) async {
        guard !Task.isCancelled, !state.withLock({ state in state.closed }) else { return }
        var acknowledgements = acks.makeAsyncIterator()
        let interrupted = await chunks.contains { chunk in
            let held: [any Encodable & Sendable] = values(chunk)
            guard !held.isEmpty else { return false }
            guard await send(id, answering: method, { try encodeResult(id, ChunkValues(values: held), chunk: true) }) else { return true }
            return await acknowledgements.next() == nil || Task.isCancelled
        }
        if !interrupted, !Task.isCancelled { await send(id, answering: method) { try encodeResult(id, JSONValue.null) } }
    }

    @discardableResult
    private func send(_ id: JSONValue, answering method: String, _ line: () throws -> Data) async -> Bool {
        guard !Task.isCancelled else { return false }
        switch Result(catching: line) {
            case .success(let encoded):
                await output.send(encoded)
                return !Task.isCancelled
            case .failure(let error):
                let failure = RPCError(subject: method, cause: error, classifiedBy: RPCError.Reason.encodingFailed)
                switch Result(catching: { try encodeExit(id, AggregateError<Reason>(first: .die(failure))) }) {
                    case .success(let exitLine): await output.send(exitLine)
                    case .failure(let exitError):
                        onDrop(RPCError(subject: method, cause: AggregateError<any Error>(first: failure, remaining: [exitError]), classifiedBy: RPCError.Reason.encodingFailed))
                }
                return false
        }
    }

    private func encodeResult(_ id: JSONValue, _ value: some Encodable & Sendable, chunk: Bool = false) throws -> Data {
        try JSONLines.encode(Message<_, Never>(.result(id: id, value: value, chunk: chunk)), using: encoder)
    }

    private func encodeExit(_ id: JSONValue, _ error: any Error) throws -> Data {
        try JSONLines.encode(Message<Never, Cause>(.failure(id: id, error: Cause(error: error))), using: encoder)
    }
}
