internal import Algorithms
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Concurrency
internal import Encoding
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

struct RequestSchedule {
    struct Lease: Sendable {
        let handle: AXElementHandle
        var end: ContinuousClock.Instant?
        var isConfigured = false
    }

    struct Request: Sendable {
        let worker: ProcessRequests
        var precedence: AccessibilityClient.Priority
        let deadline: ContinuousClock.Instant?
        let admission: Deferred<Void, AccessibilityError>
        var leases: [ObjectIdentifier: Lease]
        var pending: (@Sendable (Result<Void, AccessibilityError>) -> Void)?
        var reply: AXError?
        var command: AXError?
        var answeredSlowly = false
        var isUnresponsive = false
        var isTimely = true
        var destroyed: Set<AXElementHandle> = []

        init(
            on worker: ProcessRequests, precedence: AccessibilityClient.Priority, target: AXElementHandle? = nil, until deadline: ContinuousClock.Instant?,
            admission: Deferred<Void, AccessibilityError> = .init(), pending: (@Sendable (Result<Void, AccessibilityError>) -> Void)? = nil
        ) {
            (self.worker, self.precedence, self.deadline, self.admission, self.pending) = (worker, precedence, deadline, admission, pending)
            let reserved = target.flatMap { $0.element == ProcessRequests.system ? nil : $0 }
            leases = reserved.map { [ObjectIdentifier($0.element): Lease(handle: $0)] } ?? [:]
        }

        var id: ObjectIdentifier { ObjectIdentifier(admission) }
        var workerID: ObjectIdentifier { ObjectIdentifier(worker) }
        var configured: [AXUIElement] { leases.values.compactMap { $0.isConfigured ? $0.handle.element : nil } }
        var refusal: AccessibilityError? { worker.termination ?? (destroyed.isEmpty ? nil : .notOpen) ?? (deadline.map { $0 <= worker.currentInstant() } == true ? .system(.timedOut) : nil) }

        func destroying(_ handle: AXElementHandle) -> Self {
            var request = self
            request.destroyed.formUnion(leases.values.lazy.map(\.handle).filter { $0 == handle })
            return request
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

    var active: [ObjectIdentifier: Request] = [:]
    var activeCounts: [ObjectIdentifier: Int] = [:]
    var reservations: [ObjectIdentifier: ObjectIdentifier] = [:]
    var waiting: [Request] = []

    // --- [ADMISSION]

    mutating func submit(_ request: Request, waiting canWait: Bool) -> Result<Void, AccessibilityError>? {
        switch Task.isCancelled ? .failure(.cancelled) : settle(request) {
        case let settled?: return settled
        case nil where canWait:
            let overtaken = Array(
                waiting.indices.reversed().lazy.filter { [waiting] index in waiting[index].worker === request.worker || request.leases.keys.contains { waiting[index].leases[$0] != nil } }.prefix {
                    [waiting] index in waiting[index].precedence < request.precedence
                })
            overtaken.forEach { waiting[$0].precedence = request.precedence }
            waiting.insert(request, at: overtaken.last ?? waiting.endIndex)
            return nil
        case nil: return .failure(.system(.wouldBlock))
        }
    }

    private mutating func settle(_ request: Request) -> Result<Void, AccessibilityError>? {
        let isFree = activeCounts[request.workerID, default: 0] < request.worker.capacity && request.leases.keys.allSatisfy { reservations[$0] == nil }
        switch request.refusal {
        case let reason?: return .failure(reason)
        case nil where isFree:
            active[request.id] = request
            activeCounts[request.workerID, default: 0] += 1
            request.leases.keys.forEach { reservations[$0] = request.id }
            return .success(())
        case nil: return nil
        }
    }

    // --- [RESERVATIONS]

    mutating func reserve(_ handle: AXElementHandle, for id: ObjectIdentifier, until end: ContinuousClock.Instant?) throws(AccessibilityError) -> ContinuousClock.Instant? {
        let key = ObjectIdentifier(handle.element)
        let index = try active.index(forKey: id).required(or: .notOpen)
        try AccessibilityError.require(active.values[index].destroyed.isEmpty, .notOpen)
        try AccessibilityError.require(reservations[key] == nil || reservations[key] == id, .system(.wouldBlock))
        reservations[key] = id
        var lease = active.values[index].leases[key] ?? Lease(handle: handle)
        lease.end = [lease.end, end].compactMap(\.self).min()
        active.values[index].leases[key] = lease
        return lease.end
    }

    mutating func destroy(_ handle: AXElementHandle) {
        active = active.mapValues { $0.destroying(handle) }
        waiting = waiting.map { $0.destroying(handle) }
    }

    // --- [RELEASE]

    mutating func release(_ id: ObjectIdentifier) -> (removed: Request?, settled: [(request: Request, outcome: Result<Void, AccessibilityError>)]) {
        switch active.removeValue(forKey: id) {
        case nil: return (waiting.firstIndex { $0.id == id }.map { waiting.remove(at: $0) }, [])
        case let request?:
            activeCounts[request.workerID] = activeCounts[request.workerID].flatMap { $0 > 1 ? $0 - 1 : nil }
            request.leases.keys.forEach { reservations[$0] = nil }
            let queued: [(request: Request, outcome: Result<Void, AccessibilityError>?)] = exchange(&waiting, with: []).map { ($0, settle($0)) }
            waiting = queued.compactMap { $0.outcome == nil ? $0.request : nil }
            return (request, queued.compactMap { entry in entry.outcome.map { (entry.request, $0) } })
        }
    }

    mutating func remove(_ worker: ProcessRequests) -> [Request] {
        let (remaining, removed) = waiting.partitioned { $0.worker === worker }
        waiting = remaining
        return removed + active.values.filter { $0.worker === worker && $0.pending != nil }
    }
}
