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

    init(
        over wire: Wire, grace: Duration, onDrop: (@Sendable (JSONRPCError) -> Void)? = nil, onOpen: @escaping @Sendable () -> Void = {},
        _ read: @escaping @Sendable (String, Envelope) throws(any Error) -> Incoming
    ) {
        (self.wire, self.grace, self.onDrop, self.onOpen, self.read) = (wire, grace, onDrop, onOpen, read)
        state = Mutex(Exchange(over: wire))
    }

    private var isOpen: Bool { state.withLock { $0.input == .open } }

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
        async let _: Void = receive(messages)
        let failure = await JSONRPCError.failure { () async throws(JSONRPCError) in
            try await Task.race({ [self] () async throws(JSONRPCError) in try await send(with: write) }, against: { [completion] in await completion.outcome()?.failure.map(Result.failure) })
        }
        close(throwing: failure)
        try state.withLock(\.failure)?.raise()
    }

    func close(throwing failure: JSONRPCError? = nil, ending: JSONRPCError? = nil) {
        let (unsent, ended) = state.withLock { $0.close(ending, throwing: failure) }
        let error = ending ?? failure ?? .closed
        completion.resolve(with: failure.map(Result.failure) ?? .success(()))
        arrivals.continuation.finish()
        unsent.forEach { $0.resolve(with: .failure(error)) }
        ended.forEach { $0.end(error) }
        opened.resolve(with: .failure(error))
    }

    // --- [REQUESTS]

    func send<Params: Encodable & Sendable>(_ request: Request?, _ method: String, _ params: Params?) async throws(JSONRPCError) {
        let sent = Deferred<Void, JSONRPCError>()
        try await withTaskCancellationHandler { () async throws(JSONRPCError) in
            try update { held throws(JSONRPCError) in try held.reserve(request, sending: sent) }
            _ = try await opened.value()
            let message = Result { () throws(JSONRPCError) in try wire.call(request?.id, method: method, params: params) }
            try update { held throws(JSONRPCError) in try held.submit(message, for: request?.id, sent: sent) }
            try await sent.wait().get()
            try JSONRPCError.checkCancellation()
        } onCancel: {
            let cancelled = self.update { held in
                switch request {
                case let request?: held.abandon(request.id)?.pending
                case nil: held.withdraw(.notification(ObjectIdentifier(sent)))
                }
            }
            cancelled?.resolve(with: .failure(.cancelled))
        }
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
        let transfers = arrivals.stream.compactMap { [self] _ in Task.isCancelled ? nil : update { $0.take() } }
        try await transfers.forEach { transfer async throws(JSONRPCError) in
            let message = try transfer.message()
            transfer.sent?.resolve()
            try await wire.clock.expiring(after: wire.timeout) { () async throws(JSONRPCError) in try await JSONRPCError.catching { try await write(message) } }
        }
        try JSONRPCError.checkCancellation()
    }

    // --- [INPUT]

    private func receive(_ messages: some AsyncSequence<Data, any Error> & Sendable) async {
        async let _: Void = withDiscardingTaskGroup { group in
            do {
                try await messages.forEach { data in
                    try Task.checkCancellation()
                    try dispatch(data).forEach { operation in group.addTask { await operation() } }
                }
                try Task.checkCancellation()
                await endInput()
            } catch where !Task.isCancelled { close(throwing: JSONRPCError(error)) } catch {}
        }
        _ = await completion.outcome()
        close()
    }

    private func endInput() async {
        update { $0.endInput() }.forEach { $0() }
        let departed = await Result { () async throws(JSONRPCError) in try await wire.clock.expiring(after: grace) { [departure] () async throws(JSONRPCError) in await departure.outcome() } }
        switch departed {
        case .success(.success?) where completion.resolve(): onDrop?(.closed)
        case .failure(let error) where completion.resolve(): onDrop?(error)
        case .success, .failure: return
        }
    }

    private func dispatch(_ data: Data) throws(JSONRPCError) -> [@Sendable () async -> Void] {
        do {
            return try wire.decoder.read(data) { [self] decoder throws(any Error) in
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
        let isReadable = incoming.success != nil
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
                    try Task.checkCancellation()
                    return try await state.withLock({ $0.canStart(call.id) }) ? incoming.get().perform().encoded(for: call.replyID, on: self) : nil
                }, against: call.ending.outcome)
        }
        do throws(JSONRPCError) {
            try JSONRPCError.checkCancellation()
            let selected = update { $0.claim(call.id) } ? performed : await call.ending.wait()
            switch selected {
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
