internal import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
package import Dispatch
internal import Encoding
internal import Foundation
internal import OrderedCollections
package import Processes
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

package final class ProcessRequests: Sendable {
    private struct RequestContext: Sendable {
        let request: RequestSchedule.Request
        let owner: ProcessInstance?
        let thread = ObjectIdentifier(Thread.current)

        var worker: ProcessRequests { request.worker }
        var id: ObjectIdentifier { request.id }

        @discardableResult func requireAdmission(
            on expected: ProcessRequests, reserving lease: RequestSchedule.Lease? = nil, until limit: ContinuousClock.Instant? = nil
        ) throws(AccessibilityError) -> (end: ContinuousClock.Instant?, start: ContinuousClock.Instant, allowance: Duration?) {
            try AccessibilityError.require(worker === expected && thread == ObjectIdentifier(Thread.current), .notOpen)
            try worker.check(owner)
            let bound = try ProcessRequests.schedule.withLock { held throws(AccessibilityError) in try held.reserve(lease, for: id, until: limit) }
            let end = ProcessRequests.earlier(bound, request.deadline)
            let start = worker.currentInstant()
            let allowance = end.map { start.duration(to: $0) }
            try AccessibilityError.require(allowance.map { $0 > .zero } ?? true, .system(.timedOut))
            return (end, start, allowance)
        }

        func configure(_ element: AXUIElement, until limit: ContinuousClock.Instant?) throws(AccessibilityError) -> ContinuousClock.Instant? {
            let target = RequestSchedule.Lease.reservation(for: element)
            let (end, _, allowance) = try requireAdmission(on: worker, reserving: target, until: limit)
            switch target {
            case nil: break
            case let lease?:
                try worker.setTimeout(allowance ?? .zero, on: element).check()
                ProcessRequests.schedule.withLock { $0.active[id]?.leases[lease.id]?.isConfigured = true }
            }
            return end
        }

        func restore(_ leases: some Sequence<RequestSchedule.Lease>) -> AXError {
            leases.lazy.filter(\.isConfigured).reduce(AXError.success) { first, lease in
                let live = ProcessRequests.schedule.withLock { $0.active[id]?.destroyed.contains(lease.handle) == false }
                let status = live ? worker.setTimeout(.zero, on: lease.handle.element) : .success
                return first == .success ? status : first
            }
        }
    }

    private struct State {
        var termination: AccessibilityError?
        var joins: [@Sendable () async -> Void]?
        var onClose: [UUID: (finish: @Sendable (AccessibilityError) -> Void, join: @Sendable () async -> Void)] = [:]
        var roles: RoleCache
        var circuit: CircuitBreaker
    }

    @TaskLocal private static var current: RequestContext?
    @TaskLocal private static var enclosingDeadline: ContinuousClock.Instant?
    private static let schedule = Mutex(RequestSchedule())
    static let system = AXUIElementCreateSystemWide()

    private let state: Mutex<State>
    private let drained = Deferred<Void, Never>()
    private let stall: @Sendable () throws(AccessibilityError) -> Duration?
    let capacity: Int
    private let pause: @Sendable (ContinuousClock.Instant) async throws(CancellationError) -> Void
    let waitUntil: @Sendable (ContinuousClock.Instant, @escaping @Sendable () async -> Bool) async -> Bool?
    let makeRetirement: @Sendable () -> ProcessRequests
    let calls: HostCalls
    package let pid: pid_t
    package let policy: AccessibilityClient.Policy
    package let currentInstant: @Sendable () -> ContinuousClock.Instant
    package let identity: ProcessInstance?

    package convenience init<C: Clock>(
        pid: pid_t, policy: AccessibilityClient.Policy = .init(), stall: @escaping @Sendable () throws(AccessibilityError) -> Duration? = { nil }, clock: C = ContinuousClock(),
        identity: ProcessInstance? = nil
    ) where C.Instant == ContinuousClock.Instant { self.init(pid: pid, policy: policy, stall: stall, clock: clock, identity: identity, calls: .live) }

    init<C: Clock>(pid: pid_t, policy: AccessibilityClient.Policy, stall: @escaping @Sendable () throws(AccessibilityError) -> Duration?, clock: C, identity: ProcessInstance?, calls: HostCalls)
    where C.Instant == ContinuousClock.Instant {
        (self.pid, self.policy, self.stall, self.identity, self.calls, currentInstant) = (pid, policy, stall, identity, calls, { clock.now })
        pause = { end throws(CancellationError) in do { try await clock.sleep(until: end, tolerance: nil) } catch { throw .cancelled } }
        waitUntil = { end, ready in await Task.withDeadline(at: end, clock: clock, ready) }
        makeRetirement = { ProcessRequests(pid: pid, policy: policy, stall: { nil }, clock: clock, identity: identity, calls: calls) }
        capacity = pid == calls.localPID ? 1 : max(1, policy.maxConcurrentRequests)
        state = Mutex(State(roles: RoleCache(capacity: policy.roleCacheCapacity), circuit: CircuitBreaker(threshold: policy.circuitBreakerFailureThreshold, cooldown: policy.circuitBreakerCooldown)))
    }

    deinit { shutdown() }

    package var application: AXUIElement { pid == 0 ? Self.system : AXUIElementCreateApplication(pid) }
    var termination: AccessibilityError? { state.withLock(\.termination) }

    // --- [DEADLINES]

    package static var deadline: ContinuousClock.Instant? { current?.request.deadline ?? enclosingDeadline }
    static var currentWorker: ProcessRequests? { current?.worker }

    static func earlier(_ first: ContinuousClock.Instant?, _ second: ContinuousClock.Instant?) -> ContinuousClock.Instant? {
        switch (first, second) {
        case (let lhs?, let rhs?): min(lhs, rhs)
        case (nil, _): second
        case (_, nil): first
        }
    }

    static func deadline(after timeout: Duration, startingAt start: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        timeout == .zero ? deadline : earlier(start.advanced(by: timeout), deadline)
    }

    static func withDeadline<Value, Failure: Error>(_ end: ContinuousClock.Instant?, _ body: () async throws(Failure) -> Value) async throws(Failure) -> Value {
        let bound = earlier(end, deadline)
        return try await $current.withValue(nil) { await $enclosingDeadline.withValue(bound) { await Result(catching: body) } }.get()
    }

    // --- [LIFETIME]

    package func onClose(joining join: @escaping @Sendable () async -> Void = {}, _ finish: @escaping @Sendable (AccessibilityError) -> Void) throws(AccessibilityError) -> @Sendable () -> Void {
        let id = UUID()
        try state.withLock { held throws(AccessibilityError) in
            try held.termination?.raise()
            held.onClose[id] = (finish, join)
        }
        return { [weak self] in extendLifetime(self?.state.withLock { $0.onClose.removeValue(forKey: id) }) }
    }

    func check(_ owner: ProcessInstance?) throws(AccessibilityError) {
        try AccessibilityError.checkCancellation()
        try state.withLock(\.termination)?.raise()
        try requireLiving(owner)
    }

    private func requireLiving(_ owner: ProcessInstance?) throws(AccessibilityError) {
        try identity?.requireLiving(through: calls)
        try owner?.requireLiving(through: calls)
    }

    // --- [SCHEDULING]

    package func perform<Value: Sendable>(
        priority: AccessibilityClient.Priority = .medium, ignoringCircuit: Bool = false, call: AccessibilityCall = .read, timeout: Duration? = nil, executor: (any TaskExecutor)? = nil,
        startingAt start: ContinuousClock.Instant? = nil, operation: @escaping @Sendable () throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value {
        try await perform(.init(priority: priority, ignoresCircuit: ignoringCircuit, call: call, timeout: timeout, start: start ?? currentInstant(), executor: executor), operation)
    }

    @concurrent func perform<Value: Sendable>(_ options: RequestOptions, _ operation: @escaping @Sendable () throws(AccessibilityError) -> Value) async throws(AccessibilityError) -> Value {
        let timeout = options.timeout ?? policy.messagingTimeout
        try AccessibilityError.require(timeout >= .zero, .init(.illegalArgument))
        let deadline = Self.deadline(after: timeout, startingAt: options.start ?? currentInstant())
        let response = Deferred<Value, AccessibilityError>()
        let request = RequestSchedule.Request(on: self, precedence: options.priority, target: options.target, until: deadline) { [self] permit in
            let outcome = permit.flatMap { request in
                defer { release(request) }
                return execute(request, options, operation)
            }
            response.resolve(with: outcome)
        }
        let admission = try Self.schedule.withLock { held throws(AccessibilityError) -> Deferred<Void, AccessibilityError>? in
            try held.submit(request, waiting: true)?.get()
            return held.waiting[request.id]?.admission
        }
        let expiry = deadline.map { end in
            Task.detached { [self] in
                try await pause(end)
                release(request, rejecting: .system(.timedOut))
            }
        }
        defer {
            expiry?.cancel()
            _ = await expiry?.result
        }
        switch admission {
        case let queued?:
            try await withTaskCancellationHandler {
                await queued.wait()
            } onCancel: {
                self.release(request, rejecting: .cancelled)
            }.get()
        case nil: break
        }
        @Sendable func run(_ candidate: RequestSchedule.Request?, isolation _: isolated (any Actor)? = #isolation) async {
            while let candidate, let phase = Self.schedule.withLock({ $0.active[candidate.id]?.claim() }) {
                switch phase {
                case .registering(let start?): _ = await start.wait()
                case .running:
                    candidate.complete?(.success(candidate))
                    return
                case .registering(nil), .ready: return
                }
            }
        }
        let runner: any TaskExecutor = options.registrar ?? options.executor ?? options.priority.executor
        let job =
            pid == calls.localPID && options.registrar == nil ? Task { @MainActor [weak request] in await run(request) } : Task(executorPreference: runner) { [weak request] in await run(request) }
        return try await withTaskCancellationHandler {
            await Task.withPriorityForwarded(to: job) {
                Self.schedule.withLock { $0.active[request.id]?.dispatch() }?.resolve()
                return await response.wait()
            }
        } onCancel: {
            job.cancel()
            self.release(request, rejecting: .cancelled)
        }.get()
    }

    package func performSync<Value: Sendable>(call: AccessibilityCall = .read, _ operation: @escaping @Sendable () throws(AccessibilityError) -> Value) -> Result<Value, AccessibilityError> {
        switch Self.current {
        case let context?:
            return Result { () throws(AccessibilityError) in
                try context.requireAdmission(on: self)
                return try operation()
            }
        case nil:
            let deadline = Self.deadline(after: policy.messagingTimeout, startingAt: currentInstant())
            let request = RequestSchedule.Request(on: self, precedence: .high, until: deadline)
            let ready = Self.schedule.withLock { $0.submit(request, waiting: false) }
            return (ready ?? .failure(.system(.wouldBlock))).flatMap {
                defer { release(request) }
                let run: @Sendable () -> Result<Value, AccessibilityError> = { [self] in execute(request, .init(call: call), operation) }
                return pid == calls.localPID ? CFRunLoopGetMain().run(run) : run()
            }
        }
    }

    private func release(_ request: RequestSchedule.Request, rejecting reason: AccessibilityError? = nil) {
        let released = Self.schedule.withLock { $0.release(request.id, rejecting: reason) }
        released.settled.forEach { $0.deliver() }
        extendLifetime(released.removed)
        finishIfDrained()
    }

    private func execute<Value: Sendable>(_ request: RequestSchedule.Request, _ options: RequestOptions, _ operation: () throws(AccessibilityError) -> Value) -> Result<Value, AccessibilityError> {
        let start = currentInstant()
        let revision = state.withLock(\.circuit.revision)
        let context = RequestContext(request: request, owner: options.owner)
        do throws(AccessibilityError) {
            try context.requireAdmission(on: self)
            try (options.ignoresCircuit ? nil : obstruction(at: start))?.raise()
            try context.requireAdmission(on: self)
        } catch {
            record(error)
            return .failure(error)
        }
        let outcome = Self.$current.withValue(context) { Result(catching: operation) }
        let elapsed = start.duration(to: currentInstant())
        let active = Self.schedule.withLock { $0.active[context.id] }
        let reset = active.map { context.restore($0.leases.values) }
        let failure = outcome.failure?.cause
        let isSilent = active?.reply == nil && (failure == .unanswered || failure == .unansweredMayHaveRun)
        let isUnresponsive = active?.isUnresponsive == true || isSilent && (Self.isSlow(elapsed, within: request.deadline.map { start.duration(to: $0) }) || hasMeasuredStall)
        record(isUnresponsive ? .unanswered : nil)
        do throws(AccessibilityError) {
            switch (active?.command, active?.reply, options.call) {
            case (.cannotComplete?, _, _): try AccessibilityError.require(options.registrar != nil && failure == nil, .unansweredMayHaveRun)
            case (.some, _, _) where failure == .notOpen || failure == .unanswered: try requireLiving(options.owner)
            case (.some, _, _), (nil, nil, .action): ()
            case (nil, _, _):
                try check(options.owner)
                try (failure == nil ? reset : nil)?.check()
            }
        } catch { return .failure(error) }
        let hasRecovered = failure == nil && active?.reply == .success && active?.isTimely == true && !Task.isCancelled
        state.withLock { $0.circuit.recover(since: hasRecovered ? revision : nil) }
        return outcome
    }

    // --- [CIRCUIT_BREAKER]

    package func resetCircuit() { state.withLock { $0.circuit.recover(since: $0.circuit.revision) } }

    private var hasMeasuredStall: Bool { (try? measuredStall()) != nil }

    private func obstruction(at now: ContinuousClock.Instant) throws(AccessibilityError) -> AccessibilityError? {
        switch state.withLock({ $0.circuit.refusal(at: now) }) {
        case let refusal?: refusal
        case nil: try measuredStall()
        }
    }

    private func measuredStall() throws(AccessibilityError) -> AccessibilityError? {
        let age = pid == calls.localPID || pid == 0 ? nil : try stall()
        return age.flatMap { $0 >= policy.unresponsiveStallThreshold ? .unresponsive(stall: $0) : nil }
    }

    private static func isSlow(_ elapsed: Duration, within allowance: Duration?) -> Bool { allowance.map { $0 > .zero && elapsed >= $0 / 2 } == true }

    private func record(_ error: AccessibilityError?) {
        switch error?.cause {
        case .unresponsive?, .unanswered?:
            let now = currentInstant()
            state.withLock { $0.circuit.fail(at: now) }
        default: ()
        }
    }

    // --- [MESSAGING]

    package func timed(_ element: AXUIElement, until deadline: ContinuousClock.Instant? = nil) throws(AccessibilityError) -> AXUIElement {
        let context = try Self.current.required(or: .notOpen)
        try context.requireAdmission(on: self, reserving: RequestSchedule.Lease.reservation(for: element), until: deadline)
        return element
    }

    static func send(
        _ element: AXUIElement, call: AccessibilityCall, until limit: ContinuousClock.Instant? = nil, _ operation: () throws(AccessibilityError) -> AXError
    ) throws(AccessibilityError) -> AXError {
        let context = try current.required(or: .notOpen)
        let worker = context.worker
        let end = try context.configure(element, until: limit)
        let writer = call == .action ? worker : nil
        writer?.forget([element])
        defer { writer?.forget([element]) }
        let (_, start, allowance) = try context.requireAdmission(on: worker, until: end)
        let answer = try operation()
        let now = worker.currentInstant()
        let isLate = end.map { $0 <= now } == true
        replied(answer, call: call, slow: isSlow(start.duration(to: now), within: allowance), late: isLate)
        try AccessibilityError.require(call == .action || answer != .success || !isLate, .system(.timedOut))
        return answer
    }

    static func replied(_ answer: AXError, call: AccessibilityCall = .read, slow: Bool? = nil, late: Bool = false) {
        switch current {
        case let context?:
            let stalled = answer == .cannotComplete && context.worker.hasMeasuredStall
            schedule.withLock { $0.active[context.id]?.record(answer, call: call, slow: slow, stalled: stalled, late: late) }
        case nil: break
        }
    }

    static func copyAttributes(of element: AXUIElement, _ names: CFArray, into output: inout CFArray?) -> AXError { (current?.worker.calls ?? .live).copyAttributes(element, names, &output) }

    private func setTimeout(_ timeout: Duration, on element: AXUIElement) -> AXError { calls.setTimeout(element, Float(timeout / .seconds(1))) }

    // --- [ELEMENTS]

    package func visit<Value>(_ elements: [AXUIElement], _ read: (AXUIElement) throws(AccessibilityError) -> Value) throws(AccessibilityError) -> [Value] {
        try elements.map { element throws(AccessibilityError) in try read(timed(element)) }
    }

    package func access<Value: Sendable>(
        _ element: AXUIElement, priority: AccessibilityClient.Priority = .medium, call: AccessibilityCall = .read, timeout: Duration? = nil, startingAt start: ContinuousClock.Instant? = nil,
        _ operation: @escaping @Sendable (AXUIElement) throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value {
        try await perform(.init(priority: priority, call: call, timeout: timeout, start: start ?? currentInstant(), target: AXElementHandle(element))) { () throws(AccessibilityError) in
            try operation(element)
        }
    }

    // --- [ROLES]

    package func forget(_ elements: some Sequence<AXUIElement>) {
        let handles = elements.map { AXElementHandle($0) }
        state.withLock { $0.roles.forget(handles) }
    }

    static func destroy(_ handle: AXElementHandle, forgottenBy workers: some Sequence<ProcessRequests>) {
        let settled = schedule.withLock { $0.rejectPending(destroying: handle) }
        workers.forEach { $0.forget([handle.element]) }
        settled.forEach { $0.deliver() }
    }

    func read(
        _ element: Element, requesting request: ElementSnapshotRequest, priority: AccessibilityClient.Priority, timeout: Duration, startingAt start: ContinuousClock.Instant
    ) async throws(AccessibilityError) -> @Sendable (Element) -> Result<ElementSnapshot<Element>, AccessibilityError> {
        let key = RoleCache.Key(handle: AXElementHandle(element.element), owner: element.owner)
        let (revision, knownRole) = state.withLock { $0.roles.begin(key) }
        defer { state.withLock { $0.roles.settle(key) } }
        let options = RequestOptions(priority: priority, timeout: timeout, start: start, target: key.handle, owner: key.owner)
        let (binding, role) = try await perform(options) { [self] () throws(AccessibilityError) in
            let read = try element.element.snapshot(requesting: request, knownRole: knownRole)
            publish(read.role.flatMap { $0 == nil ? .some(nil) : nil }, for: key, revision: revision)
            return (read.element.binding(to: element), read.role)
        }
        publish(role, for: key, revision: revision)
        return binding
    }

    private func publish(_ role: NSAccessibility.Role??, for key: RoleCache.Key, revision: UInt64) {
        let displaced = state.withLock { held in held.termination == nil ? held.roles.publish(role, for: key, revision: revision) : [] }
        extendLifetime(displaced)
    }

    // --- [SHUTDOWN]

    package func shutdown(_ reason: AccessibilityError = .cancelled) { beginShutdown(reason)?() }

    func beginShutdown(_ reason: AccessibilityError) -> (() -> Void)? {
        let callbacks = state.withLock { held in
            let callbacks = held.termination == nil ? exchange(&held.onClose, with: [:]).values : nil
            held.termination = held.termination ?? reason
            held.roles.removeAll()
            return callbacks
        }
        return callbacks.map { callbacks in
            { [self] in
                Self.schedule.withLock { $0.rejectPending() }.forEach { $0.deliver() }
                callbacks.forEach { $0.finish(reason) }
                let joins = callbacks.map(\.join)
                state.withLock { $0.joins = joins }
                finishIfDrained()
            }
        }
    }

    package func finish() async { _ = await drained.wait() }

    private func finishIfDrained() {
        let ready = state.withLock { $0.joins != nil } && Self.schedule.withLock { $0.activeCounts[ObjectIdentifier(self)] == nil }
        switch ready ? state.withLock({ $0.joins.take() }) : nil {
        case nil: break
        case let jobs? where jobs.isEmpty: drained.resolve()
        case let jobs?:
            Task.detached { [drained] in
                await jobs.concurrentForEach { await $0() }
                drained.resolve()
            }
        }
    }
}

struct RequestOptions: Sendable {
    var priority = AccessibilityClient.Priority.medium
    var ignoresCircuit = false
    var call = AccessibilityCall.read
    var timeout: Duration?
    var start: ContinuousClock.Instant?
    var executor: (any TaskExecutor)?
    var registrar: DispatchSerialQueue?
    var target: AXElementHandle?
    var owner: ProcessInstance?
}
