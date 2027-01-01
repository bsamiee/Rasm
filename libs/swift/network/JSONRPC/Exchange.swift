internal import Concurrency
internal import Encoding
internal import Foundation
internal import NIOCore

// --- [TYPES] ---------------------------------------------------------------------------

struct Exchange: ~Copyable, Sendable {
    enum Input: Comparable, Sendable { case open, refusing, finished, ended, closed }

    enum Record: Sendable {
        case reply(Data, charge: Int, releases: [Envelope.ID])
        case chunk(Data, Envelope.ID, Deferred<Void, Never>)
        case send(Data, Envelope.ID?, Deferred<Void, JSONRPCError>)
        case acknowledge(String, Envelope.ID)
        case interrupt(String, Envelope.ID)

        fileprivate var notification: (sent: Deferred<Void, JSONRPCError>, charge: Int)? { if case .send(let data, nil, let sent) = self { (sent, data.count) } else { nil } }

        consuming func beginWrite(over wire: Wire) throws(JSONRPCError) -> Data {
            switch consume self {
            case .reply(let data, _, _), .chunk(let data, _, _): return data
            case .acknowledge(let method, let id), .interrupt(let method, let id): return try wire.control(method, id)
            case .send(let data, _, let sent):
                sent.resolve()
                return data
            }
        }
    }

    private enum Call: Sendable {
        case running
        case streaming(unacknowledged: Deferred<Void, Never>?)
        case interrupted, answered
    }

    private struct Batch: Sendable {
        var outstanding = 1
        var ids = Set<Envelope.ID>()
        var bytes = Data("[".utf8)
        var charge = 0
        var releases: [Envelope.ID] = []

        mutating func append(_ message: Data, releasing id: Envelope.ID?, charging cost: Int) {
            bytes.append(message)
            bytes.append(UInt8(ascii: ","))
            charge += cost
            releases.append(contentsOf: id.map { [$0] } ?? [])
        }

        consuming func reply() -> Record? {
            bytes[bytes.endIndex - 1] = UInt8(ascii: "]")
            return bytes.count == 1 ? nil : .reply(bytes, charge: charge, releases: releases)
        }
    }

    private let wire: Wire
    private(set) var input = Input.open
    private(set) var failure: JSONRPCError?
    private var hasStarted = false
    private var ending: JSONRPCError?
    private var requests: [Envelope.ID: Request] = [:]
    private var interrupts = 0
    private var listeners: [UTF8Key: [Envelope.ID: Request]] = [:]
    private var calls: [Envelope.ID: (phase: Call, stop: Deferred<Void, Never>?, batch: UUID?, holds: Int)] = [:]
    private var notifications = 0
    private var refused = Set<Envelope.ID>()
    private var batches: [UUID: Batch] = [:]
    private var charged = 0
    private var queue = CircularBuffer<Record>()
    var writer: Continuation<Record?, Never>?

    init(over wire: Wire) { self.wire = wire }

    // --- [LIFECYCLE] -------------------------------------------------------------------

    mutating func start() throws(JSONRPCError) {
        try ending?.raise()
        try JSONRPCError.require(!hasStarted, .alreadyRunning)
        hasStarted = true
    }

    mutating func refuseCalls(completing: Bool) { input = max(input, completing ? .finished : .refusing) }

    mutating func endInput() -> (streams: [Deferred<Void, Never>], notifications: [Deferred<Void, JSONRPCError>]) {
        input = max(input, .ended)
        interrupts = 0
        let streaming = calls.compactMap { id, call -> Envelope.ID? in if case .streaming = call.phase { id } else { nil } }
        var unsent: [Deferred<Void, JSONRPCError>] = []
        queue.removeAll { record in
            switch record {
            case .reply: return false
            case .send(let data, nil, let sent):
                charged -= data.count
                unsent.append(sent)
            case .send, .chunk, .acknowledge, .interrupt: break
            }
            return true
        }
        return (streaming.compactMap { stop($0, as: .answered) }, unsent)
    }

    mutating func close(_ proposed: JSONRPCError?, throwing error: JSONRPCError?) -> Self? {
        failure = failure ?? error
        switch (input, ending, proposed) {
        case (.closed, .some, _), (.closed, _, nil): return nil
        default: break
        }
        ending = ending ?? proposed
        var closed = Self(over: wire)
        (closed.input, closed.hasStarted, closed.ending, closed.failure) = (.closed, hasStarted, ending, failure)
        switch ending {
        case nil:
            swap(&closed.requests, &requests)
            swap(&closed.listeners, &listeners)
        case .some: break
        }
        return exchange(&self, with: closed)
    }

    var reason: JSONRPCError { ending ?? failure ?? .closed }

    consuming func finish() {
        let error = reason
        writer.take()?.resume(returning: nil)
        queue.forEach { $0.notification?.sent.resolve(with: .failure(error)) }
        requests.values.forEach { $0.end(error) }
        listeners.values.forEach { group in group.values.forEach { $0.end(error) } }
    }

    // --- [OUTPUT] ----------------------------------------------------------------------

    mutating func transfer(to waiting: inout Continuation<Record?, Never>?) -> (record: Record?, drained: Bool) {
        let record = writer == nil ? nil : queue.popFirst()
        switch record {
        case nil: break
        case .reply(_, let charge, let releases):
            charged -= charge
            releases.forEach { release($0) }
        case .chunk(_, let id, let acknowledgement): calls[id]?.phase = .streaming(unacknowledged: acknowledgement)
        case .acknowledge(_, let id): requests[id]?.phase = .granted
        case .interrupt: interrupts -= 1
        case .send(_, let id?, _): requests[id]?.phase = .unanswered
        case .send(let message, nil, _): charged -= message.count
        }
        let drained = (input == .finished || input == .ended) && queue.isEmpty && calls.isEmpty && notifications == 0 && batches.isEmpty
        input = drained ? .closed : input
        waiting = record != nil || input == .closed ? writer.take() : nil
        return (record, drained)
    }

    private mutating func withdraw(where matches: (Record) -> Bool) {
        let removed = queue.firstIndex(where: matches).map { queue.remove(at: $0) }
        charged -= removed?.notification?.charge ?? 0
    }

    private mutating func charge(_ bytes: Int) throws(JSONRPCError) {
        try JSONRPCError.require(bytes <= wire.maxMessageBytes - charged, .atCapacity)
        charged += bytes
    }

    // --- [REQUESTS] --------------------------------------------------------------------

    mutating func reserve(_ request: Request?, sending sent: Deferred<Void, JSONRPCError>) throws(JSONRPCError) {
        try JSONRPCError.checkCancellation()
        try JSONRPCError.require(input < .ended, ending ?? .closed)
        switch request {
        case var request?:
            try JSONRPCError.require(requests.count + interrupts < wire.maxConcurrentCalls, .atCapacity)
            request.phase = .pending(sent)
            requests[request.id] = request
        case nil: return
        }
    }

    mutating func submit(_ encoded: consuming Result<Data, JSONRPCError>, for id: Envelope.ID?, sent: Deferred<Void, JSONRPCError>) throws(JSONRPCError) {
        try JSONRPCError.checkCancellation()
        switch id {
        case let id? where input >= .ended || requests[id]?.pending !== sent: return
        case .some: break
        case nil: try JSONRPCError.require(input < .ended, ending ?? .closed)
        }
        let message = try encoded.get()
        try charge(id == nil ? message.count : 0)
        queue.append(.send(message, id, sent))
    }

    mutating func receive(_ frame: JSONRPCError.Frame, for id: Envelope.ID?) -> Request? {
        switch id.flatMap({ requests[$0] }) {
        case let request? where request.pending == nil && input < .ended:
            withdraw(request.phase, for: request.id)
            switch frame {
            case .chunk: requests[request.id]?.phase = .buffered
            default: requests[request.id] = nil
            }
            return request
        default: return nil
        }
    }

    mutating func withdraw(_ sent: Deferred<Void, JSONRPCError>) { withdraw { record in if case .send(_, _, let receipt) = record { receipt === sent } else { false } } }

    private mutating func withdraw(_ phase: Request.Phase?, for id: Envelope.ID) {
        switch phase {
        case .pending(let sent): withdraw(sent)
        case .due: withdraw { record in if case .acknowledge(_, id) = record { true } else { false } }
        case .unanswered, .granted, .buffered, nil: return
        }
    }

    mutating func deliver(_ id: Envelope.ID) {
        switch requests[id]?.phase {
        case .buffered: requests[id]?.phase = .due
        default: break
        }
    }

    mutating func acknowledge(_ id: Envelope.ID) {
        switch (requests[id]?.phase, wire.dialect.acknowledge) {
        case (.due, let method?) where input < .ended: queue.append(.acknowledge(method, id))
        default: break
        }
    }

    mutating func abandon(_ id: Envelope.ID) {
        let phase = requests.removeValue(forKey: id)?.phase
        withdraw(phase, for: id)
        switch (phase, wire.dialect.cancel) {
        case (nil, _), (.pending, _): return
        case (_, let cancel?) where input < .ended:
            interrupts += 1
            queue.append(.interrupt(cancel, id))
        default: break
        }
    }

    // --- [LISTENERS] -------------------------------------------------------------------

    mutating func listen(to method: String, _ request: Request) throws(JSONRPCError) {
        try ending?.raise()
        listeners[UTF8Key(method), default: [:]][request.id] = request
    }

    func listeners(of method: String) -> [Envelope.ID: Request].Values? { input == .open ? listeners[UTF8Key(method)]?.values : nil }

    mutating func removeListener(_ id: Envelope.ID, from method: String) -> Request? {
        let key = UTF8Key(method)
        let removed = listeners[key]?.removeValue(forKey: id)
        _ = listeners[key]?.isEmpty == true ? listeners.removeValue(forKey: key) : nil
        return removed
    }

    // --- [CALLS] -----------------------------------------------------------------------

    mutating func admit(_ id: Envelope.ID?, in batch: UUID?, canStream: Bool) -> Result<Deferred<Void, Never>?, JSONRPCError> {
        let available = calls.count + notifications < wire.maxConcurrentCalls
        switch id {
        case _ where input != .open: return .failure(.closed)
        case let id? where batch.flatMap({ batches[$0]?.ids.insert(id).inserted }) == false || calls[id] != nil: return .failure(.unexpected(.call))
        case let id? where !available: return .failure(refused.insert(id).inserted ? .atCapacity : .unexpected(.call))
        case let id? where refused.contains(id): return .failure(.unexpected(.call))
        case let id?:
            let stop: Deferred<Void, Never>? = wire.dialect.cancel != nil || canStream && wire.dialect.acknowledge != nil ? Deferred() : nil
            calls[id] = (.running, stop, batch, 1)
            batch.map { batch -> Void in batches[batch]?.outstanding += 1 }
            return .success(stop)
        case nil where available:
            notifications += 1
            return .success(nil)
        case nil: return .failure(.atCapacity)
        }
    }

    mutating func discard(_ id: Envelope.ID, answering success: Data) throws(JSONRPCError) {
        calls[id]?.holds += 1
        try finish(id, with: success)
    }

    mutating func finish(_ id: Envelope.ID?, with message: Data?) throws(JSONRPCError) {
        switch id {
        case _ where input == .closed: return
        case nil: notifications -= 1
        case let id?:
            let batch = calls[id]?.batch.take()
            switch message {
            case nil: release(id)
            case let message?: try answer(message, to: id, in: batch)
            }
            batch.map { complete($0) }
        }
    }

    func canStart(_ id: Envelope.ID?) -> Bool {
        switch id {
        case let id?: if case .running = calls[id]?.phase { true } else { false }
        case nil: input != .closed
        }
    }

    mutating func claim(_ id: Envelope.ID, with outcome: Result<Data?, any Error>) -> Result<Data?, any Error> {
        switch calls[id]?.phase {
        case .interrupted: return .failure(CancellationError())
        case .running, .streaming:
            calls[id]?.phase = .answered
            return outcome
        case .answered, nil: return .success(nil)
        }
    }

    private mutating func stop(_ id: Envelope.ID, as phase: Call) -> Deferred<Void, Never>? {
        calls[id]?.phase = phase
        return calls[id]?.stop.take()
    }

    mutating func interrupt(_ id: Envelope.ID) -> Deferred<Void, Never>? {
        switch calls[id]?.phase {
        case .running: return stop(id, as: .interrupted)
        case .streaming:
            withdraw { record in if case .chunk(_, id, _) = record { true } else { false } }
            return stop(id, as: .answered)
        case .interrupted, .answered, nil: return nil
        }
    }

    private mutating func release(_ id: Envelope.ID) {
        switch calls[id]?.holds {
        case nil: refused.remove(id)
        case 1: calls[id] = nil
        default: calls[id]?.holds -= 1
        }
    }

    // --- [ANSWERS] ---------------------------------------------------------------------

    mutating func openBatch() -> UUID {
        let id = UUID()
        batches[id] = Batch()
        return id
    }

    mutating func seal(_ id: UUID) {
        batches[id]?.ids.removeAll()
        complete(id)
    }

    private mutating func complete(_ id: UUID) {
        batches[id]?.outstanding -= 1
        let completed = batches[id]?.outstanding == 0 ? batches.removeValue(forKey: id) : nil
        completed?.reply().map { queue.append($0) }
    }

    mutating func answer(_ message: Data, to id: Envelope.ID? = nil, in batch: UUID? = nil) throws(JSONRPCError) {
        switch input {
        case .closed: return
        case .open, .refusing, .finished, .ended: break
        }
        let used = batch.flatMap { batches[$0]?.bytes.count } ?? 0
        let size = message.count + (used == 0 ? 0 : 1)
        try JSONRPCError.require(size <= wire.maxMessageBytes - used, .overflow(limit: wire.maxMessageBytes))
        let cost = id.flatMap { calls[$0] } == nil ? size + (used == 1 ? 1 : 0) : 0
        try charge(cost)
        switch batch {
        case nil: queue.append(.reply(message, charge: cost, releases: id.map { [$0] } ?? []))
        case let batch?: batches[batch]?.append(message, releasing: id, charging: cost)
        }
    }

    // --- [STREAMS] ---------------------------------------------------------------------

    mutating func beginStream(_ id: Envelope.ID) -> Bool {
        switch calls[id]?.phase {
        case .running where input < .ended:
            calls[id]?.phase = .streaming(unacknowledged: nil)
            return true
        default: return false
        }
    }

    mutating func stream(_ chunk: Data, _ acknowledgement: Deferred<Void, Never>, for id: Envelope.ID) {
        switch calls[id]?.phase {
        case .streaming(nil): queue.append(.chunk(chunk, id, acknowledgement))
        default: break
        }
    }

    mutating func acknowledgeChunk(of id: Envelope.ID) -> Deferred<Void, Never>? {
        switch calls[id]?.phase {
        case .streaming(let acknowledgement?):
            calls[id]?.phase = .streaming(unacknowledged: nil)
            return acknowledgement
        default: return nil
        }
    }
}

struct Request: Sendable {
    enum Phase: Sendable {
        case pending(Deferred<Void, JSONRPCError>)
        case unanswered, granted, buffered, due
    }

    let id = Envelope.ID()
    let receive: @Sendable (Envelope, Phase) throws(JSONRPCError) -> Void
    let finish: @Sendable (JSONRPCError) -> Void
    var phase = Phase.unanswered

    var pending: Deferred<Void, JSONRPCError>? { if case .pending(let sent) = phase { sent } else { nil } }

    func deliver(_ envelope: Envelope, on peer: Peer) {
        do throws(JSONRPCError) { try receive(envelope, phase) } catch {
            let stream = envelope.frame == .chunk ? peer : nil
            stream?.update { $0.abandon(id) }
            end(error)
        }
    }

    func end(_ error: JSONRPCError) {
        pending?.resolve(with: .failure(error))
        finish(error)
    }
}
