internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Darwin
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import ServiceLifecycle
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct Server: Service {
    @DefaultedCodable @MemberwiseInit(.public) public struct Configuration: Equatable, Sendable {
        public var timeout: Duration = .seconds(60)
        public var inputEndGrace: Duration = .seconds(10)
        public var maxMessageBytes: Int = 64 << 20
        public var maxConcurrentCalls: Int = 256
        public var maxConnections: Int = 128
        public var backlog: Int32 = SOMAXCONN
    }

    public struct Response: Sendable {
        fileprivate enum Body: Sendable {
            case value(any Encodable & Sendable)
            case chunks(any AsyncSequence<Values, any Error> & Sendable)
        }

        fileprivate struct Values: Encodable, Sendable {
            let values: [any Encodable & Sendable]

            func encode(to encoder: any Encoder) throws(any Error) {
                var list = encoder.unkeyedContainer()
                try values.forEach { value in try list.encode(value) }
            }
        }

        fileprivate let body: Body

        public static func value(_ value: (any Encodable & Sendable)?) -> Self { Self(body: .value(value ?? JSONValue.null)) }

        public static func stream(_ values: some AsyncSequence<some Encodable & Sendable, some Error> & Sendable) -> Self { stream(batches: values.map { value in [value] }) }

        public static func stream(batches: some AsyncSequence<[any Encodable & Sendable], some Error> & Sendable) -> Self {
            Self(
                body: .chunks(
                    batches.compactMap { batch throws(any Error) in
                        try Task.checkCancellation()
                        return batch.isEmpty ? nil : Values(values: batch)
                    }))
        }
    }

    private let serve: @Sendable () async throws(JSONRPCError) -> Void

    public init<Request: Decodable & Sendable, Failure: Error>(
        on transport: Transport, dialect: Dialect = .effect, configuration: Configuration = Configuration(), clock: any Clock<Duration> = SuspendingClock(),
        onReady: @escaping @Sendable () -> Void = {}, onDrop: @escaping @Sendable (JSONRPCError) -> Void = { _ in }, _ perform: @escaping @Sendable (Request) async throws(Failure) -> Response
    ) {
        let wire = Wire(dialect: dialect, maxMessageBytes: configuration.maxMessageBytes, timeout: configuration.timeout, clock: clock)
        let respond = { @Sendable (peer: Peer) async throws(JSONRPCError) in try await Session(peer: peer, configuration: configuration, wire: wire, perform: perform, onDrop: onDrop).run() }
        serve = { () async throws(JSONRPCError) in
            switch transport.route {
            case .socket(let url): try await SocketListener(at: url, wire, configuration: configuration, onDrop: onDrop).serve(onReady: onReady, respond)
            case .standardStreams, .process, .messages:
                try await transport.withPeer(wire) { peer async throws(JSONRPCError) in
                    onReady()
                    try await respond(peer)
                }
            }
        }
    }

    public func run() async throws(JSONRPCError) {
        let ended = await cancelWhenGracefulShutdown { await Result(catching: serve) }
        do throws(JSONRPCError) { try ended.get() } catch .cancelled {}
    }
}

@MemberwiseInit(.fileprivate) private final class Session<Request: Decodable & Sendable, Failure: Error>: Sendable {
    private struct Call: Sendable {
        let ending: Deferred<Data?, Never>
        var isStreaming = false
        var acknowledgement: Deferred<Void, Never>?
    }

    private struct State {
        var calls: [JSONValue: Call] = [:]
        var notifications = 0
        var inputEnded = false
    }

    fileprivate let peer: Peer
    fileprivate let configuration: Server.Configuration
    fileprivate let wire: Wire
    fileprivate let perform: @Sendable (Request) async throws(Failure) -> Server.Response
    fileprivate let onDrop: @Sendable (JSONRPCError) -> Void
    private let decoder = JSONDecoder.wire
    private let inputEnd = Deferred<Void, Never>()
    private let state = Mutex(State())

    func run() async throws(JSONRPCError) { try await Task.race(self.receive, against: self.outlastedInput) }

    private func outlastedInput() async -> Result<Void, JSONRPCError>? {
        switch await inputEnd.outcome() {
        case .success?:
            let ending = await Result { () async throws(JSONRPCError) in
                try await wire.clock.expiring(after: configuration.inputEndGrace) { () async throws(JSONRPCError) in throw await self.peer.departure.outcome() == nil ? .cancelled : .closed }
            }
            switch ending {
            case .success, .failure(.cancelled): return nil
            case .failure(let failure):
                onDrop(failure)
                return .success(())
            }
        case nil: return nil
        }
    }

    // --- [INPUT]

    private func receive() async throws(JSONRPCError) {
        try await withDiscardingTaskGroup { calls in
            let read = await Result { () async throws(JSONRPCError) in
                try await JSONRPCError.catching {
                    try await peer.messages.forEach { message in
                        try Task.checkCancellation()
                        await receive(message, addingTo: &calls)
                    }
                }
            }
            switch read {
            case .success: endStreams()
            case .failure: calls.cancelAll()
            }
            return read
        }.get()
    }

    private func receive(_ message: Data, addingTo calls: inout DiscardingTaskGroup) async {
        do throws(JSONRPCError) {
            switch try JSONRPCError.catching({ try decoder.decode(Incoming<Request>.self, from: message, configuration: wire.dialect) }) {
            case .interrupt(let target): interrupt(target)
            case .ack(let target): state.withLock { held in held.calls[target]?.acknowledgement.take() }?.resolve()
            case .notification(let request):
                try admit { held in held.notifications += 1 }
                calls.addTask { await self.receive(notification: request) }
            case .call(let id, let call):
                let ending = Deferred<Data?, Never>()
                do throws(JSONRPCError) {
                    try admit(id) { held in held.calls[id] = Call(ending: ending) }
                    calls.addTask { await self.answer(id, call, endingWith: ending) }
                } catch where error.is(\.atCapacity) { await send(refused(id, by: error)) }
            case .ignored: ()
            }
        } catch {
            onDrop(error)
            switch (error, wire.dialect.failures) {
            case (.decoding, .errorObjects):
                let isJSON = (try? decoder.decode(JSONValue.self, from: message)) != nil
                await send(refused(.null, by: JSONRPCError.refused(.init(code: isJSON ? .invalidRequest : .parseError, message: error.localizedDescription))))
            default: ()
            }
        }
    }

    private func admit(_ id: JSONValue? = nil, _ enter: (inout State) -> Void) throws(JSONRPCError) {
        try state.withLock { held throws(JSONRPCError) in
            switch (id.flatMap { held.calls[$0] }, held.calls.count + held.notifications) {
            case (.some, _): throw .unexpected(.call)
            case (nil, ..<configuration.maxConcurrentCalls): enter(&held)
            case (nil, _): throw .atCapacity
            }
        }
    }

    private func interrupt(_ id: JSONValue) {
        let interrupted = state.withLock { held in held.calls[id] }
        interrupted?.ending.resolve(interrupted?.isStreaming == true ? nil : refused(id, by: CancellationError()))
    }

    private func endStreams() {
        let streams = state.withLock { held in
            held.inputEnded = true
            return held.calls.values.filter(\.isStreaming)
        }
        streams.forEach { call in call.ending.resolve(nil) }
        inputEnd.resolve()
    }

    // --- [ANSWERS]

    private func receive(notification request: Result<Request, JSONRPCError>) async {
        defer { state.withLock { held in held.notifications -= 1 } }
        do throws(any Error) {
            try Task.checkCancellation()
            _ = try await perform(try request.get())
        } catch where !Task.isCancelled { onDrop(JSONRPCError(error)) } catch {}
    }

    private func answer(_ id: JSONValue, _ call: Incoming<Request>.Call, endingWith ending: Deferred<Data?, Never>) async {
        let answer = await Task.race({ await self.respond(id, call, ending: ending) }, against: ending.outcome)
        let release = { @Sendable in
            self.state.withLock { held in
                switch held.calls[id]?.ending === ending {
                case true: held.calls[id] = nil
                case false: ()
                }
            }
        }
        defer { release() }
        await send(answer, whenTaken: release)
    }

    private func respond(_ id: JSONValue, _ call: Incoming<Request>.Call, ending: Deferred<Data?, Never>) async -> Data? {
        do throws(any Error) {
            let response = try await call.recorded(under: id, in: wire.dialect, perform).get()
            switch (response.body, wire.dialect.acknowledge) {
            case (.value(let value), _): return try wire.result(id, value)
            case (.chunks(let chunks), nil): return try await whole(chunks, for: id)
            case (.chunks(let chunks), _?):
                let isOpen = state.withLock { held in
                    held.calls[id]?.isStreaming = true
                    return !held.inputEnded
                }
                return try await isOpen ? stream(chunks, for: id, ending: ending) : nil
            }
        } catch { return refused(id, by: error) }
    }

    private func whole(_ chunks: some AsyncSequence<Server.Response.Values, any Error> & Sendable, for id: JSONValue) async throws(any Error) -> Data {
        let empty = Server.Response.Values(values: [])
        let envelope = try wire.result(id, empty)
        let brackets = try wire.encoder.encode(empty).count
        let batches = chunks.reductions((remaining: wire.maxMessageBytes - envelope.count, values: empty.values)) { [wire] previous, chunk throws(any Error) in
            let bytes = try wire.encoder.encode(chunk).count - brackets + (previous.values.isEmpty ? 0 : 1)
            return switch bytes {
            case ...previous.remaining: (previous.remaining - bytes, chunk.values)
            default: throw JSONRPCError.overflow(limit: wire.maxMessageBytes)
            }
        }
        let values = try await Array(batches.map { $0.values.async }.joined())
        return try wire.result(id, Server.Response.Values(values: values))
    }

    private func stream(_ chunks: some AsyncSequence<Server.Response.Values, any Error> & Sendable, for id: JSONValue, ending: Deferred<Data?, Never>) async throws(any Error) -> Data {
        try await chunks.forEach { chunk throws(any Error) in
            let (message, acknowledgement) = (try wire.result(id, chunk, isChunk: true), Deferred<Void, Never>())
            await send(message) {
                self.state.withLock { held in
                    switch held.calls[id]?.ending === ending {
                    case true: held.calls[id]?.acknowledgement = acknowledgement
                    case false: ()
                    }
                }
            }
            try await acknowledgement.value()
        }
        return try wire.result(id, JSONValue.null)
    }

    // --- [OUTPUT]

    private func send(_ message: Data?, whenTaken: @escaping @Sendable () -> Void = {}) async {
        switch message {
        case let message?: await peer.outgoing.send((message, whenTaken))
        case nil: whenTaken()
        }
    }

    private func refused(_ id: JSONValue, by error: any Error) -> Data? {
        do throws(JSONRPCError) { return try wire.refusal(id, by: error) } catch {
            onDrop(error)
            return nil
        }
    }
}
