@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Concurrency
internal import Encoding
internal import OrderedCollections
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

struct RequestSchedule {
    struct Lease: Sendable {
        let handle: AXElementHandle
        var end: ContinuousClock.Instant?
        var isConfigured = false

        var id: ObjectIdentifier { ObjectIdentifier(handle.element) }

        static func reservation(for element: AXUIElement) -> Self? { element == ProcessRequests.system ? nil : Self(handle: AXElementHandle(element)) }
    }

    final class Request: Sendable {
        let worker: ProcessRequests
        let precedence: TaskPriority
        let deadline: ContinuousClock.Instant?
        let target: Lease?
        let complete: (@Sendable (Result<Request, AccessibilityError>) -> Void)?

        init(
            on worker: ProcessRequests, precedence: TaskPriority, target: AXElementHandle? = nil, until deadline: ContinuousClock.Instant?,
            complete: (@Sendable (Result<Request, AccessibilityError>) -> Void)? = nil
        ) {
            (self.worker, self.precedence, self.deadline, self.complete) = (worker, precedence, deadline, complete)
            self.target = target.flatMap { Lease.reservation(for: $0.element) }
        }

        var id: ObjectIdentifier { ObjectIdentifier(self) }
        var workerID: ObjectIdentifier { ObjectIdentifier(worker) }
        var refusal: AccessibilityError? { worker.termination ?? (deadline.map { $0 <= worker.currentInstant() } == true ? .system(.timedOut) : nil) }

        func competes(with other: Request) -> Bool { worker === other.worker || target.map { $0.id == other.target?.id } == true }
    }

    struct Waiting: Sendable {
        let request: Request
        var precedence: TaskPriority
        let admission = Deferred<Void, AccessibilityError>()
    }

    struct Active: Sendable {
        enum Phase: Sendable {
            case registering(Deferred<Void, Never>?)
            case ready
            case running
        }

        let request: Request
        var phase: Phase
        var leases: [ObjectIdentifier: Lease]
        var reply: AXError?
        var command: AXError?
        var answeredSlowly = false
        var isUnresponsive = false
        var isTimely = true
        var destroyed: Set<AXElementHandle> = []

        init(_ request: Request) {
            self.request = request
            phase = request.complete == nil ? .running : .registering(nil)
            leases = request.target.map { [$0.id: $0] } ?? [:]
        }

        mutating func dispatch() -> Deferred<Void, Never>? {
            switch phase {
            case .registering(let start):
                phase = .ready
                return start
            case .ready, .running: return nil
            }
        }

        mutating func claim() -> Phase? {
            switch phase {
            case .registering(nil): phase = .registering(Deferred())
            case .ready: phase = .running
            case .registering(.some), .running: return nil
            }
            return phase
        }

        mutating func record(_ answer: AXError, call: AccessibilityCall, slow: Bool?, stalled: Bool, late: Bool) {
            let isUnanswered = answer == .cannotComplete
            answeredSlowly = slow ?? answeredSlowly
            isUnresponsive = isUnresponsive || isUnanswered && (stalled || answeredSlowly)
            isTimely = isTimely && !late
            reply = reply == .cannotComplete ? reply : answer
            command = call == .action && command != .cannotComplete ? answer : command
        }
    }

    enum Settlement: Sendable {
        case admission(Waiting, Result<Void, AccessibilityError>)
        case rejected(Active, AccessibilityError)

        var request: Request {
            switch self {
            case .admission(let queued, _): queued.request
            case .rejected(let active, _): active.request
            }
        }

        func deliver() {
            switch self {
            case .admission(let queued, let outcome): queued.admission.resolve(with: outcome)
            case .rejected(var active, let reason):
                active.dispatch()?.resolve()
                active.request.complete?(.failure(reason))
            }
        }
    }

    var active: [ObjectIdentifier: Active] = [:]
    private(set) var activeCounts: [ObjectIdentifier: Int] = [:]
    private var reservations = Set<ObjectIdentifier>()
    private(set) var waiting: OrderedDictionary<ObjectIdentifier, Waiting> = [:]

    // --- [ADMISSION]

    mutating func submit(_ request: Request, waiting canWait: Bool) -> Result<Void, AccessibilityError>? {
        let admission: Result<Void, AccessibilityError>? = Task.isCancelled ? .failure(.cancelled) : settle(request)
        switch admission {
        case let settled?: return settled
        case nil where canWait:
            var insertion = waiting.count
            while let index = waiting.values[..<insertion].lastIndex(where: { request.competes(with: $0.request) }), waiting.values[index].precedence < request.precedence {
                waiting.values[index].precedence = request.precedence
                insertion = index
            }
            waiting.updateValue(Waiting(request: request, precedence: request.precedence), forKey: request.id, insertingAt: insertion)
            return nil
        case nil: return .failure(.system(.wouldBlock))
        }
    }

    private mutating func settle(_ request: Request) -> Result<Void, AccessibilityError>? {
        switch request.refusal {
        case let reason?: return .failure(reason)
        case nil where activeCounts[request.workerID, default: 0] < request.worker.capacity && request.target.map({ reservations.contains($0.id) }) != true:
            let admitted = Active(request)
            active[request.id] = admitted
            activeCounts[request.workerID, default: 0] += 1
            reservations.formUnion(admitted.leases.keys)
            return .success(())
        case nil: return nil
        }
    }

    // --- [RESERVATIONS]

    mutating func reserve(_ requested: Lease?, for id: ObjectIdentifier, until end: ContinuousClock.Instant?) throws(AccessibilityError) -> ContinuousClock.Instant? {
        let index = try active.index(forKey: id).required(or: .notOpen)
        try AccessibilityError.require(active.values[index].destroyed.isEmpty, .notOpen)
        return try requested.map { target throws(AccessibilityError) in
            let key = target.id
            let existing = active.values[index].leases[key]
            let acquired = reservations.insert(key).inserted
            try AccessibilityError.require(acquired || existing != nil, .system(.wouldBlock))
            var lease = existing ?? target
            lease.end = ProcessRequests.earlier(lease.end, end)
            active.values[index].leases[key] = lease
            return lease.end
        } ?? end
    }

    // --- [RELEASE]

    mutating func release(_ id: ObjectIdentifier, rejecting reason: AccessibilityError? = nil) -> (removed: Active?, settled: [Settlement]) {
        switch (reason, active[id]?.phase) {
        case (nil, .some): (removeActive(id), promote())
        case (let reason?, nil): (nil, waiting.removeValue(forKey: id).map { [.admission($0, .failure(reason))] } ?? [])
        case (nil, nil), (.some, .running?): (nil, [])
        case (let reason?, .some): (nil, removeActive(id).map { [.rejected($0, reason)] + promote() } ?? [])
        }
    }

    mutating func rejectPending(destroying handle: AXElementHandle? = nil) -> [Settlement] {
        let affected = active.compactMap { id, call -> (ObjectIdentifier, AccessibilityError)? in
            switch handle {
            case let handle?: call.leases.values.contains { $0.handle == handle } ? (id, .notOpen) : nil
            case nil: call.request.worker.termination.map { (id, $0) }
            }
        }
        let refused = affected.compactMap { id, reason -> Settlement? in
            switch (active[id]?.phase, handle) {
            case (.running?, let handle?):
                active[id]?.destroyed.insert(handle)
                return nil
            case (.running?, nil): return nil
            case (.registering?, _), (.ready?, _), (nil, _): return removeActive(id).map { .rejected($0, reason) }
            }
        }
        return refused + promote(destroying: handle)
    }

    private mutating func removeActive(_ id: ObjectIdentifier) -> Active? {
        active.removeValue(forKey: id).map { call in
            let worker = call.request.workerID
            activeCounts[worker] = activeCounts[worker].flatMap { $0 > 1 ? $0 - 1 : nil }
            reservations.subtract(call.leases.keys)
            return call
        }
    }

    private mutating func promote(destroying handle: AXElementHandle? = nil) -> [Settlement] {
        let admitted = waiting.compactMapValues { entry -> Settlement? in
            let destroyed = handle.map { $0 == entry.request.target?.handle } == true
            let outcome: Result<Void, AccessibilityError>? = destroyed ? .failure(.notOpen) : settle(entry.request)
            return outcome.map { .admission(entry, $0) }
        }
        waiting.removeAll { id, _ in admitted[id] != nil }
        return admitted.values.elements
    }
}
