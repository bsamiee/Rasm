internal import Concurrency
internal import Encoding
internal import Foundation
internal import Subprocess
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class Peer: Sendable {
    let wire: Wire
    let opened = Deferred<ProcessIdentifier?, JSONRPCError>()
    let departure = Deferred<Void, JSONRPCError>()
    private let grace: Duration
    private let onDrop: (@Sendable (JSONRPCError) -> Void)?
    private let onOpen: @Sendable () -> Void
    private let read: @Sendable (String, Envelope) throws(any Error) -> Incoming
    private let state: Mutex<Exchange>
    private let completion = Deferred<Void, JSONRPCError>()
    private let arrivals = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let decoder = JSONDecoder.wire

    init(
        over wire: Wire, grace: Duration, onDrop: (@Sendable (JSONRPCError) -> Void)? = nil, onOpen: @escaping @Sendable () -> Void = {},
        _ read: @escaping @Sendable (String, Envelope) throws(any Error) -> Incoming
    ) {
        (self.wire, self.grace, self.onDrop, self.onOpen, self.read) = (wire, grace, onDrop, onOpen, read)
        state = Mutex(Exchange(over: wire))
    }

    @discardableResult func update<Value: Sendable, Failure: Error>(_ transition: (inout Exchange) throws(Failure) -> Value) throws(Failure) -> Value {
        let (value, activity) = try state.withLock { held throws(Failure) -> (Value, Exchange.Activity) in (try transition(&held), held.activity) }
        switch activity {
        case .writing: arrivals.continuation.yield()
        case .drained: completion.resolve()
        case .waiting: ()
        }
        return value
    }

    // --- [LIFECYCLE]

    func run(
        _ messages: some AsyncSequence<Data, any Error> & Sendable, processIdentifier: ProcessIdentifier? = nil, write: @escaping @Sendable (Data) async throws(any Error) -> Void
    ) async throws(JSONRPCError) {
        try JSONRPCError.checkCancellation()
        opened.resolve(processIdentifier)
        onOpen()
        let written = await Result { () async throws(JSONRPCError) in
            try await Task.race(
                { [self] () async throws(JSONRPCError) in try await send(with: write) },
                against: { [self] in
                    _ = await Result { () async throws(JSONRPCError) in try await Task.race({ [self] () async throws(JSONRPCError) in await receive(messages) }, against: completion.outcome) }
                    close()
                    return nil
                })
        }
        try completion.result?.get()
        try written.get()
    }

    func close(throwing failure: JSONRPCError? = nil, ending: JSONRPCError? = nil) {
        let (unsent, ended) = update { $0.close(ending) }
        let error = ending ?? failure ?? .closed
        completion.resolve(with: failure.map(Result.failure) ?? .success(()))
        arrivals.continuation.finish()
        unsent.forEach { $0.resolve(with: .failure(error)) }
        ended.forEach { $0.end(error) }
        opened.resolve(with: .failure(error))
    }

    // --- [REQUESTS]

    func send<Params: Encodable & Sendable>(_ request: Request, _ method: String, _ params: Params?) throws(JSONRPCError) {
        try JSONRPCError.checkCancellation()
        try update { held throws(JSONRPCError) in try held.reserve(request) }
        let message = try wire.call(request.id, method: method, params: params)
        update { $0.submit(message, for: request.id) }
    }

    func notify<Params: Encodable & Sendable>(_ method: String, _ params: Params?) async throws(JSONRPCError) {
        let (message, sent) = (try wire.call(nil, method: method, params: params), Deferred<Void, JSONRPCError>())
        try update { held throws(JSONRPCError) in try held.notify(message, sent) }
        defer { update { $0.withdraw(.notification(ObjectIdentifier(sent))) } }
        try await sent.value()
    }

    private func deliver(_ envelope: Envelope, to requests: [Request]) {
        requests.forEach { request in
            do throws(JSONRPCError) { try request.receive(envelope, request.phase) } catch {
                request.end(error)
                update { $0.abandon(request.id) }
            }
        }
    }

    // --- [OUTPUT]

    private func send(with write: @escaping @Sendable (Data) async throws(any Error) -> Void) async throws(JSONRPCError) {
        do throws(JSONRPCError) {
            try await Task.race(
                { [self] () async throws(JSONRPCError) in
                    try await arrivals.stream.forEach { _ async throws(JSONRPCError) in
                        while let message = try next() {
                            try await wire.clock.expiring(after: wire.timeout) { () async throws(JSONRPCError) in try await JSONRPCError.catching { try await write(message) } }
                        }
                    }
                    try JSONRPCError.checkCancellation()
                },
                against: { [completion] in
                    switch await completion.outcome() {
                    case .failure(let error)?: .failure(error)
                    case .success?, nil: nil
                    }
                })
        } catch {
            let failure = Task.isCancelled ? .cancelled : error
            close(throwing: failure)
            throw failure
        }
    }

    private func next() throws(JSONRPCError) -> Data? {
        try JSONRPCError.checkCancellation()
        let next = update { $0.take() }
        next?.sent?.resolve()
        return try next?.message()
    }

    // --- [INPUT]

    private func receive(_ messages: some AsyncSequence<Data, any Error> & Sendable) async {
        await withDiscardingTaskGroup { group in
            do {
                try await messages.forEach { data in
                    try Task.checkCancellation()
                    try dispatch(data).forEach { operation in group.addTask { await operation() } }
                }
                try Task.checkCancellation()
                await endInput()
            } catch where !Task.isCancelled { close(throwing: JSONRPCError(error)) } catch {}
        }
    }

    private func endInput() async {
        update { $0.endInput() }.forEach { $0() }
        let departed = await Result { () async throws(JSONRPCError) in
            try await wire.clock.expiring(after: grace) { [departure] () async throws(JSONRPCError) in await departure.outcome() }
        }
        switch departed {
        case .success(.success?) where completion.resolve(): onDrop?(.closed)
        case .failure(let error) where completion.resolve(): onDrop?(error)
        case .success, .failure: return
        }
    }

    private func dispatch(_ data: Data) throws(JSONRPCError) -> [@Sendable () async -> Void] {
        do {
            return try decoder.read(data) { [self] decoder throws(any Error) in
                let (members, isBatch) = try Envelope.members(from: decoder, dialect: wire.dialect)
                return try route(members, isBatch: isBatch)
            }
        } catch let error as DecodingError where onDrop != nil {
            try reject(error, .parseError)
            return []
        } catch { throw JSONRPCError(error) }
    }

    private func route(_ members: [Envelope.Member], isBatch: Bool) throws(JSONRPCError) -> [@Sendable () async -> Void] {
        let invalid = onDrop == nil ? members.lazy.compactMap(\.replyError).first : nil
        try invalid.map(JSONRPCError.decoding)?.raise()
        let batch = isBatch ? update { $0.openBatch() } : nil
        let operations = try members.map { member throws(JSONRPCError) in try route(member, in: batch) }
        update { $0.complete(batch) }
        return operations.compactMap(\.self)
    }

    private func route(_ member: Envelope.Member, in batch: UUID?) throws(JSONRPCError) -> (@Sendable () async -> Void)? {
        switch member {
        case .malformedControl(let error), .invalidReply(let error): onDrop?(.decoding(error))
        case .invalidRequest(let error): try reject(error, .invalidRequest, in: batch)
        case .interrupt(let id): update { $0.interrupt(id) }?()
        case .acknowledge(let id): update { $0.acknowledgeChunk(of: id) }?.resolve()
        case .ping where isOpen: try answer(wire.call(nil, method: "@effect/rpc/Pong", params: JSONValue?.none))
        case .ping, .pong: return nil
        case .eof: update { $0.refuseCalls(completing: onDrop != nil) }
        case .reply(let envelope) where onDrop == nil && envelope.isUncorrelated: throw envelope.failure()
        case .reply(let envelope): deliver(envelope, to: update { $0.receive(envelope.frame, for: envelope.id) })
        case .call(let envelope, let method) where onDrop == nil && envelope.frame == .notification: deliver(envelope, to: update { $0.listeners(of: method) })
        case .call(let envelope, let method): return try admit(envelope, method, in: batch)
        }
        return nil
    }

    private var isOpen: Bool { state.withLock { $0.input == .open } }

    private func reject(_ error: DecodingError, _ code: JSONRPCError.ErrorObject.Code, in batch: UUID? = nil) throws(JSONRPCError) {
        onDrop?(.decoding(error))
        let refusal = JSONRPCError.refused(.init(code: code, message: code == .parseError ? "Parse error" : "Invalid Request"))
        try answer(isOpen ? wire.refusal(wire.dialect.uncorrelated, by: refusal)?.message : nil, in: batch)
    }

    private func answer(_ message: Data?, to id: Envelope.ID? = nil, in batch: UUID? = nil) throws(JSONRPCError) {
        try message.map { message throws(JSONRPCError) in try update { held throws(JSONRPCError) in try held.answer(message, to: id, in: batch) } }
    }

    // --- [CALLS]

    private func admit(_ envelope: Envelope, _ method: String, in batch: UUID?) throws(JSONRPCError) -> (@Sendable () async -> Void)? {
        var call = Call(envelope.id, in: batch)
        do throws(JSONRPCError) { try update { held throws(JSONRPCError) in try held.admit(call) } } catch {
            switch (error, envelope.id) {
            case (.closed, _): return nil
            case (.atCapacity, let id?):
                let refusal = try wire.refusal(id, by: error)
                Incoming.Call(method, in: envelope).record((error, refusal?.code), under: id)
                try answer(refusal?.message, to: id, in: batch)
            default: onDrop?(error)
            }
            return nil
        }
        let incoming = envelope.incoming(method, read)
        let isReadable = if case .success = incoming { true } else { false }
        let success = try envelope.discards && isReadable ? wire.encoded(Message(jsonrpc: wire.dialect.version, id: envelope.id, result: JSONValue.null)) : nil
        try success.map { success throws(JSONRPCError) in try update { held throws(JSONRPCError) in try held.discard(&call, answering: success) } }
        switch envelope.id {
        case nil: return { [self, call] in _ = await answer(call, incoming) }
        case let id?:
            let observed = Incoming.Call(isReadable ? method : nil, in: envelope)
            return { [self, call] in await observed.recorded(under: id) { await answer(call, incoming) } }
        }
    }

    private func answer(_ call: Call, _ incoming: Result<Incoming, JSONRPCError>) async -> (error: any Error, code: JSONRPCError.ErrorObject.Code?)? {
        let performed = await Result { () async throws(any Error) in
            try await Task.race(
                { [self] () async throws(any Error) -> Data? in
                    switch call.ending.result {
                    case let outcome?: try outcome.get()
                    case nil: try await incoming.get().perform(self, call.replyID)
                    }
                }, against: call.ending.outcome)
        }
        do throws(JSONRPCError) {
            try JSONRPCError.checkCancellation()
            switch performed {
            case .success(let message):
                try update { held throws(JSONRPCError) in try held.finish(call, with: message) }
                return nil
            case .failure(let error):
                let refusal = try call.replyID.flatMap { id throws(JSONRPCError) in try wire.refusal(id, by: error) }
                let drop = call.replyID == nil && !error.isCancellation ? onDrop : nil
                drop?(JSONRPCError(error))
                try update { held throws(JSONRPCError) in try held.finish(call, with: refusal?.message) }
                return (error, refusal?.code)
            }
        } catch .cancelled { return nil } catch {
            close(throwing: error)
            return (error, nil)
        }
    }
}
