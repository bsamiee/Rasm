internal import Algorithms
package import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
package import Concurrency
internal import Containers
@unsafe @preconcurrency internal import CoreFoundation
internal import Darwin
package import Foundation
package import Processes
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

package final class ProcessRequests: Sendable {
    private struct Request: Sendable {
        let worker: ProcessRequests
        var precedence: AccessibilityClient.Priority
        let object: ObjectIdentifier?
        let admission: Deferred<Void, AccessibilityError>
        var pending: (@Sendable (Result<Void, AccessibilityError>) -> Void)?
        var reply: AXError?
        var slowReply = false
        var stalled: Bool?
        var command: AXError?
        var rejected: AccessibilityError?
        var leases: [ObjectIdentifier: (handle: AXElementHandle, limit: ContinuousClock.Instant?)] = [:]

        var id: ObjectIdentifier { ObjectIdentifier(admission) }
        var workerID: ObjectIdentifier { ObjectIdentifier(worker) }
    }

    private struct Schedule {
        var active: [ObjectIdentifier: Request] = [:]
        var activeCounts: [ObjectIdentifier: Int] = [:]
        var reservations: [ObjectIdentifier: ObjectIdentifier] = [:]
        var waiting: [Request] = []

        mutating func submit(_ request: Request, waiting allowed: Bool) -> Result<Void, AccessibilityError>? {
            switch request.worker.state.withLock(\.termination) {
            case let reason?: return .failure(reason)
            case nil where Task.isCancelled: return .failure(.cancelled)
            case nil where admit(request): return .success(())
            case nil where allowed:
                let contenders = waiting.indices.filter { waiting[$0].worker === request.worker || request.object != nil && waiting[$0].object == request.object }
                let overtaken = contenders.reversed().prefix { waiting[$0].precedence < request.precedence }
                overtaken.forEach { waiting[$0].precedence = request.precedence }
                waiting.insert(request, at: overtaken.last ?? waiting.endIndex)
                return nil
            case nil: return .failure(.system(.wouldBlock))
            }
        }

        mutating func admit(_ request: Request) -> Bool {
            switch (activeCounts[request.workerID, default: 0], request.object) {
            case (let count, _) where count >= request.worker.capacity: return false
            case (_, let key?) where reservations[key] != nil: return false
            case (_, let key?): reservations[key] = request.id
            case (_, nil): break
            }
            active[request.id] = request
            activeCounts[request.workerID, default: 0] += 1
            return true
        }

        mutating func reserve(_ element: AXUIElement, for id: ObjectIdentifier, until limit: ContinuousClock.Instant?) throws(AccessibilityError) -> ContinuousClock.Instant? {
            let key = ObjectIdentifier(element)
            switch (active.index(forKey: id), reservations[key]) {
            case (nil, _): throw .notOpen
            case (_, let reserved?) where reserved != id: throw .system(.wouldBlock)
            case (let index?, _):
                reservations[key] = id
                let bound = [active.values[index].leases[key]?.limit, limit].compactMap(\.self).min()
                active.values[index].leases[key] = (AXElementHandle(element), bound)
                return bound
            }
        }

        mutating func release(_ id: ObjectIdentifier) -> [Request] {
            switch active.removeValue(forKey: id) {
            case let request?:
                let workerID = request.workerID
                activeCounts[workerID] =
                    switch activeCounts[workerID] {
                    case let count? where count > 1: count - 1
                    default: nil
                    }
                switch request.object {
                case let key?: reservations[key] = nil
                case nil: break
                }
                request.leases.keys.forEach { reservations[$0] = nil }
            case nil:
                waiting.removeAll { $0.id == id }
                return []
            }
            let queued: [Request] = exchange(&waiting, with: [])
            let (pending, ready) = queued.partitioned { (request: Request) -> Bool in
                let ended: AccessibilityError? = request.worker.state.withLock { $0.termination }
                return ended == nil && admit(request)
            }
            waiting = pending
            return ready
        }

        mutating func remove(_ worker: ProcessRequests) -> [Request] {
            let (remaining, removed) = waiting.partitioned { $0.worker === worker }
            waiting = remaining
            return removed + active.values.filter { $0.worker === worker && $0.pending != nil }
        }
    }

    private struct RequestContext: Sendable {
        let id: ObjectIdentifier
        let worker: ProcessRequests
        let deadline: ContinuousClock.Instant?
        let owner: ProcessInstance?
        let thread = ObjectIdentifier(Thread.current)

        func update(_ change: (inout Request) -> Void) {
            ProcessRequests.schedule.withLock { held in
                switch held.active.index(forKey: id) {
                case let index?: change(&held.active.values[index])
                case nil: break
                }
            }
        }

        func requireTime() throws(AccessibilityError) {
            try worker.check(owner)
            switch deadline {
            case let end? where worker.currentInstant() >= end: throw .system(.timedOut)
            default: break
            }
        }
    }

    private struct State {
        var termination: AccessibilityError?
        var cleanup: [Deferred<Void, Never>]?
        var onClose: [UUID: @Sendable (AccessibilityError) -> Deferred<Void, Never>?] = [:]
        var roles: BoundedCache<AXUIElement, NSAccessibility.Role>
        var roleReads: [AXUIElement: (count: Int, revisionFloor: UInt64)] = [:]
        var roleRevision: UInt64 = 0
        var failureRevision: UInt64 = 0
        var failures = 0
        var retryAt: ContinuousClock.Instant?

        mutating func fail(at now: ContinuousClock.Instant, policy: AccessibilityClient.Policy) {
            failureRevision &+= 1
            switch (retryAt, failures + 1) {
            case (let retryAt?, _) where now < retryAt: break
            case (_, let count) where count < policy.circuitBreakerFailureThreshold: failures = count
            default: (failures, retryAt) = (0, now.advanced(by: policy.circuitBreakerCooldown))
            }
        }
    }

    @TaskLocal private static var current: RequestContext?
    private static let schedule = Mutex(Schedule())
    static let system = AXUIElementCreateSystemWide()
    private let state: Mutex<State>
    private let drained = Deferred<[Deferred<Void, Never>], Never>()
    private let stall: @Sendable () throws(AccessibilityError) -> Duration?
    private let capacity: Int
    package let pid: pid_t
    package let policy: AccessibilityClient.Policy
    package let currentInstant: @Sendable () -> ContinuousClock.Instant
    package let identity: ProcessInstance?

    package init(
        pid: pid_t, policy: AccessibilityClient.Policy = .init(), stall: @escaping @Sendable () throws(AccessibilityError) -> Duration? = { nil },
        currentInstant: @escaping @Sendable () -> ContinuousClock.Instant = { .now }, identity: ProcessInstance? = nil
    ) {
        (self.pid, self.policy, self.stall, self.currentInstant, self.identity) = (pid, policy, stall, currentInstant, identity)
        capacity =
            switch pid {
            case getpid(): 1
            default: max(1, policy.maxConcurrentRequests)
            }
        state = Mutex(State(roles: BoundedCache(capacity: policy.roleCacheCapacity)))
    }

    deinit { shutdown() }

    package var application: AXUIElement {
        switch pid {
        case 0: Self.system
        default: AXUIElementCreateApplication(pid)
        }
    }

    static var deadline: ContinuousClock.Instant? { current?.deadline }

    private func deadline(after timeout: Duration, startingAt start: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        switch timeout {
        case .zero: return Self.deadline
        default:
            let end = start.advanced(by: timeout)
            return min(Self.deadline ?? end, end)
        }
    }

    // --- [LIFETIME]

    package func onClose(joining completion: Deferred<Void, Never>? = nil, _ finish: @escaping @Sendable (AccessibilityError) -> Void) throws(AccessibilityError) -> @Sendable () -> Void {
        let id = UUID()
        try state.withLock { held throws(AccessibilityError) in
            switch held.termination {
            case let reason?: throw reason
            case nil:
                held.onClose[id] = { reason in
                    finish(reason)
                    return completion
                }
            }
        }
        return { [weak self] in _ = self?.state.withLock { $0.onClose.removeValue(forKey: id) } }
    }

    private func check(_ owner: ProcessInstance?) throws(AccessibilityError) {
        try AccessibilityError.checkCancellation()
        switch state.withLock(\.termination) {
        case let reason?: throw reason
        case nil:
            try identity?.requireLiving()
            try owner?.requireLiving()
        }
    }

    // --- [SCHEDULING]

    package func perform<Value: Sendable>(
        priority: AccessibilityClient.Priority = .medium, ignoringCircuit: Bool = false, call: AccessibilityCall = .read, timeout: Duration? = nil, executor: (any TaskExecutor)? = nil,
        preservingPartialReplies: Bool = false, operation: @escaping @Sendable () throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value {
        try await perform(
            priority: priority, ignoringCircuit: ignoringCircuit, call: call, timeout: timeout, executor: executor, startingAt: currentInstant(), preservingPartialReplies: preservingPartialReplies,
            mapping: { $0 }, observing: { $0 }, operation: operation)
    }

    @concurrent package func perform<Value: Sendable, Failure: Error>(
        priority: AccessibilityClient.Priority = .medium, ignoringCircuit: Bool = false, call: AccessibilityCall = .read, timeout: Duration? = nil, executor: (any TaskExecutor)? = nil,
        object: ObjectIdentifier? = nil, owner: ProcessInstance? = nil, startingAt start: ContinuousClock.Instant? = nil, preservingPartialReplies: Bool = false,
        mapping: @escaping @Sendable (AccessibilityError) -> Failure, observing: @escaping @Sendable (Failure) -> AccessibilityError?, operation: @escaping @Sendable () throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let deadline = deadline(after: timeout ?? policy.messagingTimeout, startingAt: start ?? currentInstant())
        let admission = Deferred<Void, AccessibilityError>()
        let response = Deferred<Value, Failure>()
        let pending: @Sendable (Result<Void, AccessibilityError>) -> Void = { [self] permit in
            let outcome = permit.mapError(mapping).flatMap {
                defer { release(admission) }
                return execute(
                    ObjectIdentifier(admission), until: deadline, owner: owner, ignoringCircuit: ignoringCircuit, call: call, preservingPartialReplies: preservingPartialReplies, mapping: mapping,
                    observing: observing, operation)
            }
            response.resolve(with: outcome)
        }
        let request = Request(worker: self, precedence: priority, object: object, admission: admission, pending: pending)
        let ready = Self.schedule.withLock { $0.submit(request, waiting: true) }
        let expiry = deadline.map { end in
            Task { [self] in
                try await Task.sleep(for: currentInstant().duration(to: end), clock: ContinuousClock())
                release(admission, rejecting: .system(.timedOut))
            }
        }
        defer {
            expiry?.cancel()
            _ = await expiry?.result
        }
        return try await withTaskCancellationHandler {
            let permit: Result<Void, AccessibilityError> =
                switch ready {
                case let result?: result
                case nil: await admission.outcome() ?? .failure(.cancelled)
                }
            switch permit {
            case .failure(let reason): return Result<Value, Failure>.failure(mapping(reason))
            case .success: break
            }
            let run: @Sendable () -> Void = {
                let start = Self.schedule.withLock { $0.active[ObjectIdentifier(admission)]?.pending.take() }
                start?(.success(()))
            }
            let job: Task<Void, Never> =
                switch (executor, pid) {
                case (nil, getpid()): Task { @MainActor in run() }
                default: Task(executorPreference: executor ?? priority.executor) { run() }
                }
            return await withTaskCancellationHandler {
                await withTaskCancellationShield { await response.outcome() ?? .failure(mapping(.cancelled)) }
            } onCancel: {
                job.cancel()
            }
        } onCancel: {
            self.release(admission, rejecting: .cancelled)
        }.get()
    }

    package func performSync<Value: Sendable>(call: AccessibilityCall = .read, _ operation: @escaping @Sendable () throws(AccessibilityError) -> Value) -> Result<Value, AccessibilityError> {
        switch Self.current {
        case let context? where context.worker === self && context.thread == ObjectIdentifier(Thread.current):
            return Result { () throws(AccessibilityError) in
                try context.requireTime()
                return try operation()
            }
        default:
            let deadline = deadline(after: policy.messagingTimeout, startingAt: currentInstant())
            let request = Request(worker: self, precedence: .high, object: nil, admission: .init())
            let ready = Self.schedule.withLock { $0.submit(request, waiting: false) }
            defer { release(request.admission) }
            return (ready ?? .failure(.system(.wouldBlock))).flatMap {
                let run: @Sendable () -> Result<Value, AccessibilityError> = { [self] in execute(request.id, until: deadline, call: call, mapping: { $0 }, observing: { $0 }, operation) }
                return switch pid {
                case getpid(): CFRunLoopGetMain().run(run)
                default: run()
                }
            }
        }
    }

    private func release(_ admission: Deferred<Void, AccessibilityError>, rejecting reason: AccessibilityError? = nil) {
        let id = ObjectIdentifier(admission)
        let (ready, pending) = Self.schedule.withLock { held in
            let active = held.active[id]
            let next: [Request] =
                switch active {
                case let running? where reason != nil && running.pending == nil: []
                default: held.release(id)
                }
            return (next, active?.pending)
        }
        ready.forEach { $0.admission.resolve() }
        switch reason {
        case let error?:
            admission.resolve(with: .failure(error))
            pending?(.failure(error))
        case nil: break
        }
        finishIfDrained()
    }

    private func execute<Value: Sendable, Failure: Error>(
        _ id: ObjectIdentifier, until deadline: ContinuousClock.Instant?, owner: ProcessInstance? = nil, ignoringCircuit: Bool = false, call: AccessibilityCall, preservingPartialReplies: Bool = false,
        mapping: (AccessibilityError) -> Failure, observing: (Failure) -> AccessibilityError?, _ operation: () throws(Failure) -> Value
    ) -> Result<Value, Failure> {
        let now = currentInstant()
        let failureRevision = state.withLock(\.failureRevision)
        let timeout = deadline.map { now.duration(to: $0) } ?? .zero
        let context = RequestContext(id: id, worker: self, deadline: deadline, owner: owner)
        do throws(AccessibilityError) {
            try context.requireTime()
            try preflight(at: now, ignoringCircuit: ignoringCircuit)
            try context.requireTime()
        } catch {
            record(error)
            return .failure(mapping(error))
        }
        let outcome = Self.$current.withValue(context) { Result(catching: operation) }
        let elapsed = now.duration(to: currentInstant())
        let evidence = Self.schedule.withLock { $0.active[id] }
        let restored = evidence?.leases.values.compactMap { lease -> AXError? in
            switch lease.handle.element {
            case Self.system: nil
            case let element: Self.setTimeout(.zero, on: element)
            }
        }
        let failure: AccessibilityError? =
            switch (evidence?.reply, evidence?.rejected, outcome) {
            case (.cannotComplete?, _, _): .unanswered
            case (_, nil, .failure(let error)): observing(error)
            default: nil
            }
        record(failure, stalled: evidence?.stalled, elapsed: elapsed, timeout: timeout)
        switch (evidence?.command, evidence?.rejected, outcome) {
        case (.cannotComplete?, _, .success) where preservingPartialReplies: return outcome
        case (.cannotComplete?, _, _): return .failure(mapping(.unansweredMayHaveRun))
        case (nil, let refusal?, .failure): return .failure(mapping(refusal))
        default: break
        }
        do throws(AccessibilityError) {
            switch (call, evidence?.command, evidence?.reply) {
            case (_, .some, _), (.action, _, nil): break
            default:
                try check(owner)
                switch outcome {
                case .failure: return outcome
                case .success: try restored?.first { $0 != .success }?.check(process: pid)
                }
            }
            switch (outcome, evidence?.reply, evidence?.rejected) {
            case (.success, .success?, nil) where !Task.isCancelled: resetCircuit(since: failureRevision)
            default: break
            }
            return outcome
        } catch { return .failure(mapping(error)) }
    }

    // --- [CIRCUIT_BREAKER]

    private func preflight(at now: ContinuousClock.Instant, ignoringCircuit: Bool) throws(AccessibilityError) {
        switch (ignoringCircuit, state.withLock(\.retryAt)) {
        case (true, _): break
        case (_, let retryAt?) where now < retryAt: throw .circuitOpen(retryAfter: now.duration(to: retryAt))
        default:
            switch try measuredStall() {
            case let age?: throw .unresponsive(stall: age)
            case nil: break
            }
        }
    }

    private func measuredStall() throws(AccessibilityError) -> Duration? {
        switch pid {
        case getpid(), 0: return nil
        default:
            return switch try stall() {
            case let age? where age >= policy.unresponsiveStallThreshold: age
            default: nil
            }
        }
    }

    package func resetCircuit(since failureRevision: UInt64? = nil) {
        state.withLock { held in
            switch failureRevision {
            case let expected? where expected != held.failureRevision: break
            default: (held.failures, held.retryAt) = (0, nil)
            }
        }
    }

    private static func slow(_ elapsed: Duration, within timeout: Duration) -> Bool { timeout > .zero && elapsed >= timeout / 2 }

    private func record(_ error: AccessibilityError?, stalled: Bool? = nil, elapsed: Duration = .zero, timeout: Duration = .zero) {
        switch error?.cause {
        case .unresponsive?: break
        case let cause? where (cause == .unanswered || cause == .unansweredMayHaveRun) && (stalled ?? (Self.slow(elapsed, within: timeout) || (try? measuredStall()) != nil)): break
        default: return
        }
        let now = currentInstant()
        state.withLock { $0.fail(at: now, policy: policy) }
    }

    // --- [MESSAGING]

    static func setTimeout(_ timeout: Duration, on element: AXUIElement) -> AXError { AXUIElementSetMessagingTimeout(element, Float(timeout / .seconds(1))) }

    static func submit(_ element: AXUIElement, call: AccessibilityCall = .read, until deadline: ContinuousClock.Instant? = nil, _ operation: () -> AXError) -> AXError {
        (try? send(element, call: call, until: deadline, operation)) ?? .failure
    }

    static func send(_ element: AXUIElement, call: AccessibilityCall, until deadline: ContinuousClock.Instant?, _ operation: () -> AXError) throws(AccessibilityError) -> AXError {
        let allowance = try prepare(element, until: deadline)
        return current.map { context in
            let writer: ProcessRequests? =
                switch call {
                case .action: context.worker
                case .read: nil
                }
            writer?.forget([element])
            let start = context.worker.currentInstant()
            let answer = operation()
            let duration = start.duration(to: context.worker.currentInstant())
            writer?.forget([element])
            replied(answer, call: call, slow: slow(duration, within: allowance))
            return answer
        } ?? operation()
    }

    static func replied(_ answer: AXError, call: AccessibilityCall = .read, slow: Bool? = nil) {
        let stalled = answer == .cannotComplete && (try? current?.worker.measuredStall()) != nil
        current?.update { request in
            request.rejected = nil
            request.slowReply = slow ?? request.slowReply
            request.stalled = request.stalled == true || stalled || answer == .cannotComplete && request.slowReply
            switch (call, request.command) {
            case (.action, let previous) where previous != .cannotComplete: request.command = answer
            default: break
            }
            request.reply =
                switch request.reply {
                case .cannotComplete?: .cannotComplete
                default: answer
                }
        }
    }

    private static func prepare(
        _ element: AXUIElement, until deadline: ContinuousClock.Instant? = nil, through worker: ProcessRequests? = nil, bound: ContinuousClock.Instant? = nil
    ) throws(AccessibilityError) -> Duration {
        do throws(AccessibilityError) {
            return switch (worker ?? current?.worker, deadline) {
            case (let receiver?, _): try receiver.configure(element, until: deadline, bound: bound)
            case (nil, _) where Task.isCancelled: throw .cancelled
            case (nil, let end?) where end <= .now: throw .system(.timedOut)
            default: .zero
            }
        } catch {
            current?.update { $0.rejected = error }
            throw error
        }
    }

    private func configure(_ element: AXUIElement, until deadline: ContinuousClock.Instant? = nil, bound: ContinuousClock.Instant? = nil) throws(AccessibilityError) -> Duration {
        switch Self.current {
        case let context? where context.worker === self && context.thread == ObjectIdentifier(Thread.current):
            try context.requireTime()
            let limit = try Self.schedule.withLock { held throws(AccessibilityError) in try held.reserve(element, for: context.id, until: bound) }
            let now = currentInstant()
            let end = [deadline, context.deadline, limit].compactMap(\.self).min()
            let allowance = end.map { now.duration(to: $0) } ?? .zero
            switch end {
            case let end? where end <= now: throw .system(.timedOut)
            case _ where element == Self.system: break
            default: try Self.setTimeout(allowance, on: element).check(process: pid)
            }
            return allowance
        default: throw .notOpen
        }
    }

    package func timed(_ element: AXUIElement, timeout: Duration? = nil) throws(AccessibilityError) -> AXUIElement {
        _ = try configure(element, bound: deadline(after: timeout ?? .zero, startingAt: currentInstant()))
        return element
    }

    package func bounded(_ element: AXUIElement, within allowance: Duration) -> AXError {
        switch allowance {
        case ...Duration.zero: return .illegalArgument
        default:
            do throws(AccessibilityError) {
                _ = try Self.prepare(element, through: self, bound: currentInstant().advanced(by: allowance))
                return .success
            } catch { return .failure }
        }
    }

    // --- [ELEMENTS]

    package func visit<Value>(_ elements: [AXUIElement], _ read: (AXUIElement) throws(AccessibilityError) -> Value) throws(AccessibilityError) -> [Value] {
        try elements.map { element throws(AccessibilityError) in try read(timed(element)) }
    }

    package func access<Value: Sendable>(
        _ element: AXUIElement, owner: ProcessInstance? = nil, priority: AccessibilityClient.Priority = .medium, call: AccessibilityCall = .read, timeout: Duration? = nil,
        startingAt start: ContinuousClock.Instant? = nil, _ operation: @escaping @Sendable (AXUIElement) throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value {
        try await access(element, owner: owner, priority: priority, call: call, timeout: timeout, startingAt: start, mapping: { $0 }, observing: { $0 }, operation)
    }

    package func access<Value: Sendable, Failure: CancellableError>(
        _ element: AXUIElement, owner: ProcessInstance? = nil, priority: AccessibilityClient.Priority = .medium, call: AccessibilityCall = .read, timeout: Duration? = nil,
        startingAt start: ContinuousClock.Instant? = nil, mapping: @escaping @Sendable (AccessibilityError) -> Failure, observing: @escaping @Sendable (Failure) -> AccessibilityError?,
        _ operation: @escaping @Sendable (AXUIElement) throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        try await perform(
            priority: priority, call: call, timeout: timeout, object: ObjectIdentifier(element), owner: owner, startingAt: start ?? currentInstant(), mapping: mapping, observing: observing
        ) { () throws(Failure) in try operation(element) }
    }

    // --- [BATCHES]

    package func performBatch<Key: Hashable & Sendable, Value: Sendable>(
        of subjects: [Key], priority: AccessibilityClient.Priority = .medium, maxConcurrent: Int? = nil, _ operation: @escaping @Sendable (Key) throws(AccessibilityError) -> Value
    ) async -> [Result<Value, AccessibilityError>] {
        await AccessibilityClient.ordered(subjects, maxConcurrent: maxConcurrent ?? capacity, key: { $0 }) { [self] key async throws(AccessibilityError) in
            try await perform(priority: priority) { () throws(AccessibilityError) in try operation(key) }
        }
    }

    package func attributes(
        _ names: [NSAccessibility.Attribute], of elements: [AXUIElement], priority: AccessibilityClient.Priority = .medium, maxConcurrent: Int? = nil, timeout: Duration? = nil
    ) async -> [Result<AXUIElement.Attributes, AccessibilityError>] {
        await AccessibilityClient.ordered(elements, maxConcurrent: maxConcurrent ?? capacity, key: AXElementHandle.init) { [self] key async throws(AccessibilityError) in
            try await access(key.element, priority: priority, timeout: timeout) { element throws(AccessibilityError) in try element.attributes(names, until: Self.deadline).answered() }
        }
    }

    // --- [SNAPSHOTS]

    static func sample<Value>(until deadline: ContinuousClock.Instant?, _ read: () throws(AccessibilityError) -> Value) throws(AccessibilityError) -> Value {
        try AccessibilityError.checkCancellation()
        switch [deadline, Self.deadline].compactMap(\.self).min() {
        case let end? where end <= (current?.worker.currentInstant() ?? .now): throw .system(.timedOut)
        default: break
        }
        do throws(AccessibilityError) { return try read() } catch {
            switch (current, error.cause) {
            case (let context?, .accessibility(let status)) where status.code == .failure: throw schedule.withLock { $0.active[context.id]?.rejected } ?? error
            default: throw error
            }
        }
    }

    func read(
        _ element: Element, requesting request: ElementSnapshotRequest, priority: AccessibilityClient.Priority, timeout: Duration, startingAt start: ContinuousClock.Instant
    ) async throws(AccessibilityError) -> @Sendable (Element) -> Result<ElementSnapshot<Element>, AccessibilityError> {
        try await access(element.element, owner: element.owner, priority: priority, timeout: timeout, startingAt: start) { [self] target throws(AccessibilityError) in
            let (revision, knownRole) = state.withLock { held in
                held.roleRevision &+= 1
                held.roleReads[target, default: (0, 0)].count += 1
                return (held.roleRevision, held.roles[target])
            }
            let outcome = Result { () throws(AccessibilityError) -> AXUIElement.Read in
                let read = try target.snapshot(requesting: request, knownRole: knownRole, until: Self.deadline)
                try check(element.owner)
                return read
            }
            state.withLock { held in
                let active = held.roleReads[target, default: (0, 0)]
                switch (outcome, held.termination) {
                case (.success(let read), nil) where revision > active.revisionFloor && read.attributes.observations[.role] != nil:
                    held.roles[target] = read.attributes.snapshotRole
                    held.roleReads[target]?.revisionFloor = revision
                default: break
                }
                switch active.count {
                case 2...: held.roleReads[target]?.count -= 1
                default: held.roleReads[target] = nil
                }
            }
            return try outcome.get().element.binding(to: element)
        }
    }

    package func forget(_ elements: some Sequence<AXUIElement>) {
        let removed = Array(elements)
        state.withLock { held in
            removed.forEach { element in
                held.roles[element] = nil
                held.roleReads[element]?.revisionFloor = held.roleRevision
            }
        }
    }

    // --- [SHUTDOWN]

    package func shutdown(_ reason: AccessibilityError = .cancelled) { beginShutdown(reason)?() }

    func beginShutdown(_ reason: AccessibilityError) -> (() -> Void)? {
        let callbacks = state.withLock { held -> [UUID: @Sendable (AccessibilityError) -> Deferred<Void, Never>?]? in
            switch held.termination {
            case .some: return nil
            case nil:
                held.termination = reason
                held.roles.removeAll()
                return exchange(&held.onClose, with: [:])
            }
        }
        return callbacks.map { callbacks in
            { [self] in
                Self.schedule.withLock { $0.remove(self) }.forEach { release($0.admission, rejecting: reason) }
                let cleanup = callbacks.values.compactMap { $0(reason) }.filter { !$0.isResolved }
                state.withLock { $0.cleanup = cleanup }
                finishIfDrained()
            }
        }
    }

    package func finish() async {
        await withTaskCancellationShield {
            switch await drained.outcome() {
            case .success(let cleanup)? where !cleanup.isEmpty:
                _ = await Task.withDeadline(in: policy.cleanupTimeout(), clock: ContinuousClock()) { _ = await cleanup.concurrentMap { _ = await $0.outcome() } }
            default: break
            }
        }
    }

    private func finishIfDrained() {
        switch state.withLock(\.cleanup) {
        case let cleanup? where Self.schedule.withLock({ $0.activeCounts[ObjectIdentifier(self)] == nil }): drained.resolve(cleanup)
        default: break
        }
    }
}
