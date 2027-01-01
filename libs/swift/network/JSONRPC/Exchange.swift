internal import Concurrency
internal import Encoding
internal import Foundation
internal import NIOCore

// --- [TYPES] ---------------------------------------------------------------------------

struct Exchange: Sendable {
    enum Input: Comparable, Sendable { case open, refusing, finished, ended, closed }
    enum Activity: Sendable { case writing, drained, waiting }

    enum Record: Sendable {
        case reply(Data, charge: Int, releases: [Envelope.ID])
        case chunk(Data, Envelope.ID, Deferred<Void, Never>)
        case request(Data, Envelope.ID, Deferred<Void, JSONRPCError>)
        case control(String, Envelope.ID)
        case notification(Data, Deferred<Void, JSONRPCError>)

        fileprivate var notification: (sent: Deferred<Void, JSONRPCError>, charge: Int)? { if case .notification(let data, let sent) = self { (sent, data.count) } else { nil } }

        func beginWrite(over wire: Wire) throws(JSONRPCError) -> Data {
            switch self {
            case .reply(let data, _, _), .chunk(let data, _, _): return data
            case .control(let method, let id): return try wire.control(method, id)
            case .request(let data, _, let sent), .notification(let data, let sent):
                sent.resolve()
                return data
            }
        }
    }

    private struct Batch: Sendable {
        var outstanding = 1
        var ids = Set<Envelope.ID>()
        var bytes = Data("[".utf8)
        var charge = 0
        var releases: [Envelope.ID] = []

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
        let unsent = queue.compactMap(\.notification)
        queue.removeAll { record in if case .reply = record { false } else { true } }
        charged -= unsent.lazy.map(\.charge).reduce(0, +)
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
        return (previous.queue.compactMap { $0.notification?.sent }, ends ? Array(previous.requests.values) + previous.listeners.values.flatMap(\.values) : [])
    }

    // --- [OUTPUT]

    mutating func take() -> Record? {
        let record = queue.popFirst()
        switch record {
        case .reply(_, let charge, let releases):
            charged -= charge
            refused.subtract(releases)
            releases.forEach { release($0) }
        case .chunk(_, let id, let acknowledgement): calls[id]?.phase = .streaming(unacknowledged: acknowledgement)
        case .control(_, let id):
            requests[id]?.phase = .granted
            interrupts.remove(id)
        case .request(_, let id, _): requests[id]?.phase = .unanswered
        case .notification(let message, _): charged -= message.count
        case nil: break
        }
        return record
    }

    mutating func withdraw(_ sent: Deferred<Void, JSONRPCError>) {
        let removed = queue.firstIndex { $0.notification?.sent === sent }.flatMap { queue.remove(at: $0).notification }
        charged -= removed?.charge ?? 0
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
        case let id?: queue.append(.request(try encoded.get(), id, sent))
        case nil:
            try JSONRPCError.require(input < .ended, ending ?? .closed)
            let message = try encoded.get()
            try charge(message.count)
            queue.append(.notification(message, sent))
        }
    }

    mutating func receive(_ frame: JSONRPCError.Frame, for id: Envelope.ID?) -> Request? {
        id.flatMap { requests[$0] }.flatMap { request in
            switch request.phase {
            case .pending: return nil
            case .unanswered, .granted, .buffered, .due:
                withdraw(request)
                switch frame {
                case .chunk: requests[request.id]?.phase = .buffered
                default: requests[request.id] = nil
                }
                return request
            }
        }
    }

    private mutating func withdraw(_ request: Request) {
        let id = request.id
        switch request.phase {
        case .pending: queue.removeAll { record in if case .request(_, id, _) = record { true } else { false } }
        case .due: queue.removeAll { record in if case .control(_, id) = record { true } else { false } }
        case .unanswered, .granted, .buffered: return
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
        case (.due, let method?) where input < .ended: queue.append(.control(method, id))
        default: break
        }
    }

    mutating func abandon(_ id: Envelope.ID) {
        let request = requests.removeValue(forKey: id)
        request.map { withdraw($0) }
        switch (request, wire.dialect.cancel) {
        case (let request?, let cancel?) where request.pending == nil && input < .ended:
            interrupts.insert(id)
            queue.append(.control(cancel, id))
        default: break
        }
    }

    // --- [LISTENERS]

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
            queue.removeAll { record in if case .chunk(_, id, _) = record { true } else { false } }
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
        completed?.reply().map { queue.append($0) }
    }

    mutating func answer(_ message: Data, to id: Envelope.ID? = nil, in batch: UUID? = nil) throws(JSONRPCError) {
        switch input {
        case .closed: return
        case .open, .refusing, .finished, .ended: break
        }
        let releases = id.map { [$0] } ?? []
        let used = batches[batch]?.bytes.count ?? 0
        let size = message.count + (used == 0 ? 0 : 1)
        try JSONRPCError.require(size <= wire.maxMessageBytes - used, .overflow(limit: wire.maxMessageBytes))
        let holdsSlot = id.map { calls[$0] != nil } == true
        let cost = holdsSlot ? 0 : size + (used == 1 ? 1 : 0)
        try charge(cost)
        refused.formUnion(holdsSlot ? [] : releases)
        switch batch {
        case nil: queue.append(.reply(message, charge: cost, releases: releases))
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
            end(error)
            peer.update { $0.abandon(id) }
        }
    }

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
