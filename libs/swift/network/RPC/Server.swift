internal import AsyncAlgorithms
internal import Concurrency
public import Darwin
public import Encoding
public import Foundation
internal import OTelSemanticConventions
public import ServiceLifecycle
internal import Synchronization
internal import Tracing
internal import W3CTraceContext

// --- [MODELS] --------------------------------------------------------------------------

private struct TraceContextCarrier: Extractor { func extract(key: String, from carrier: [String: String]) -> String? { carrier[key] } }

private struct ChunkValues: Encodable, Sendable {
    let values: [any Encodable & Sendable]

    func encode(to encoder: any Encoder) throws {
        var listed = encoder.unkeyedContainer()
        try values.forEach { value in try listed.encode(value) }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public struct RPCServer: Service {
    public struct Response: Sendable {
        fileprivate enum Body: Sendable {
            case value((any Encodable & Sendable)?)
            case chunks(any AsyncSequence<ChunkValues, any Error> & Sendable)
        }

        fileprivate let body: Body

        public static func value(_ value: (any Encodable & Sendable)?) -> Self { Self(body: .value(value)) }

        public static func stream<Item: Encodable & Sendable>(_ values: some AsyncSequence<Item, some Error> & Sendable) -> Self {
            Self(body: .chunks(values.map { value throws -> ChunkValues in ChunkValues(values: [value]) }))
        }

        public static func stream(_ values: some AsyncSequence<any Encodable & Sendable, some Error> & Sendable) -> Self {
            Self(body: .chunks(values.map { value throws -> ChunkValues in ChunkValues(values: [value]) }))
        }

        public static func chunks<Item: Encodable & Sendable>(_ chunks: some AsyncSequence<[Item], some Error> & Sendable) -> Self {
            Self(body: .chunks(chunks.map { values throws -> ChunkValues in ChunkValues(values: values) }))
        }

        public static func chunks(_ chunks: some AsyncSequence<[any Encodable & Sendable], some Error> & Sendable) -> Self {
            Self(body: .chunks(chunks.map { values throws -> ChunkValues in ChunkValues(values: values) }))
        }
    }

    private let serve: @Sendable () async throws(DomainError<RPCReason>) -> Void

    public init<Request: Decodable & Sendable>(
        on transport: RPCTransport, allowedUID: uid_t = Darwin.geteuid(), maxConcurrentCalls: Int? = nil, maxLineBytes: Int = .max,
        onReady: @escaping @Sendable () -> Void = {}, onDrop: @escaping @Sendable (DomainError<RPCReason>) -> Void = { _ in }, _ perform: @escaping @Sendable (Request) async throws -> Response
    ) {
        serve = { () async throws(DomainError<RPCReason>) in
            let respond: @Sendable (RPCPeer) async throws(DomainError<RPCReason>) -> Void = { peer async throws(DomainError<RPCReason>) in
                try await Self.serve(reading: peer.lines, writing: peer.write, maxConcurrentCalls: maxConcurrentCalls, onDrop: onDrop, perform)
            }
            switch transport {
            case .socket(let url): try await RPCSocket.serve(at: url, allowedUID: allowedUID, maxLineBytes: maxLineBytes, onReady: onReady, onDrop: onDrop, respond)
            case .standardStreams, .process:
                _ = try await transport.withPeer(allowedUID: allowedUID, maxLineBytes: maxLineBytes) { peer async throws(DomainError<RPCReason>) in
                    onReady()
                    try await respond(peer)
                }
            }
        }
    }

    public func run() async throws(DomainError<RPCReason>) {
        let result = await cancelWhenGracefulShutdown { await Result(catching: serve) }
        try result.get()
    }

    public static func serve<Request: Decodable & Sendable>(
        reading lines: some AsyncSequence<Data, some Error> & Sendable, writing write: @escaping @Sendable (Data) async throws -> Void, maxConcurrentCalls: Int? = nil,
        onDrop: @escaping @Sendable (DomainError<RPCReason>) -> Void, _ perform: @escaping @Sendable (Request) async throws -> Response
    ) async throws(DomainError<RPCReason>) {
        let runner = Runner(maxConcurrentCalls: maxConcurrentCalls, perform: perform, onDrop: onDrop)
        let failure: DomainError<RPCReason>? = await withTaskGroup(of: DomainError<RPCReason>?.self) { group in
            group.addTask {
                do {
                    try await runner.output.compactMap(runner.prepare).forEach { line in try await write(line) }
                    return nil
                } catch { return DomainError(subject: "connection", cause: error) }
            }
            group.addTask {
                defer { runner.output.finish() }
                return await withDiscardingTaskGroup { calls in
                    do {
                        try await lines.forEach { line in await runner.receive(line, addingTo: &calls) }
                        runner.finishInput()
                        return nil
                    } catch {
                        calls.cancelAll()
                        let classify = error is LineOverflowError ? RPCReason.decodingFailed : RPCReason.transport
                        return DomainError(subject: "connection", cause: error, classifiedBy: classify)
                    }
                }
            }
            defer { group.cancelAll() }
            return await group.compactMap(\.self).first { _ in true }
        }
        _ = try failure.map { failure throws(DomainError<RPCReason>) in throw failure }
    }
}

private final class Runner<Request: Decodable & Sendable>: Sendable {
    // --- [STATE]

    private struct Call: Sendable {
        enum Phase { case handling, streaming, replying, interruptedCall, interruptedStream }

        let stop = Deferred<Void>()
        var phase = Phase.handling
        var acknowledgement: Deferred<Void>?

        mutating func interrupt() -> Deferred<Void>? {
            switch phase {
            case .handling: phase = .interruptedCall
            case .streaming: phase = .interruptedStream
            case .replying, .interruptedCall, .interruptedStream: return nil
            }
            return stop
        }
    }

    private enum Admission {
        case accepted(Deferred<Void>)
        case duplicate
        case full
    }

    enum Frame: Sendable {
        case reply(Data)
        case chunk(Data, id: JSONValue, owner: Deferred<Void>, acknowledgement: Deferred<Void>)
    }

    let output = AsyncChannel<Frame>()
    private let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)
    private let decoder = JSONDecoder()
    private let maxConcurrentCalls: Int?
    private let perform: @Sendable (Request) async throws -> RPCServer.Response
    private let onDrop: @Sendable (DomainError<RPCReason>) -> Void
    private let state = Mutex<(running: [JSONValue: Call], inputEnded: Bool)>(([:], false))

    init(maxConcurrentCalls: Int?, perform: @escaping @Sendable (Request) async throws -> RPCServer.Response, onDrop: @escaping @Sendable (DomainError<RPCReason>) -> Void) {
        (self.maxConcurrentCalls, self.perform, self.onDrop) = (maxConcurrentCalls, perform, onDrop)
    }

    // --- [CALLS]

    func receive(_ line: Data, addingTo calls: inout DiscardingTaskGroup) async {
        do {
            let incoming = try JSONLines.decode(Incoming<Request>.self, from: line, using: decoder)
            await receive(incoming, addingTo: &calls)
        } catch { onDrop(DomainError(subject: "connection", cause: error, classifiedBy: RPCReason.decodingFailed)) }
    }

    private func receive(_ incoming: Incoming<Request>, addingTo calls: inout DiscardingTaskGroup) async {
        switch incoming {
        case .interrupt(let target):
            let interrupted = state.withLock { held in held.running[target]?.interrupt() }
            interrupted?.resolve(())
        case .ack(let target):
            let acknowledgement = state.withLock { held in held.running[target]?.acknowledgement.take() }
            acknowledgement?.resolve(())
        case .call(let id, let method, let trace, let request):
            let admission = state.withLock { held -> Admission in
                switch (held.running[id], maxConcurrentCalls) {
                case (.some, _): return .duplicate
                case (nil, let capacity?) where held.running.count >= capacity: return .full
                case (nil, _):
                    let call = Call()
                    held.running[id] = call
                    return .accepted(call.stop)
                }
            }
            switch admission {
            case .accepted(let stop): calls.addTask { await self.answer(id, method, trace, request, stoppingOn: stop) }
            case .full: await send(id, answering: method) { try encodeExit(id, DomainError<RPCReason>(subject: method, reason: .atCapacity)) }
            case .duplicate: break
            }
        case .ignored: break
        }
    }

    func finishInput() {
        let calls = state.withLock { held in
            held.inputEnded = true
            return held.running.values.compactMap { call in
                switch call.phase {
                case .streaming: call.stop
                case .handling, .replying, .interruptedCall, .interruptedStream: nil
                }
            }
        }
        calls.forEach { stop in stop.resolve(()) }
    }

    // --- [ANSWERS]

    private func answer(_ id: JSONValue, _ method: String, _ trace: Incoming<Request>.Trace, _ request: Result<Request, AggregateError<Reason>>, stoppingOn stop: Deferred<Void>) async {
        defer { state.withLock { held in held.running[id] = nil } }
        await Task.race({ await self.respond(id, method, trace, request, ownedBy: stop) }, until: { (try? await stop.wait()).map { _ in .success(()) } })
        switch state.withLock({ held in held.running[id]?.phase }) {
        case .interruptedCall where !Task.isCancelled: await send(id, answering: method) { try encodeExit(id, CancellationError()) }
        case .interruptedCall, .interruptedStream, .handling, .streaming, .replying, nil: break
        }
    }

    private func respond(_ id: JSONValue, _ method: String, _ trace: Incoming<Request>.Trace, _ request: Result<Request, AggregateError<Reason>>, ownedBy stop: Deferred<Void>) async {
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
        case (.success(let response), false):
            switch response.body {
            case .value(let value): await complete(id, method: method) { try value.map { value in try encodeResult(id, value) } ?? encodeResult(id, JSONValue.null) }
            case .chunks(let chunks): await stream(id, method: method, chunks: chunks, ownedBy: stop)
            }
        case (.failure(let error), false): await complete(id, method: method) { try encodeExit(id, error) }
        case (_, true): break
        }
    }

    private func complete(_ id: JSONValue, method: String, _ encode: () throws -> Data) async {
        let phase = state.withLock { held -> Call.Phase? in
            switch held.running[id]?.phase {
            case .streaming where held.inputEnded: return nil
            case .handling, .streaming:
                held.running[id]?.phase = .replying
                return .replying
            case .replying, .interruptedCall, .interruptedStream, nil: return nil
            }
        }
        switch phase {
        case .replying: await send(id, answering: method, encode)
        case .handling, .streaming, .interruptedCall, .interruptedStream, nil: break
        }
    }

    private func traceContext(for trace: Incoming<Request>.Trace) -> InstrumentationContext {
        var context = InstrumentationContext.current ?? .topLevel
        let flags: TraceFlags = trace.sampled == false ? [] : .sampled
        let traceparent = trace.traceId.flatMap { traceId in trace.spanId.flatMap { spanId in try? TraceContext(traceParentHeaderValue: "00-\(traceId)-\(spanId)-\(flags)") } }
        _ = traceparent.map { parsed in InstrumentationSystem.instrument.extract(["traceparent": parsed.traceParentHeaderValue], into: &context, using: TraceContextCarrier()) }
        return context
    }

    private func stream(_ id: JSONValue, method: String, chunks: some AsyncSequence<ChunkValues, any Error> & Sendable, ownedBy owner: Deferred<Void>) async {
        let phase = state.withLock { held -> Call.Phase? in
            switch (held.inputEnded, held.running[id]?.phase) {
            case (false, .handling):
                held.running[id]?.phase = .streaming
                return .streaming
            default: return nil
            }
        }
        switch phase {
        case .streaming:
            do {
                try await chunks.filter { chunk in !chunk.values.isEmpty }.forEach { chunk in
                    try Task.checkCancellation()
                    let encoded = Result { try self.encodeResult(id, chunk, chunk: true) }
                    let data = try encoded.mapError { cause in self.encodingDefect(DomainError(subject: method, cause: cause, classifiedBy: RPCReason.encodingFailed)) }.get()
                    let acknowledgement = Deferred<Void>()
                    await self.output.send(.chunk(data, id: id, owner: owner, acknowledgement: acknowledgement))
                    try await acknowledgement.wait()
                }
                await complete(id, method: method) { try encodeResult(id, JSONValue.null) }
            } catch { await complete(id, method: method) { try encodeExit(id, error) } }
        case .handling, .replying, .interruptedCall, .interruptedStream, nil: break
        }
    }

    func prepare(_ frame: Frame) -> Data? {
        switch frame {
        case .reply(let data): data
        case .chunk(let data, let id, let owner, let acknowledgement):
            state.withLock { held in
                switch (held.inputEnded, held.running[id]) {
                case (false, let call?) where call.phase == .streaming && call.stop === owner:
                    held.running[id]?.acknowledgement = acknowledgement
                    return data
                default: return nil
                }
            }
        }
    }

    private func send(_ id: JSONValue, answering method: String, _ line: () throws -> Data) async {
        switch Task.isCancelled ? nil : Result(catching: line) {
        case .success(let data): await output.send(.reply(data))
        case .failure(let error): await encodeFailure(id, method: method, cause: error)
        case nil: break
        }
    }

    private func encodeFailure(_ id: JSONValue, method: String, cause: any Error) async {
        let failure = DomainError<RPCReason>(subject: method, cause: cause, classifiedBy: RPCReason.encodingFailed)
        do { await output.send(.reply(try encodeExit(id, encodingDefect(failure)))) } catch {
            onDrop(DomainError(subject: method, cause: AggregateError<any Error>(first: failure, remaining: [error]), classifiedBy: RPCReason.encodingFailed))
        }
    }

    private func encodingDefect(_ failure: DomainError<RPCReason>) -> AggregateError<Reason> { AggregateError(first: .die(defect: EncodedError(error: failure))) }

    private func encodeResult(_ id: JSONValue, _ value: some Encodable & Sendable, chunk: Bool = false) throws -> Data {
        try JSONLines.encode(FiniteFloatEncoder(Message<_, Never>(.result(id: id, value: value, chunk: chunk))), using: encoder)
    }

    private func encodeExit(_ id: JSONValue, _ error: any Error) throws -> Data {
        try JSONLines.encode(FiniteFloatEncoder(Message<Never, Cause>(.failure(id: id, error: Cause(error: error)))), using: encoder)
    }
}
