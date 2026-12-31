internal import Concurrency
internal import Encoding
internal import Foundation
internal import NIOCore

// --- [TYPES] ---------------------------------------------------------------------------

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

        consuming func reply() -> Record? {
            bytes[bytes.endIndex - 1] = UInt8(ascii: "]")
            return bytes.count == 1 ? nil : Record(message: { [bytes] in bytes }, purpose: .reply, charge: charge, releases: releases)
        }
    }

    private let wire: Wire
    private(set) var input = Input.open
    private(set) var failure: JSONRPCError?
    private var hasStarted = false
    private var ending: JSONRPCError?
    private var requests: [Envelope.ID: Request] = [:]
    private var interrupts = Set<Envelope.ID>()
    private var listeners: [UTF8Key: [Envelope.ID: Request]] = [:]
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
        interrupts.removeAll()
        let streams = Array(calls.keys).compactMap { id in interrupt(id, onlyStream: true) }
        let unsent = queue.compactMap { record in record.sent.map { sent in (sent, record.charge) } }
        queue.removeAll { $0.purpose != .reply }
        charged -= unsent.reduce(0) { total, notification in total + notification.1 }
        return streams + unsent.map { sent, _ in { @Sendable () -> Void in sent.resolve(with: .failure(.closed)) } }
    }

    mutating func close(_ proposed: JSONRPCError?, throwing error: JSONRPCError?) -> (unsent: [Deferred<Void, JSONRPCError>], ended: [Request]) {
        var closed = Self(over: wire)
        (closed.input, closed.hasStarted, closed.ending) = (.closed, hasStarted, ending ?? proposed)
        closed.failure = failure ?? error
        let ends = closed.ending != nil
        closed.requests = ends ? [:] : requests
        closed.listeners = ends ? [:] : listeners
        let previous = exchange(&self, with: closed)
        return (previous.queue.compactMap(\.sent), ends ? Array(previous.requests.values) + previous.listeners.values.flatMap(\.values) : [])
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
                let sent = requests[id]?.pending
                requests[id]?.phase = sent == nil ? .granted : .unanswered
                interrupts.remove(id)
                return (record.message, sent)
            }
        }
    }

    @discardableResult mutating func withdraw(_ purpose: Record.Purpose) -> Deferred<Void, JSONRPCError>? {
        let removed = queue.firstIndex { $0.purpose == purpose }.map { queue.remove(at: $0) }
        charged -= removed?.charge ?? 0
        return removed?.sent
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

    mutating func reserve(_ request: Request?, sending sent: Deferred<Void, JSONRPCError>) throws(JSONRPCError) {
        try JSONRPCError.checkCancellation()
        try JSONRPCError.require(input < .ended, ending ?? .closed)
        switch request {
        case var request?:
            try JSONRPCError.require(requests.count + interrupts.count < wire.maxConcurrentCalls, .atCapacity)
            request.phase = .pending(sent)
            requests[request.id] = request
        case nil: return
        }
    }

    mutating func submit(_ encoded: consuming Result<Data, JSONRPCError>, for id: Envelope.ID?, sent: Deferred<Void, JSONRPCError>) throws(JSONRPCError) {
        try JSONRPCError.checkCancellation()
        switch id {
        case let id? where input >= .ended || requests[id]?.pending !== sent: return
        case let id?:
            let message = try encoded.get()
            push(Record(message: { message }, purpose: .request(id)))
        case nil:
            try JSONRPCError.require(input < .ended, ending ?? .closed)
            let message = try encoded.get()
            try charge(message.count)
            push(Record(message: { message }, purpose: .notification(ObjectIdentifier(sent)), charge: message.count, sent: sent))
        }
    }

    mutating func receive(_ frame: JSONRPCError.Frame, for id: Envelope.ID?) -> [Request] {
        switch id.flatMap({ requests[$0] }) {
        case let request? where request.pending == nil:
            withdraw(request)
            switch frame {
            case .chunk: requests[request.id]?.phase = .buffered
            default: requests[request.id] = nil
            }
            return [request]
        default: return []
        }
    }

    private mutating func withdraw(_ request: Request) {
        switch request.phase {
        case .pending, .due: withdraw(.request(request.id))
        default: return
        }
    }

    mutating func deliver(_ id: Envelope.ID) {
        switch requests[id]?.phase {
        case .buffered?: requests[id]?.phase = .due
        default: return
        }
    }

    mutating func acknowledge(_ id: Envelope.ID) {
        switch requests[id]?.phase {
        case .due?: push(wire.dialect.acknowledge, about: id)
        default: return
        }
    }

    mutating func abandon(_ id: Envelope.ID) -> Request? {
        requests.removeValue(forKey: id).map { request in
            withdraw(request)
            switch wire.dialect.cancel {
            case let cancel? where request.pending == nil && input < .ended:
                interrupts.insert(id)
                push(cancel, about: id)
            default: ()
            }
            return request
        }
    }

    // --- [LISTENERS]

    mutating func listen(to method: String, _ request: Request) throws(JSONRPCError) {
        try ending?.raise()
        listeners[UTF8Key(method), default: [:]][request.id] = request
    }

    func listeners(of method: String) -> [Request] { input == .open ? listeners[UTF8Key(method)].map { Array($0.values) } ?? [] : [] }

    mutating func removeListener(_ id: Envelope.ID, from method: String) -> Request? {
        let key = UTF8Key(method)
        let removed = listeners[key]?.removeValue(forKey: id)
        _ = listeners[key]?.isEmpty == true ? listeners.removeValue(forKey: key) : nil
        return removed
    }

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

    func canStart(_ id: Envelope.ID) -> Bool { if case .running? = calls[id]?.phase { true } else { false } }

    mutating func claim(_ id: Envelope.ID) -> Bool {
        switch calls[id]?.phase {
        case .stopped?: return false
        default:
            calls[id]?.phase = .answered
            return true
        }
    }

    mutating func interrupt(_ id: Envelope.ID, onlyStream: Bool = false) -> (@Sendable () -> Void)? {
        let outcome: Result<Data?, any Error>
        switch calls[id]?.phase {
        case .running? where !onlyStream: outcome = .failure(CancellationError())
        case .streaming? where !onlyStream:
            withdraw(.chunk(id))
            outcome = .success(nil)
        case .streaming?: outcome = .success(nil)
        case .running?, .stopped?, .answered?, nil: return nil
        }
        calls[id]?.phase = .stopped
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
        let completed = batches[id]?.outstanding == 0 ? batches.removeValue(forKey: id) : nil
        push(completed?.reply())
    }

    mutating func answer(_ message: Data, to id: Envelope.ID? = nil, in batch: UUID? = nil) throws(JSONRPCError) {
        let releases = [id].compactMap(\.self)
        let used = batches[batch]?.bytes.count ?? 0
        let size = message.count + (used == 0 ? 0 : 1)
        try JSONRPCError.require(size <= wire.maxMessageBytes - used, .overflow(limit: wire.maxMessageBytes))
        let holdsSlot = id.map { calls[$0] != nil } == true
        let cost = holdsSlot ? 0 : size + (used == 1 ? 1 : 0)
        try charge(cost)
        refused.formUnion(holdsSlot ? [] : releases)
        switch batch {
        case nil: push(Record(message: { message }, purpose: .reply, charge: cost, releases: releases))
        case let batch?:
            batches[batch]?.bytes.append(message)
            batches[batch]?.bytes.append(UInt8(ascii: ","))
            batches[batch]?.charge += cost
            batches[batch]?.releases += releases
        }
    }

    // --- [STREAMS]

    mutating func beginStream(_ id: Envelope.ID) -> Bool {
        switch calls[id]?.phase {
        case .running? where input < .ended:
            calls[id]?.phase = .streaming(unacknowledged: nil)
            return true
        default: return false
        }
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

    func end(_ error: JSONRPCError) {
        pending?.resolve(with: .failure(error))
        finish(error)
    }
}

struct Call: Sendable {
    fileprivate enum Phase: Sendable {
        case running
        case streaming(unacknowledged: Deferred<Void, Never>?)
        case stopped, answered
    }

    let id: Envelope.ID
    let ending = Deferred<Data?, any Error>()
    fileprivate(set) var replyID: Envelope.ID?
    fileprivate var batch: UUID?
    fileprivate var phase = Phase.running
    fileprivate var holds = 1

    init(_ id: Envelope.ID?, in batch: UUID?) { (self.id, replyID, self.batch) = (id ?? Envelope.ID(), id, id == nil ? nil : batch) }
}
