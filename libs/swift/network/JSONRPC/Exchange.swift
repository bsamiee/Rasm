internal import Concurrency
internal import Encoding
internal import Foundation
internal import NIOCore

// --- [TYPES] ---------------------------------------------------------------------------

struct Request: Sendable {
    enum Phase: Sendable { case pending, unanswered, granted, buffered, due, interrupting }

    let id = Envelope.ID()
    let sent = Deferred<Void, JSONRPCError>()
    let receive: @Sendable (Envelope, Phase) throws(JSONRPCError) -> Void
    let finish: @Sendable (JSONRPCError) -> Void
    var phase = Phase.pending

    fileprivate var isLive: Bool { phase != .pending && phase != .interrupting }

    fileprivate var taken: Self? {
        var taken = self
        taken.phase = phase == .pending ? .unanswered : .granted
        return phase == .interrupting ? nil : taken
    }

    fileprivate mutating func deliver() { phase = phase == .buffered ? .due : phase }

    func end(_ error: JSONRPCError) {
        sent.resolve(with: .failure(error))
        finish(error)
    }
}

struct Call: Sendable {
    fileprivate enum Phase: Sendable {
        case running
        case streaming(unacknowledged: Deferred<Void, Never>?)
        case stopped
    }

    let id: Envelope.ID
    let ending = Deferred<Data?, any Error>()
    fileprivate(set) var replyID: Envelope.ID?
    fileprivate var batch: UUID?
    fileprivate var phase = Phase.running
    fileprivate var holds = 1

    init(_ id: Envelope.ID?, in batch: UUID?) { (self.id, replyID, self.batch) = (id ?? Envelope.ID(), id, id == nil ? nil : batch) }

    fileprivate mutating func beginStream() {
        phase =
            switch phase {
            case .running: .streaming(unacknowledged: nil)
            case .streaming, .stopped: phase
            }
    }
}

struct Exchange: Sendable {
    enum Input: Comparable, Sendable { case open, refusing, finished, ended, closed }

    enum Activity: Sendable { case writing, drained, waiting }

    struct Record: Sendable {
        enum Purpose: Equatable, Sendable {
            case reply
            case chunk(Envelope.ID)
            case request(Envelope.ID)
            case notification(ObjectIdentifier)
        }

        let message: @Sendable () throws(JSONRPCError) -> Data
        let purpose: Purpose
        var charge = 0
        var releases: [Envelope.ID] = []
        var sent: Deferred<Void, JSONRPCError>?
        var acknowledgement: Deferred<Void, Never>?
    }

    private struct Batch: Sendable {
        var outstanding = 1
        var ids = Set<Envelope.ID>()
        var bytes = Data("[".utf8)
        var charge = 0
        var releases: [Envelope.ID] = []

        var record: Record? { bytes.count == 1 ? nil : Record(message: { [bytes] in bytes.dropLast() + Data("]".utf8) }, purpose: .reply, charge: charge, releases: releases) }
    }

    private let wire: Wire
    private(set) var input = Input.open
    private var hasStarted = false
    private var ending: JSONRPCError?
    private var requests: [Envelope.ID: Request] = [:]
    private var listeners: [Envelope.ID: (method: UTF8Key, request: Request)] = [:]
    private var calls: [Envelope.ID: Call] = [:]
    private var refused = Set<Envelope.ID>()
    private var batches: [UUID?: Batch] = [:]
    private var charged = 0
    private var queue = CircularBuffer<Record>()

    init(over wire: Wire) { self.wire = wire }

    var activity: Activity {
        let isDrained = (input == .finished || input == .ended) && calls.isEmpty && batches.isEmpty
        return !queue.isEmpty ? .writing : isDrained ? .drained : .waiting
    }

    // --- [LIFECYCLE]

    mutating func start() throws(JSONRPCError) {
        try ending?.raise()
        try JSONRPCError.require(!hasStarted, .alreadyRunning)
        hasStarted = true
    }

    mutating func refuseCalls(completing: Bool) { input = max(input, completing ? .finished : .refusing) }

    mutating func endInput() -> [@Sendable () -> Void] {
        input = max(input, .ended)
        let streams = Array(calls.keys).compactMap { id in interrupt(id, onlyStream: true) }
        let unsent: [Record] = queue.filter { $0.purpose != .reply }
        queue.removeAll { $0.purpose != .reply }
        charged -= unsent.reduce(0) { total, record in total + record.charge }
        return streams + unsent.compactMap(\.sent).map { sent in { @Sendable () -> Void in sent.resolve(with: .failure(.closed)) } }
    }

    mutating func close(_ proposed: JSONRPCError?) -> (unsent: [Deferred<Void, JSONRPCError>], ended: [Request]) {
        var closed = Self(over: wire)
        (closed.input, closed.hasStarted, closed.ending) = (.closed, hasStarted, ending ?? proposed)
        let ends = closed.ending != nil
        closed.requests = ends ? [:] : requests
        closed.listeners = ends ? [:] : listeners
        let previous = exchange(&self, with: closed)
        return (previous.queue.compactMap(\.sent), ends ? Array(previous.requests.values) + previous.listeners.values.map(\.request) : [])
    }

    // --- [OUTPUT]

    mutating func take() -> (message: @Sendable () throws(JSONRPCError) -> Data, sent: Deferred<Void, JSONRPCError>?)? {
        queue.popFirst().map { record in
            charged -= record.charge
            refused.subtract(record.releases)
            record.releases.forEach { release($0) }
            switch record.purpose {
            case .reply, .notification: return (record.message, record.sent)
            case .chunk(let id):
                calls[id]?.phase = .streaming(unacknowledged: record.acknowledgement)
                return (record.message, nil)
            case .request(let id):
                let sent = requests[id]?.sent
                requests[id] = requests[id].flatMap(\.taken)
                return (record.message, sent)
            }
        }
    }

    mutating func withdraw(_ purpose: Record.Purpose) {
        let removed = queue.firstIndex { $0.purpose == purpose }.map { queue.remove(at: $0) }
        charged -= removed?.charge ?? 0
    }

    private mutating func push(_ record: Record?) {
        switch record {
        case let record? where input < (record.purpose == .reply ? .closed : .ended): queue.append(record)
        default: return
        }
    }

    private mutating func push(_ control: String?, about id: Envelope.ID) {
        push(control.map { method in Record(message: { [wire] () throws(JSONRPCError) in try wire.control(method, id) }, purpose: .request(id)) })
    }

    private mutating func charge(_ bytes: Int) throws(JSONRPCError) {
        try JSONRPCError.require(bytes <= wire.maxMessageBytes - charged, .atCapacity)
        charged += bytes
    }

    // --- [REQUESTS]

    mutating func reserve(_ request: Request) throws(JSONRPCError) {
        try requireOpen()
        try JSONRPCError.require(requests.count < wire.maxConcurrentCalls, .atCapacity)
        requests[request.id] = request
    }

    mutating func submit(_ message: Data, for id: Envelope.ID) { push(Record(message: { message }, purpose: .request(id))) }

    mutating func notify(_ message: Data, _ sent: Deferred<Void, JSONRPCError>) throws(JSONRPCError) {
        try requireOpen()
        try charge(message.count)
        push(Record(message: { message }, purpose: .notification(ObjectIdentifier(sent)), charge: message.count, sent: sent))
    }

    mutating func receive(_ frame: JSONRPCError.Frame, for id: Envelope.ID?) -> [Request] {
        switch (id.flatMap { requests[$0] }, frame) {
        case (let request?, .chunk) where request.isLive:
            requests[request.id]?.phase = .buffered
            return [request]
        case (let request?, _) where request.isLive:
            withdraw(.request(request.id))
            requests[request.id] = nil
            return [request]
        default: return []
        }
    }

    mutating func deliver(_ id: Envelope.ID) { requests[id]?.deliver() }

    mutating func acknowledge(_ id: Envelope.ID) { push(requests[id]?.phase == .due ? wire.dialect.acknowledge : nil, about: id) }

    mutating func abandon(_ id: Envelope.ID) -> Request? {
        switch requests[id] {
        case let request? where request.phase != .interrupting:
            withdraw(.request(id))
            let cancel = request.isLive && input < .ended ? wire.dialect.cancel : nil
            requests[id]?.phase = .interrupting
            requests[id] = cancel == nil ? nil : requests[id]
            push(cancel, about: id)
            return request
        default: return listeners.removeValue(forKey: id)?.request
        }
    }

    private func requireOpen() throws(JSONRPCError) { try JSONRPCError.require(input < .ended, ending ?? .closed) }

    // --- [LISTENERS]

    mutating func listen(to method: String, _ request: Request) throws(JSONRPCError) {
        try ending?.raise()
        listeners[request.id] = (UTF8Key(method), request)
    }

    func listeners(of method: String) -> [Request] { input == .open ? listeners.values.filter { $0.method == UTF8Key(method) }.map(\.request) : [] }

    // --- [CALLS]

    mutating func admit(_ call: Call) throws(JSONRPCError) {
        try JSONRPCError.require(input == .open, .closed)
        let isRepeated = batches[call.batch]?.ids.insert(call.id).inserted == false || calls[call.id] != nil || refused.contains(call.id)
        try JSONRPCError.require(!isRepeated, .unexpected(.call))
        try JSONRPCError.require(calls.count < wire.maxConcurrentCalls, .atCapacity)
        calls[call.id] = call
        batches[call.batch]?.outstanding += 1
    }

    mutating func discard(_ call: inout Call, answering success: Data) throws(JSONRPCError) {
        calls[call.id]?.holds += 1
        try finish(call, with: success)
        (call.replyID, call.batch) = (nil, nil)
    }

    mutating func finish(_ call: Call, with message: Data?) throws(JSONRPCError) {
        switch message {
        case nil: release(call.id)
        case let message?: try answer(message, to: call.id, in: call.batch)
        }
        complete(call.batch)
    }

    mutating func interrupt(_ id: Envelope.ID, onlyStream: Bool = false) -> (@Sendable () -> Void)? {
        let outcome: Result<Data?, any Error>
        switch calls[id]?.phase {
        case .running? where !onlyStream: outcome = .failure(CancellationError())
        case .streaming?: outcome = .success(nil)
        case .running?, .stopped?, nil: return nil
        }
        calls[id]?.phase = .stopped
        withdraw(.chunk(id))
        return calls[id].map { call in { @Sendable () -> Void in call.ending.resolve(with: outcome) } }
    }

    private mutating func release(_ id: Envelope.ID) {
        calls[id]?.holds -= 1
        calls[id] = calls[id].flatMap { $0.holds > 0 ? $0 : nil }
    }

    // --- [ANSWERS]

    mutating func openBatch() -> UUID {
        let id = UUID()
        batches[id] = Batch()
        return id
    }

    mutating func complete(_ id: UUID?) {
        batches[id]?.outstanding -= 1
        switch batches[id] {
        case let batch? where batch.outstanding == 0:
            batches[id] = nil
            push(batch.record)
        default: return
        }
    }

    mutating func answer(_ message: Data, to id: Envelope.ID? = nil, in batch: UUID? = nil) throws(JSONRPCError) {
        let (releases, separator) = ([id].compactMap(\.self), batches[batch] == nil ? 0 : 1)
        try JSONRPCError.require(message.count + separator <= wire.maxMessageBytes - (batches[batch]?.bytes.count ?? 0), .overflow(limit: wire.maxMessageBytes))
        let holdsSlot = id.map { calls[$0] != nil } == true
        let cost = holdsSlot ? 0 : message.count + separator
        try charge(cost)
        refused.formUnion(holdsSlot ? [] : releases)
        switch batch {
        case nil: push(Record(message: { message }, purpose: .reply, charge: cost, releases: releases))
        case let batch?:
            batches[batch]?.bytes += message + Data(",".utf8)
            batches[batch]?.charge += cost
            batches[batch]?.releases += releases
        }
    }

    // --- [STREAMS]

    mutating func beginStream(_ id: Envelope.ID) -> Bool {
        calls[id]?.beginStream()
        return input < .ended
    }

    mutating func stream(_ chunk: Data, _ acknowledgement: Deferred<Void, Never>, for id: Envelope.ID) {
        switch calls[id]?.phase {
        case .streaming(nil)?: push(Record(message: { chunk }, purpose: .chunk(id), acknowledgement: acknowledgement))
        default: return
        }
    }

    mutating func acknowledgeChunk(of id: Envelope.ID) -> Deferred<Void, Never>? {
        switch calls[id]?.phase {
        case .streaming(let acknowledgement?)?:
            calls[id]?.phase = .streaming(unacknowledged: nil)
            return acknowledgement
        default: return nil
        }
    }
}
