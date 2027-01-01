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

    init(
        over wire: Wire, grace: Duration, onDrop: (@Sendable (JSONRPCError) -> Void)? = nil, onOpen: @escaping @Sendable () -> Void = {},
        _ read: @escaping @Sendable (String, Envelope) throws(any Error) -> Incoming
    ) {
        (self.wire, self.grace, self.onDrop, self.onOpen, self.read) = (wire, grace, onDrop, onOpen, read)
        state = Mutex(Exchange(over: wire))
    }

    var input: Exchange.Input { state.withLock { $0.input } }

    @discardableResult func update<Value: Sendable, Failure: Error>(_ transition: (inout Exchange) throws(Failure) -> Value) throws(Failure) -> Value {
        var writer: Continuation<Exchange.Record?, Never>?
        let (value, transfer) = try state.withLock { held throws(Failure) in (try transition(&held), held.transfer(to: &writer)) }
        writer.take()?.resume(returning: transfer.record)
        (transfer.drained ? completion : nil)?.resolve()
        return value
    }

    // --- [LIFECYCLE] -------------------------------------------------------------------

    func run(
        _ messages: some AsyncSequence<Data, any Error> & Sendable, processIdentifier: ProcessIdentifier? = nil, write: @escaping @Sendable (Data) async throws(any Error) -> Void
    ) async throws(JSONRPCError) {
        try JSONRPCError.checkCancellation()
        switch input {
        case .open where opened.resolve(processIdentifier): onOpen()
        default: return
        }
        await withDiscardingTaskGroup { readers in
            async let writing: Void = send(with: write)
            _ = readers.addTaskUnlessCancelled { [self] in await receive(messages) }
            let result = await completion.outcome()
            readers.cancelAll()
            switch result {
            case .success?: await writing
            case .failure?: break
            case nil: close(throwing: .cancelled)
            }
        }
        try (state.withLock { $0.failure } ?? departure.result?.failure)?.raise()
        try JSONRPCError.checkCancellation()
    }

    func close(throwing failure: JSONRPCError? = nil, ending: JSONRPCError? = nil) { finish(state.withLock { $0.close(ending, throwing: failure) }) }

    private func finish(_ detached: consuming Exchange?, dropping drop: JSONRPCError? = nil) {
        switch consume detached {
        case let closed?:
            let closing = closed.input == .closed ? nil : completion
            closing?.resolve(with: closed.failure.map(Result.failure) ?? .success(()))
            opened.resolve(with: .failure(closed.reason))
            closed.finish()
            drop.map { onDrop?($0) }
        case nil: return
        }
    }

    // --- [REQUESTS] --------------------------------------------------------------------

    func send<Params: Encodable & Sendable>(_ request: Request?, _ method: String, _ params: Params?) async throws(JSONRPCError) {
        let sent = Deferred<Void, JSONRPCError>()
        try await withTaskCancellationHandler { () async throws(JSONRPCError) in
            try state.withLock { held throws(JSONRPCError) in try held.reserve(request, sending: sent) }
            _ = try await opened.value()
            let message = Result { () throws(JSONRPCError) in try wire.call(request?.id, method: method, params: params) }
            try update { held throws(JSONRPCError) in try held.submit(message, for: request?.id, sent: sent) }
            try await sent.value()
        } onCancel: {
            self.update { held in
                switch request {
                case let request?: held.abandon(request.id)
                case nil: held.withdraw(sent)
                }
            }
        }
    }

    // --- [OUTPUT] ----------------------------------------------------------------------

    private func send(with write: @escaping @Sendable (Data) async throws(any Error) -> Void) async {
        do throws(JSONRPCError) {
            while let record = try await next() {
                let message = try record.beginWrite(over: wire)
                try await wire.clock.expiring(after: wire.timeout) { () async throws(JSONRPCError) in
                    try JSONRPCError.checkCancellation()
                    try await JSONRPCError.catching { try await write(message) }
                }
            }
        } catch { close(throwing: error) }
    }

    private func next() async throws(JSONRPCError) -> Exchange.Record? {
        try JSONRPCError.checkCancellation()
        return await withContinuation(of: Exchange.Record?.self) { continuation in
            var waiting = Optional.some(continuation)
            update { $0.writer = waiting.take() }
        }
    }

    // --- [INPUT] -----------------------------------------------------------------------

    private func receive(_ messages: some AsyncSequence<Data, any Error> & Sendable) async {
        await withDiscardingTaskGroup { group in
            do {
                try await messages.forEach { data in
                    try Task.checkCancellation()
                    try dispatch(data).forEach { operation in try CancellationError.require(group.addTaskUnlessCancelled(operation: operation), .cancelled) }
                }
                try Task.checkCancellation()
                await endInput()
            } catch where !Task.isCancelled { close(throwing: JSONRPCError(error)) } catch {}
        }
    }

    private func endInput() async {
        let (streams, notifications) = update { $0.endInput() }
        streams.forEach { $0.resolve() }
        notifications.forEach { $0.resolve(with: .failure(.closed)) }
        switch input {
        case .ended:
            let ending = await JSONRPCError.failure { () async throws(JSONRPCError) in try await wire.clock.expiring(after: grace, departure.value) }
            let stopped = state.withLock { held in held.input == .ended && !Task.isCancelled ? held.close(nil, throwing: nil) : nil }
            finish(stopped, dropping: departure.result?.failure == nil ? ending ?? .closed : nil)
        default: return
        }
    }

    private func dispatch(_ data: Data) throws(JSONRPCError) -> [@Sendable @isolated(any) () async -> Void] {
        do {
            return try wire.decoder.read(data) { [self] decoder throws(any Error) in
                let (members, isBatch) = try Envelope.members(from: decoder, dialect: wire.dialect)
                let invalid = onDrop == nil ? members.lazy.compactMap(\.replyError).first : nil
                try invalid.map(JSONRPCError.decoding)?.raise()
                let batch = isBatch ? state.withLock { $0.openBatch() } : nil
                let operations = try members.compactMap { try route($0, in: batch) }
                batch.map { id in update { $0.seal(id) } }
                return operations
            }
        } catch let error as DecodingError where onDrop != nil {
            try reject(error, .parseError)
            return []
        } catch { throw JSONRPCError(error) }
    }

    private func route(_ member: Envelope.Member, in batch: UUID?) throws(JSONRPCError) -> (@Sendable @isolated(any) () async -> Void)? {
        switch member {
        case .malformedControl(let error), .invalidReply(let error): onDrop?(.decoding(error))
        case .invalidRequest(let error): try reject(error, .invalidRequest, in: batch)
        case .interrupt(let id): state.withLock { $0.interrupt(id) }?.resolve()
        case .acknowledge(let id): state.withLock { $0.acknowledgeChunk(of: id) }?.resolve()
        case .ping where input == .open: try answer(wire.call(nil, method: "@effect/rpc/Pong", params: JSONValue?.none))
        case .ping, .pong: return nil
        case .eof: update { $0.refuseCalls(completing: onDrop != nil) }
        case .reply(let envelope) where onDrop == nil && envelope.isUncorrelated: throw envelope.failure()
        case .reply(let envelope): state.withLock { $0.receive(envelope.frame, for: envelope.id) }?.deliver(envelope, on: self)
        case .call(let envelope, let method) where onDrop == nil && envelope.frame == .notification: state.withLock { $0.listeners(of: method) }?.forEach { $0.deliver(envelope, on: self) }
        case .call(let envelope, let method): return try admit(envelope, method, in: batch)
        }
        return nil
    }

    private func reject(_ error: DecodingError, _ code: JSONRPCError.ErrorObject.Code, in batch: UUID? = nil) throws(JSONRPCError) {
        onDrop?(.decoding(error))
        let refusal = JSONRPCError.refused(.init(code: code, message: code == .parseError ? "Parse error" : "Invalid Request"))
        try answer(input == .open ? wire.refusal(wire.dialect.uncorrelated, by: refusal)?.message : nil, in: batch)
    }

    private func answer(_ message: Data?, to id: Envelope.ID? = nil, in batch: UUID? = nil) throws(JSONRPCError) {
        try message.map { data throws(JSONRPCError) in try update { held throws(JSONRPCError) in try held.answer(data, to: id, in: batch) } }
    }

    // --- [CALLS] -----------------------------------------------------------------------

    private func admit(_ envelope: Envelope, _ method: String, in batch: UUID?) throws(JSONRPCError) -> (@Sendable @isolated(any) () async -> Void)? {
        switch state.withLock({ $0.admit(envelope.id, in: batch, canStream: onDrop != nil && !envelope.discards) }) {
        case .failure(.closed): return nil
        case .failure(let error):
            switch (error, envelope.id) {
            case (.atCapacity, let id?):
                let refusal = try wire.refusal(id, by: error)
                Incoming.Call(method, in: envelope).record((error, refusal?.code), under: id)
                try answer(refusal?.message, to: id, in: batch)
            default: onDrop?(error)
            }
            return nil
        case .success(let stop):
            let incoming = envelope.incoming(method, read)
            switch envelope.id {
            case nil: return { [self] in _ = await answer(incoming) }
            case let id?:
                let discard = envelope.discards && incoming.success != nil
                let success = try discard ? wire.encoded(Message(jsonrpc: wire.dialect.version, id: id, result: JSONValue.null)) : nil
                try success.map { data throws(JSONRPCError) in try update { held throws(JSONRPCError) in try held.discard(id, answering: data) } }
                let observed = Incoming.Call(incoming.success == nil ? nil : method, in: envelope)
                return { [self] in await observed.recorded(under: id) { await answer(incoming, for: id, discarding: discard, until: stop) } }
            }
        }
    }

    private func answer(
        _ incoming: Result<Incoming, JSONRPCError>, for id: Envelope.ID? = nil, discarding: Bool = false, until stop: Deferred<Void, Never>? = nil
    ) async -> (error: any Error, code: JSONRPCError.ErrorObject.Code?)? {
        let replyID = discarding ? nil : id
        @Sendable func perform() async throws(any Error) -> Data? {
            try Task.checkCancellation()
            return try await state.withLock({ $0.canStart(id) }) ? incoming.get().perform().encoded(replyID, self) : nil
        }
        let selected: Result<Data?, any Error>
        switch (id, stop) {
        case (let id?, let stop?):
            let performed = await Result { () async throws(any Error) in try await Task.race(perform) { await stop.outcome() == nil ? nil : .success(nil) } }
            selected = state.withLock { $0.claim(id, with: performed) }
        default: selected = await Result(catching: perform)
        }
        do throws(JSONRPCError) {
            try JSONRPCError.checkCancellation()
            let refusal = try selected.failure.flatMap { error throws(JSONRPCError) in
                let drop = replyID == nil && !error.isCancellation ? onDrop : nil
                drop?(JSONRPCError(error))
                return try replyID.flatMap { id throws(JSONRPCError) in try wire.refusal(id, by: error) }
            }
            try update { held throws(JSONRPCError) in try held.finish(id, with: selected.success ?? refusal?.message) }
            return selected.failure.map { ($0, refusal?.code) }
        } catch .cancelled { return nil } catch {
            close(throwing: error)
            return (error, nil)
        }
    }
}
