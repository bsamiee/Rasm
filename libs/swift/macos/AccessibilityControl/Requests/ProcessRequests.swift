internal import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
internal import Concurrency
internal import Containers
@unsafe @preconcurrency internal import CoreFoundation
internal import Darwin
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
        let thread = unsafe pthread_mach_thread_np(pthread_self())

        var worker: ProcessRequests { request.worker }
        var id: ObjectIdentifier { request.id }

        @discardableResult func requireAdmission(
            on expected: ProcessRequests, reserving lease: RequestSchedule.Lease? = nil, until limit: ContinuousClock.Instant? = nil
        ) throws(AccessibilityError) -> (end: ContinuousClock.Instant?, start: ContinuousClock.Instant, allowance: Duration?) {
            try unsafe AccessibilityError.require(worker === expected && thread == pthread_mach_thread_np(pthread_self()), .notOpen)
            try worker.check(owner)
            let bound = try ProcessRequests.schedule.withLock { held throws(AccessibilityError) in try held.reserve(lease, for: id, until: limit) }
            let end = ProcessRequests.earlier(bound, request.deadline)
            let start = worker.currentInstant()
            let allowance = end.map { start.duration(to: $0) }
            try AccessibilityError.require(allowance.map { $0 > .zero } ?? true, .system(.timedOut))
            return (end, start, allowance)
        }

        func record(_ answer: AXError, call: AccessibilityCall, slow: Bool?, late: Bool) {
            let stalled = answer == .cannotComplete && worker.hasMeasuredStall
            ProcessRequests.schedule.withLock { $0.active[id]?.record(answer, call: call, slow: slow, stalled: stalled, late: late) }
        }

        func configure(_ element: AXUIElement, until limit: ContinuousClock.Instant?) throws(AccessibilityError) -> ContinuousClock.Instant? {
            let target = RequestSchedule.Lease.reservation(for: element)
            let (end, _, allowance) = try requireAdmission(on: worker, reserving: target, until: limit)
            try target?.configure(timeout: allowance ?? .zero, for: request)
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
    fileprivate static let schedule = Mutex(RequestSchedule())
    static let system = AXUIElementCreateSystemWide()

    private let state: Mutex<State>
    private let drained = Deferred<Void, Never>()
    private let executor: (any TaskExecutor)?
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

    init<C: Clock>(
        pid: pid_t, policy: AccessibilityClient.Policy, executor: (any TaskExecutor)? = nil, stall: @escaping @Sendable () throws(AccessibilityError) -> Duration?, clock: C,
        identity: ProcessInstance?, calls: HostCalls
    ) where C.Instant == ContinuousClock.Instant {
        (self.pid, self.policy, self.executor, self.stall, self.identity, self.calls, currentInstant) = (pid, policy, executor, stall, identity, calls, { clock.now })
        pause = { end throws(CancellationError) in do { try await clock.sleep(until: end, tolerance: nil) } catch { throw .cancelled } }
        waitUntil = { end, ready in await Task.withDeadline(at: end, clock: clock, ready) }
        makeRetirement = { ProcessRequests(pid: pid, policy: policy, executor: executor, stall: { nil }, clock: clock, identity: identity, calls: calls) }
        capacity = pid == calls.localPID ? 1 : max(1, policy.maxConcurrentRequests)
        state = Mutex(State(roles: RoleCache(capacity: policy.roleCacheCapacity), circuit: CircuitBreaker(threshold: policy.circuitBreakerFailureThreshold, cooldown: policy.circuitBreakerCooldown)))
    }

    deinit { shutdown() }

    package var application: AXUIElement { pid == 0 ? Self.system : AXUIElementCreateApplication(pid) }
    var termination: AccessibilityError? { state.withLock(\.termination) }

    // --- [DEADLINES]

    package static var deadline: ContinuousClock.Instant? { current?.request.deadline ?? enclosingDeadline }
    static var currentWorker: ProcessRequests? { current?.worker }

    static func earlier(_ first: ContinuousClock.Instant?, _ second: ContinuousClock.Instant?) -> ContinuousClock.Instant? { [first, second].compactMap(\.self).min() }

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
        priority: TaskPriority = Task.currentPriority, ignoringCircuit: Bool = false, call: AccessibilityCall = .read, timeout: Duration? = nil, executor: (any TaskExecutor)? = nil,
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
        try await withTaskCancellationHandler {
            await admission?.wait()
        } onCancel: {
            self.release(request, rejecting: .cancelled)
        }?.get()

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
        let runner: any TaskExecutor = options.registrar ?? options.executor ?? executor ?? DispatchQueue.global()
        let job =
            pid == calls.localPID && options.registrar == nil
            ? Task(priority: options.priority) { @MainActor [weak request] in await run(request) }
            : Task(executorPreference: runner, priority: options.priority) { [weak request] in await run(request) }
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
            try obstruction(to: options, at: start)?.raise()
            try context.requireAdmission(on: self)
        } catch {
            record(error)
            return .failure(error)
        }
        let outcome = Self.$current.withValue(context) { Result(catching: operation) }
        let elapsed = start.duration(to: currentInstant())
        let active = Self.schedule.withLock { $0.active[context.id] }
        let reset = active.map { context.restore($0.leases.values) }
        let failure = outcome.failure
        let isSilent = active?.reply == nil && (failure == .unanswered || failure == .unansweredMayHaveRun)
        let isUnresponsive = active?.isUnresponsive == true || isSilent && (Self.isSlow(elapsed, within: request.deadline.map { start.duration(to: $0) }) || hasMeasuredStall)
        record(isUnresponsive ? .unanswered : nil)
        let postcondition = AccessibilityError.failure { () throws(AccessibilityError) in
            switch (active?.command, active?.reply, options.call) {
            case (.cannotComplete?, _, _): try AccessibilityError.require(options.registrar != nil && failure == nil, .unansweredMayHaveRun)
            case (.some, _, _) where failure == .notOpen || failure == .unanswered: try requireLiving(options.owner)
            case (.some, _, _), (nil, nil, .action): return
            case (nil, _, _):
                try check(options.owner)
                try outcome.success.flatMap { _ in reset }?.check()
            }
        }
        let hasRecovered = postcondition == nil && failure == nil && active?.reply == .success && active?.isTimely == true && !Task.isCancelled
        state.withLock { $0.circuit.recover(since: hasRecovered ? revision : nil) }
        return postcondition.map(Result.failure) ?? outcome
    }

    // --- [CIRCUIT_BREAKER]

    package func resetCircuit() { state.withLock { $0.circuit.recover(since: $0.circuit.revision) } }

    private var hasMeasuredStall: Bool { (try? measuredStall()) != nil }

    private func obstruction(to options: RequestOptions, at now: ContinuousClock.Instant) throws(AccessibilityError) -> AccessibilityError? {
        switch (options.ignoresCircuit, state.withLock { $0.circuit.refusal(at: now) }) {
        case (true, _): nil
        case (false, let refusal?): refusal
        case (false, nil): try measuredStall()
        }
    }

    private func measuredStall() throws(AccessibilityError) -> AccessibilityError? {
        let age = pid == calls.localPID || pid == 0 || policy.unresponsiveStallThreshold <= .zero ? nil : try stall()
        return age.flatMap { $0 >= policy.unresponsiveStallThreshold ? .unresponsive(stall: $0) : nil }
    }

    private static func isSlow(_ elapsed: Duration, within allowance: Duration?) -> Bool { allowance.map { $0 > .zero && elapsed >= $0 / 2 } == true }

    private func record(_ error: AccessibilityError?) {
        let now = currentInstant()
        state.withLock { $0.circuit.record(error, at: now) }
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
        let invalidations = call == .action ? [element] : []
        worker.forget(invalidations)
        defer { worker.forget(invalidations) }
        let (_, start, allowance) = try context.requireAdmission(on: worker, until: end)
        let answer = try operation()
        let now = worker.currentInstant()
        let isLate = end.map { $0 <= now } == true
        replied(answer, call: call, slow: isSlow(start.duration(to: now), within: allowance), late: isLate)
        try AccessibilityError.require(call == .action || answer != .success || !isLate, .system(.timedOut))
        return answer
    }

    static func replied(_ answer: AXError, call: AccessibilityCall = .read, slow: Bool? = nil, late: Bool = false) { current?.record(answer, call: call, slow: slow, late: late) }

    static func copyAttributes(of element: AXUIElement, _ names: CFArray, options: AXCopyMultipleAttributeOptions, into output: inout CFArray?) -> AXError {
        (current?.worker.calls ?? .live).copyAttributes(element, names, options, &output)
    }

    fileprivate func setTimeout(_ timeout: Duration, on element: AXUIElement) -> AXError { calls.setTimeout(element, Float(timeout / .seconds(1))) }

    // --- [ELEMENTS]

    package func visit<Value>(_ elements: [AXUIElement], _ read: (AXUIElement) throws(AccessibilityError) -> Value) throws(AccessibilityError) -> [Value] {
        try elements.map { element throws(AccessibilityError) in try read(timed(element)) }
    }

    package func access<Value: Sendable>(
        _ element: AXUIElement, priority: TaskPriority = Task.currentPriority, call: AccessibilityCall = .read, timeout: Duration? = nil, startingAt start: ContinuousClock.Instant? = nil,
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
        _ element: Element, requesting request: ElementSnapshotRequest, priority: TaskPriority, timeout: Duration, startingAt start: ContinuousClock.Instant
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
        let jobs = Self.schedule.withLock { schedule in
            let active = schedule.activeCounts[ObjectIdentifier(self)]
            return state.withLock { held in active == nil ? held.joins.take() : nil }
        }
        jobs?.finish(resolving: drained)
    }

}

extension RequestSchedule.Lease {
    fileprivate func configure(timeout: Duration, for request: RequestSchedule.Request) throws(AccessibilityError) {
        try request.worker.setTimeout(timeout, on: handle.element).check()
        ProcessRequests.schedule.withLock { $0.active[request.id]?.leases[id]?.isConfigured = true }
    }
}

extension Array where Element == @Sendable () async -> Void {
    fileprivate func finish(resolving drained: Deferred<Void, Never>) {
        Task.detached {
            await concurrentForEach { await $0() }
            drained.resolve()
        }
    }
}

struct RequestOptions: Sendable {
    var priority = Task.currentPriority
    var ignoresCircuit = false
    var call = AccessibilityCall.read
    var timeout: Duration?
    var start: ContinuousClock.Instant?
    var executor: (any TaskExecutor)?
    var registrar: DispatchSerialQueue?
    var target: AXElementHandle?
    var owner: ProcessInstance?
}

struct HostCalls: Sendable {
    static let live = Self()

    var localPID = getpid()
    var instance: @Sendable (pid_t) throws(Errno) -> ProcessInstance = { pid throws(Errno) in try ProcessInstance(of: pid) }
    var presence: @Sendable (ProcessInstance) throws(Errno) -> ProcessInstance.Presence = { process throws(Errno) in try process.presence() }
    var exit: @Sendable (ProcessInstance) async throws(Errno) -> Void = { process async throws(Errno) in _ = try await process.waitForExit() }
    var processes: @Sendable (AXUIElement) -> (reported: pid_t?, actual: pid_t?) = { element in (element.process, element.actualProcess) }
    var setTimeout: @Sendable (AXUIElement, Float) -> AXError = { element, seconds in AXUIElementSetMessagingTimeout(element, seconds) }
    var copyAttributes: @Sendable (AXUIElement, CFArray, AXCopyMultipleAttributeOptions, inout CFArray?) -> AXError = { element, names, options, output in
        unsafe AXUIElementCopyMultipleAttributeValues(element, names, options, &output)
    }
    var observers = SharedObserver.Pool.shared
}

struct RoleCache: Sendable {
    struct Key: Hashable, Sendable {
        let handle: AXElementHandle
        let owner: ProcessInstance?
    }

    private var roles: BoundedCache<Key, NSAccessibility.Role>
    private var reads: [Key: (count: Int, revisionFloor: UInt64)] = [:]
    private var bindings: [AXElementHandle: Set<Key>] = [:]
    private var revision: UInt64 = 0

    init(capacity: Int) { roles = BoundedCache(capacity: capacity) }

    mutating func begin(_ key: Key) -> (revision: UInt64, role: NSAccessibility.Role?) {
        revision &+= 1
        reads[key, default: (0, 0)].count += 1
        bindings[key.handle, default: []].insert(key)
        return (revision, roles[key])
    }

    mutating func settle(_ key: Key) {
        reads[key] = reads[key].flatMap { $0.count > 1 ? ($0.count - 1, $0.revisionFloor) : nil }
        prune(key)
    }

    mutating func publish(_ sampled: NSAccessibility.Role??, for key: Key, revision: UInt64) -> [(key: Key, value: NSAccessibility.Role)] {
        let role = reads[key].flatMap { revision > $0.revisionFloor ? sampled : nil }
        reads[key] = reads[key].map { ($0.count, role == nil ? $0.revisionFloor : revision) }
        switch role {
        case .some(let role?):
            let change = roles.insert(role, forKey: key)
            change.absent.forEach { prune($0.key) }
            return change.displaced
        case .some(nil): return roles.removeValue(forKey: key).map { [(key, $0)] } ?? []
        case nil: return []
        }
    }

    mutating func forget(_ handles: some Sequence<AXElementHandle>) {
        handles.flatMap { bindings[$0] ?? [] }.forEach { key in
            roles.removeValue(forKey: key)
            reads[key]?.revisionFloor = revision
            prune(key)
        }
    }

    mutating func removeAll() {
        roles.removeAll()
        bindings = Dictionary(grouping: reads.keys, by: \.handle).mapValues { Set($0) }
    }

    private mutating func prune(_ key: Key) {
        let isUsed = reads[key] != nil || roles.peek(key) != nil
        let remaining = isUsed ? bindings[key.handle] : bindings[key.handle]?.subtracting([key])
        bindings[key.handle] = remaining?.isEmpty == false ? remaining : nil
    }
}

private struct CircuitBreaker: Sendable {
    private enum State: Sendable {
        case closed(failures: Int)
        case open(until: ContinuousClock.Instant)
    }

    let threshold: Int
    let cooldown: Duration
    private(set) var revision: UInt64 = 0
    private var state = State.closed(failures: 0)

    init(threshold: Int, cooldown: Duration) { (self.threshold, self.cooldown) = (threshold, cooldown) }

    func refusal(at now: ContinuousClock.Instant) -> AccessibilityError? {
        switch state {
        case .open(let end) where now < end: .circuitOpen(retryAfter: now.duration(to: end))
        case .closed, .open: nil
        }
    }

    mutating func record(_ error: AccessibilityError?, at now: ContinuousClock.Instant) {
        let counts = threshold > 0 && cooldown > .zero && (error == .unanswered || error?.is(\.unresponsive) == true)
        revision &+= counts ? 1 : 0
        state =
            switch state {
            case _ where !counts: state
            case .open(let end) where now < end: state
            case .closed(let failures) where failures < threshold - 1: .closed(failures: failures + 1)
            case .open where threshold > 1: .closed(failures: 1)
            case .closed, .open: .open(until: now.advanced(by: cooldown))
            }
    }

    mutating func recover(since observed: UInt64?) { state = observed == revision ? .closed(failures: 0) : state }
}
