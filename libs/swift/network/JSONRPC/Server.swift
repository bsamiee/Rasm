internal import AsyncAlgorithms
internal import Concurrency
internal import Darwin
public import Encoding
public import Foundation
internal import OTelSemanticConventions
public import ServiceLifecycle
internal import Synchronization
public import System
internal import Tracing
internal import W3CTraceContext

// --- [MODELS] --------------------------------------------------------------------------

private struct TraceContextCarrier: Extractor { func extract(key: String, from carrier: [String: String]) -> String? { carrier[key] } }

private struct ChunkValues: Encodable, Sendable {
    let values: [any Encodable & Sendable]

    func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(values, at: encoder.codingPath) { _ = try values.reduce(into: encoder.unkeyedContainer()) { listed, value in try listed.encode(value) } }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public struct Server: Service {
    public struct Configuration: Equatable, Sendable {
        public var allowedUser: UserID?
        public var maxConcurrentCalls: Int?
        public var maxLineBytes: Int
        public let backlog: Int32?
        public let maxConnections: Int?

        public init(allowedUser: UserID? = nil, maxConcurrentCalls: Int? = nil, maxLineBytes: Int = .max, backlog: Int32? = nil, maxConnections: Int? = nil) {
            self.allowedUser = allowedUser
            self.maxConcurrentCalls = maxConcurrentCalls
            self.maxLineBytes = max(0, maxLineBytes)
            self.backlog = backlog.map { max(1, $0) }
            self.maxConnections = maxConnections.map { max(0, $0) }
        }

        var effectiveUser: UserID { allowedUser ?? UserID(rawValue: Darwin.geteuid()) }
        var effectiveBacklog: Int32 { backlog ?? SOMAXCONN }
    }

    public struct Response: Sendable {
        fileprivate enum Body: Sendable {
            case value(any Encodable & Sendable)
            case chunks(any AsyncSequence<ChunkValues, any Error> & Sendable)
        }

        fileprivate let body: Body

        public static func value(_ value: (any Encodable & Sendable)?) -> Self { Self(body: .value(value ?? JSONValue.null)) }

        public static func stream<Item: Encodable & Sendable>(_ values: some AsyncSequence<Item, some Error> & Sendable) -> Self { chunks(values.map { [$0] }) }

        public static func stream(_ values: some AsyncSequence<any Encodable & Sendable, some Error> & Sendable) -> Self { chunks(values.map { [$0] }) }

        public static func chunks<Item: Encodable & Sendable>(_ chunks: some AsyncSequence<[Item], some Error> & Sendable) -> Self {
            Self(body: .chunks(chunks.map { ChunkValues(values: $0) }.mapError { $0 as any Error }))
        }

        public static func chunks(_ chunks: some AsyncSequence<[any Encodable & Sendable], some Error> & Sendable) -> Self {
            Self(body: .chunks(chunks.map(ChunkValues.init).mapError { $0 as any Error }))
        }
    }

    private let serve: @Sendable () async throws(JSONRPCError) -> Void

    public init<Request: Decodable & Sendable, Failure: Error>(
        on transport: Transport, configuration: Configuration = Configuration(), onReady: @escaping @Sendable () -> Void = {}, onDrop: @escaping @Sendable (JSONRPCError) -> Void = { _ in },
        _ perform: @escaping @Sendable (Request) async throws(Failure) -> Response
    ) {
        serve = { () async throws(JSONRPCError) in
            let respond = { @Sendable (peer: Peer) async throws(JSONRPCError) in
                try await Self.serve(reading: peer.lines, writing: peer.write, maxConcurrentCalls: configuration.maxConcurrentCalls, onDrop: onDrop, perform)
            }
            switch transport {
            case .socket(let url):
                try await Socket.serve(
                    at: url, allowedUser: configuration.effectiveUser, maxLineBytes: configuration.maxLineBytes, backlog: configuration.effectiveBacklog, maxConnections: configuration.maxConnections,
                    onReady: onReady, onDrop: onDrop, respond)
            case .standardStreams, .process:
                _ = try await transport.withPeer(allowedUser: configuration.effectiveUser, maxLineBytes: configuration.maxLineBytes) { peer async throws(JSONRPCError) in
                    onReady()
                    try await respond(peer)
                }
            }
        }
    }

    public func run() async throws(JSONRPCError) {
        let result = await cancelWhenGracefulShutdown { await Result(catching: serve) }
        try result.get()
    }

    public static func serve<Request: Decodable & Sendable, Failure: Error, WriteFailure: Error>(
        reading lines: some AsyncSequence<Data, some Error> & Sendable, writing write: @escaping @Sendable (Data) async throws(WriteFailure) -> Void, maxConcurrentCalls: Int? = nil,
        onDrop: @escaping @Sendable (JSONRPCError) -> Void, _ perform: @escaping @Sendable (Request) async throws(Failure) -> Response
    ) async throws(JSONRPCError) {
        let runner = Runner(maxConcurrentCalls: maxConcurrentCalls, perform: perform, onDrop: onDrop)
        let failure: JSONRPCError? = await withTaskGroup(of: JSONRPCError?.self) { group in
            group.addTask {
                let written = await Result { () async throws(JSONRPCError) in
                    try await JSONRPCError.catching { try await runner.output.compactMap(runner.prepare).forEach { line in try await write(line) } }
                }
                return switch written {
                case .success: nil
                case .failure(let failure): failure
                }
            }
            group.addTask {
                defer { runner.output.finish() }
                return await withDiscardingTaskGroup { calls in
                    let read = await Result { () async throws(JSONRPCError) in try await JSONRPCError.catching { try await lines.forEach { line in await runner.receive(line, addingTo: &calls) } } }
                    switch read {
                    case .success:
                        runner.finishInput()
                        return nil
                    case .failure(let failure):
                        calls.cancelAll()
                        return failure
                    }
                }
            }
            defer { group.cancelAll() }
            return await group.compactMap(\.self).first { _ in true }
        }
        try (failure.map(Result<Void, JSONRPCError>.failure) ?? .success(())).get()
    }
}

private final class Runner<Request: Decodable & Sendable, Failure: Error>: Sendable {
    // --- [STATE]

    private struct Call: Sendable {
        enum Phase {
            case handling
            case streaming
            case replying
            case interruptedCall
            case interruptedStream
        }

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
    private let perform: @Sendable (Request) async throws(Failure) -> Server.Response
    private let onDrop: @Sendable (JSONRPCError) -> Void
    private let state = Mutex<(running: [JSONValue: Call], inputEnded: Bool)>(([:], false))

    init(maxConcurrentCalls: Int?, perform: @escaping @Sendable (Request) async throws(Failure) -> Server.Response, onDrop: @escaping @Sendable (JSONRPCError) -> Void) {
        (self.maxConcurrentCalls, self.perform, self.onDrop) = (maxConcurrentCalls, perform, onDrop)
    }

    // --- [CALLS]

    func receive(_ line: Data, addingTo calls: inout DiscardingTaskGroup) async {
        switch Result(catching: { () throws(JSONRPCError) in try JSONRPCError.catching { try JSONLines.decode(Incoming<Request>.self, from: line, using: decoder) } }) {
        case .success(let incoming): await receive(incoming, addingTo: &calls)
        case .failure(let failure): onDrop(failure)
        }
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
            case .full: await send(id) { () throws(JSONRPCError) in try encodeExit(id, JSONRPCError(.atCapacity)) }
            case .duplicate: ()
            }
        case .ignored: ()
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
        await Task.race(
            { await self.respond(id, method, trace, request, ownedBy: stop) },
            until: {
                switch await Result(catching: stop.wait) {
                case .success: .success(())
                case .failure: nil
                }
            })
        switch state.withLock({ held in held.running[id]?.phase }) {
        case .interruptedCall where !Task.isCancelled: await send(id) { () throws(JSONRPCError) in try encodeExit(id, CancellationError()) }
        case .interruptedCall, .interruptedStream, .handling, .streaming, .replying, nil: ()
        }
    }

    private func respond(_ id: JSONValue, _ method: String, _ trace: Incoming<Request>.Trace, _ request: Result<Request, AggregateError<Reason>>, ownedBy stop: Deferred<Void>) async {
        let context = traceContext(for: trace)
        let outcome = await Result { () async throws(any Error) -> Server.Response in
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
        switch outcome {
        case .success(let response) where !Task.isCancelled:
            switch response.body {
            case .value(let value): await complete(id) { () throws(JSONRPCError) in try encodeResult(id, value) }
            case .chunks(let chunks): await stream(id, chunks: chunks, ownedBy: stop)
            }
        case .failure(let error) where !Task.isCancelled: await complete(id) { () throws(JSONRPCError) in try encodeExit(id, error) }
        case .success, .failure: ()
        }
    }

    private func complete(_ id: JSONValue, _ encode: () throws(JSONRPCError) -> Data) async {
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
        case .replying: await send(id, encode)
        case .handling, .streaming, .interruptedCall, .interruptedStream, nil: ()
        }
    }

    private func traceContext(for trace: Incoming<Request>.Trace) -> InstrumentationContext {
        var context = InstrumentationContext.current ?? .topLevel
        let flags: TraceFlags = trace.sampled == false ? [] : .sampled
        let header = trace.traceId.flatMap { traceId in trace.spanId.map { spanId in "00-\(traceId)-\(spanId)-\(flags)" } }
        let parsed: TraceContext? = header.flatMap { value in
            switch Result(catching: { try TraceContext(traceParentHeaderValue: value) }) {
            case .success(let parsed): parsed
            case .failure: nil
            }
        }
        switch parsed {
        case let valid?: InstrumentationSystem.instrument.extract(["traceparent": valid.traceParentHeaderValue], into: &context, using: TraceContextCarrier())
        case nil: ()
        }
        return context
    }

    private func stream(_ id: JSONValue, chunks: some AsyncSequence<ChunkValues, any Error> & Sendable, ownedBy owner: Deferred<Void>) async {
        let phase = state.withLock { held -> Call.Phase? in
            switch held.running[id]?.phase {
            case .handling where !held.inputEnded:
                held.running[id]?.phase = .streaming
                return .streaming
            case .handling, .streaming, .replying, .interruptedCall, .interruptedStream, nil: return nil
            }
        }
        switch phase {
        case .streaming:
            let streamed = await Result { () async throws(any Error) in
                try await chunks.filter { chunk in !chunk.values.isEmpty }.forEach { chunk in
                    try Task.checkCancellation()
                    let data = try Result { () throws(JSONRPCError) in try self.encodeResult(id, chunk, delivery: .chunk) }.mapError(self.encodingDefect).get()
                    let acknowledgement = Deferred<Void>()
                    await self.output.send(.chunk(data, id: id, owner: owner, acknowledgement: acknowledgement))
                    try await acknowledgement.wait()
                }
            }
            await complete(id) { () throws(JSONRPCError) in
                switch streamed {
                case .success: try encodeResult(id, JSONValue.null)
                case .failure(let error): try encodeExit(id, error)
                }
            }
        case .handling, .replying, .interruptedCall, .interruptedStream, nil: ()
        }
    }

    func prepare(_ frame: Frame) -> Data? {
        switch frame {
        case .reply(let data): data
        case .chunk(let data, let id, let owner, let acknowledgement):
            state.withLock { held in
                switch held.running[id] {
                case let call? where !held.inputEnded && call.phase == .streaming && call.stop === owner:
                    held.running[id]?.acknowledgement = acknowledgement
                    return data
                case .some, nil: return nil
                }
            }
        }
    }

    private func send(_ id: JSONValue, _ line: () throws(JSONRPCError) -> Data) async {
        switch Task.isCancelled ? nil : Result(catching: line) {
        case .success(let data): await output.send(.reply(data))
        case .failure(let failure): await encodeFailure(id, cause: failure)
        case nil: ()
        }
    }

    private func encodeFailure(_ id: JSONValue, cause failure: JSONRPCError) async {
        switch Result(catching: { () throws(JSONRPCError) in try encodeExit(id, encodingDefect(failure)) }) {
        case .success(let data): await output.send(.reply(data))
        case .failure(let error): onDrop(JSONRPCError(.aggregate(AggregateError(first: failure, remaining: [error]))))
        }
    }

    private func encodingDefect(_ failure: JSONRPCError) -> AggregateError<Reason> { AggregateError(first: .die(defect: EncodedError(error: failure))) }

    private func encodeResult(_ id: JSONValue, _ value: some Encodable & Sendable, delivery: ResultDelivery = .final) throws(JSONRPCError) -> Data {
        try JSONRPCError.catching { try JSONLines.encode(FiniteFloatEncoder(Message<_, Never>(.result(id: id, value: value, delivery: delivery))), using: encoder) }
    }

    private func encodeExit(_ id: JSONValue, _ error: any Error) throws(JSONRPCError) -> Data {
        try JSONRPCError.catching { try JSONLines.encode(FiniteFloatEncoder(Message<Never, Cause>(.failure(id: id, error: Cause(error: error)))), using: encoder) }
    }
}
