package import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
package import CoreGraphics
internal import Darwin
internal import Dispatch
package import Encoding
internal import Foundation
internal import OrderedCollections
package import Processes
internal import Synchronization
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

package enum AXCallPriority: Comparable, CaseIterable, Sendable {
    case low
    case medium
    case high
}

package enum AXWorkerRoute: Sendable {
    case main
    case caller
    case thread(DedicatedRunLoopThread)
}

// --- [MODELS] --------------------------------------------------------------------------

package enum AXCallOutcome<Value: Sendable>: Sendable {
    case success(Value)
    case unresponsive(stall: Duration)
    case circuitOpen(retryAfter: Duration)
    case failed(DomainError<WindowServerReason>)

    init(catching operation: () throws(DomainError<WindowServerReason>) -> Value) {
        self =
            switch Result(catching: operation) {
            case .success(let value): .success(value)
            case .failure(let error): .failed(error)
            }
    }

    package func value(for pid: pid_t) throws(DomainError<WindowServerReason>) -> Value {
        switch self {
        case .success(let value): value
        case .unresponsive, .circuitOpen: throw DomainError<WindowServerReason>(subject: "pid \(pid)", reason: .unresponsive)
        case .failed(let error): throw error
        }
    }
}

extension AXCallOutcome: Equatable where Value: Equatable {}

package struct AXWorkerPolicy: Equatable, Sendable {
    // --- [PROPERTIES]

    package let messagingTimeout: Duration
    package let unresponsiveStallThreshold: Duration
    package let circuitBreakerFailureThreshold: Int
    package let circuitBreakerCooldown: Duration
    package let droppedAttributeRetryCap: Int
    package let observerDetachTimeout: Duration
    package let windowCacheCapacity: Int
    package let menuSearchMaxDepth: Int

    package static let `default` = Self()

    // --- [INITIALIZATION]

    package init(
        messagingTimeout: Duration = .seconds(1), unresponsiveStallThreshold: Duration = .seconds(1), circuitBreakerFailureThreshold: Int = 3, circuitBreakerCooldown: Duration = .seconds(5),
        droppedAttributeRetryCap: Int = 3, observerDetachTimeout: Duration = .seconds(1), windowCacheCapacity: Int = 256, menuSearchMaxDepth: Int = 4
    ) {
        (self.messagingTimeout, self.unresponsiveStallThreshold, self.circuitBreakerCooldown, self.observerDetachTimeout) = (
            messagingTimeout, unresponsiveStallThreshold, circuitBreakerCooldown, observerDetachTimeout
        )
        (self.circuitBreakerFailureThreshold, self.droppedAttributeRetryCap, self.windowCacheCapacity, self.menuSearchMaxDepth) = (
            max(1, circuitBreakerFailureThreshold), max(0, droppedAttributeRetryCap), max(1, windowCacheCapacity), max(1, menuSearchMaxDepth)
        )
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package final class ProcessAXWorker<ClockType: Clock<Duration>>: Sendable {
    // --- [TYPES]

    private enum Circuit: Sendable {
        case closed(failures: Int)
        case open(until: ClockType.Instant)

        func tripped(_ threshold: Int, until deadline: ClockType.Instant) -> Self {
            let failures =
                switch self {
                case .closed(let failures): failures + 1
                case .open: 1
                }
            return failures >= threshold ? .open(until: deadline) : .closed(failures: failures)
        }
    }

    private enum Lane: Sendable {
        case main
        case caller
        case idle
        case starting
        case running(DedicatedRunLoopThread, owned: Bool)
    }

    private enum Admission {
        case start
        case drain(DedicatedRunLoopThread)
        case queued
        case cancelled
    }

    private struct Job: Sendable {
        let id: UUID
        let priority: AXCallPriority
        let run: @Sendable () -> Void
        let cancel: @Sendable () -> Void
    }

    private struct Live: Sendable {
        var lane: Lane
        var jobs: [Job] = []
        var observers: [UUID: @Sendable () -> Void] = [:]
        var retries: [NSAccessibility.Attribute: Int] = [:]

        mutating func admit(_ job: Job) -> Admission {
            jobs.append(job)
            switch lane {
            case .idle:
                lane = .starting
                return .start
            case .starting: return .queued
            case .running(let thread, _): return .drain(thread)
            case .main, .caller: preconditionFailure("An immediate AX worker cannot queue jobs")
            }
        }

        mutating func next() -> (@Sendable () -> Void)? { jobs.indices.max { lhs, rhs in jobs[lhs].priority < jobs[rhs].priority }.map { index in jobs.remove(at: index).run } }

        mutating func withdraw(_ id: UUID) -> (@Sendable () -> Void)? { jobs.firstIndex { job in job.id == id }.map { index in jobs.remove(at: index).cancel } }
    }

    private struct State: Sendable {
        var live: Live?
        var circuit = Circuit.closed(failures: 0)

        mutating func observe(_ id: UUID, until finish: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)? {
            live?.observers[id] = finish
            return live == nil ? finish : nil
        }
    }

    // --- [STATE]

    private let pid: pid_t
    private let policy: AXWorkerPolicy
    private let identity: ProcessInstance?
    private let clock: ClockType
    private let stall: @Sendable () -> Duration?
    private let startObserver:
        (
            @Sendable (pid_t, [NSAccessibility.Notification], @escaping @Sendable ((notification: NSAccessibility.Notification, window: CGWindowID?)) -> Void) throws(DomainError<WindowServerReason>)
                -> @Sendable () -> Void
        )?
    private let windows: AXWindowIdentityCache
    private let state: Mutex<State>

    private var cancellation: DomainError<WindowServerReason> { DomainError<WindowServerReason>(subject: "AXWorker(\(pid))", reason: .cancelled) }

    // --- [INITIALIZATION]

    package init(
        pid: pid_t, connectionID: Int32, policy: AXWorkerPolicy = .default,
        responsivenessProbe: @escaping @Sendable (pid_t, Int32) -> Duration? = { pid, connection in ProcessSerial.of(pid).flatMap { serial in try? serial.pendingEventAge(connectionID: connection) } },
        startObserver: (
            @Sendable (pid_t, [NSAccessibility.Notification], @escaping @Sendable ((notification: NSAccessibility.Notification, window: CGWindowID?)) -> Void) throws(DomainError<WindowServerReason>)
                -> @Sendable () -> Void
        )? = nil, clock: ClockType = ContinuousClock(), route: AXWorkerRoute? = nil, identity: ProcessInstance? = nil
    ) {
        (self.pid, self.policy, self.identity, self.clock, self.startObserver) = (pid, policy, identity, clock, startObserver)
        stall = { [own = pid == getpid()] in own ? nil : responsivenessProbe(pid, connectionID) }
        let lane: Lane =
            switch (route, pid) {
            case (.main, _), (nil, getpid()): .main
            case (.caller, _): .caller
            case (.thread(let thread), _): .running(thread, owned: false)
            case (nil, _): .idle
            }
        state = Mutex(State(live: Live(lane: lane)))
        windows = AXWindowIdentityCache(pid: pid, policy: policy)
    }

    deinit { shutdown() }

    // --- [LIFECYCLE]

    package func shutdown() {
        let ended = state.withLock { held in held.live.take() }
        switch ended?.lane {
        case .running(let thread, owned: true): thread.stop()
        default: break
        }
        ended?.jobs.forEach { job in job.cancel() }
        ended?.observers.values.forEach { finish in finish() }
        windows.invalidate()
    }

    // --- [SCHEDULING]

    package func perform<Value: Sendable>(priority: AXCallPriority = .medium, operation: @escaping @Sendable () throws(DomainError<WindowServerReason>) -> Value) async -> AXCallOutcome<Value> {
        switch state.withLock({ $0.live?.lane }) {
        case .main: await MainActor.run { self.execute(operation) }
        case .caller: execute(operation)
        case nil: .failed(cancellation)
        case .idle, .starting, .running: await perform(operation, priority: priority)
        }
    }

    package func performSync<Value: Sendable>(priority: AXCallPriority = .medium, operation: @escaping @Sendable () throws(DomainError<WindowServerReason>) -> Value) -> AXCallOutcome<Value> {
        switch state.withLock({ $0.live?.lane }) {
        case .main: CFRunLoopGetMain().run { self.execute(operation) }
        case .caller: execute(operation)
        case nil: .failed(cancellation)
        case .running(let thread, _) where CFRunLoopGetCurrent() === thread.runLoop: AXCallOutcome(catching: operation)
        case _ where Task.isCancelled: .failed(cancellation)
        case .idle, .starting, .running: BlockingSlot<AXCallOutcome<Value>>.wait { deliver in self.submit(operation, priority: priority, id: UUID(), deliver: deliver) }
        }
    }

    private func perform<Value: Sendable>(_ operation: @escaping @Sendable () throws(DomainError<WindowServerReason>) -> Value, priority: AXCallPriority) async -> AXCallOutcome<Value> {
        let id = UUID()
        let cancelled = Atomic(false)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.submit(operation, priority: priority, id: id, cancelled: { cancelled.load(ordering: .acquiring) }) { outcome in continuation.resume(returning: outcome) }
            }
        } onCancel: {
            cancelled.store(true, ordering: .releasing)
            self.state.withLock { held in held.live?.withdraw(id) }?()
        }
    }

    package func readAttributes(
        of element: AXUIElement, attributes requested: [NSAccessibility.Attribute], priority: AXCallPriority = .medium
    ) async -> AXCallOutcome<(values: [NSAccessibility.Attribute: AttributeValue], dropped: [NSAccessibility.Attribute])> {
        await perform(priority: priority) { () throws(DomainError<WindowServerReason>) in try self.attributes(requested, of: element) }
    }

    package func readElementSync(of element: AXUIElement) -> AXCallOutcome<(element: AccessibilityElement, handles: [AXUIElement])> {
        performSync { () throws(DomainError<WindowServerReason>) in
            let target = self.timed(element)
            var handles = [target]
            let intern = { (ref: AXUIElement) in
                handles.append(ref)
                return AccessibilityElement.ID(rawValue: handles.count - 1)
            }
            let (answer, read) = target.element(0, reading: { requested, advertised in self.batch(requested, of: target, advertised: advertised, interning: intern) }, interning: intern)
            switch answer {
            case .success: return (read, handles)
            case let refused: throw DomainError<WindowServerReason>(refused, subject: "AX element", process: self.pid)
            }
        }
    }

    package func access<Value: Sendable>(_ element: AXUIElement, _ operation: @escaping @Sendable (AXUIElement) throws(DomainError<WindowServerReason>) -> Value) async -> AXCallOutcome<Value> {
        await perform { () throws(DomainError<WindowServerReason>) in try operation(self.timed(element)) }
    }

    package func notifications(
        for events: [NSAccessibility.Notification]
    ) async throws(DomainError<WindowServerReason>) -> AsyncStream<(notification: NSAccessibility.Notification, window: CGWindowID?)> {
        let (stream, continuation) = AsyncStream.makeStream(of: (notification: NSAccessibility.Notification, window: CGWindowID?).self)
        let id = UUID()
        continuation.onTermination = { [weak self] _ in self?.state.withLock { held in held.live?.observers.removeValue(forKey: id) }?() }
        try await perform { [self] () throws(DomainError<WindowServerReason>) in
            let stop =
                switch startObserver {
                case let start?: try start(pid, events) { event in continuation.yield(event) }
                case nil:
                    try AXObserverSession(pid: pid, detachTimeout: policy.observerDetachTimeout) { [weak windows = self.windows] element, notification, _ in
                        let known: CGWindowID? =
                            switch notification {
                            case .uiElementDestroyed: windows?.remove(element)
                            default: windows?.id(of: element) ?? element.drawingWindowID
                            }
                        _ = (notification == .windowCreated ? known : nil).map { windows?.store(element, for: $0) }
                        continuation.yield((notification, known))
                    }.register(events)
                }
            let finish: @Sendable () -> Void = {
                stop()
                continuation.finish()
            }
            state.withLock { held in held.observe(id, until: finish) }?()
        }.value(for: pid)
        return stream
    }

    private func submit<Value: Sendable>(
        _ operation: @escaping @Sendable () throws(DomainError<WindowServerReason>) -> Value, priority: AXCallPriority, id: UUID, cancelled: @escaping @Sendable () -> Bool = { false },
        deliver: @escaping @Sendable (AXCallOutcome<Value>) -> Void
    ) {
        let cancel: @Sendable () -> Void = { deliver(.failed(self.cancellation)) }
        let run: @Sendable () -> Void = { deliver(cancelled() ? .failed(self.cancellation) : self.execute(operation)) }
        let job = Job(id: id, priority: priority, run: run, cancel: cancel)
        switch state.withLock({ held in cancelled() ? .cancelled : held.live?.admit(job) ?? .cancelled }) {
        case .start: DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.startLane() }
        case .drain(let thread): schedule(on: thread)
        case .queued: break
        case .cancelled: cancel()
        }
    }

    private func startLane() {
        switch state.withLock({ $0.live?.lane }) {
        case .starting:
            let thread = DedicatedRunLoopThread(name: "Accessibility.worker.\(pid)")
            let ready = state.withLock { held -> Int? in
                held.live?.lane = .running(thread, owned: true)
                return held.live?.jobs.count
            }
            switch ready {
            case let count?: (0..<count).forEach { _ in schedule(on: thread) }
            case nil: thread.stop()
            }
        default: break
        }
    }

    private func schedule(on thread: DedicatedRunLoopThread) { thread.runLoop.perform { [weak self] in self?.state.withLock { held in held.live?.next() }?() } }

    // --- [EXECUTION]

    private func execute<Value: Sendable>(_ operation: () throws(DomainError<WindowServerReason>) -> Value) -> AXCallOutcome<Value> {
        let now = clock.now
        let (running, circuit) = state.withLock { held in (held.live != nil, held.circuit) }
        let refusals: [() -> AXCallOutcome<Value>?] = [
            { [self] in Task.isCancelled || !running ? .failed(cancellation) : nil },
            { [self] in identity.flatMap { expected -> AXCallOutcome<Value>? in expected.hasExited ? .failed(DomainError<WindowServerReason>(subject: "pid \(pid)", reason: .noSuchProcess)) : nil } },
            {
                switch circuit {
                case .open(let until) where now < until: .circuitOpen(retryAfter: now.duration(to: until))
                case .open, .closed: nil
                }
            }, { [self] in stall().flatMap { age -> AXCallOutcome<Value>? in age >= policy.unresponsiveStallThreshold ? .unresponsive(stall: age) : nil } }
        ]
        let outcome = refusals.lazy.compactMap { refusal in refusal() }.first ?? AXCallOutcome(catching: operation)
        let deadline = clock.now.advanced(by: policy.circuitBreakerCooldown)
        state.withLock { held in
            held.circuit =
                switch outcome {
                case .success: .closed(failures: 0)
                case .unresponsive: held.circuit.tripped(policy.circuitBreakerFailureThreshold, until: deadline)
                case .failed(let error) where [.unresponsive, .unanswered, .unansweredMayHaveRun].contains(error.reason): held.circuit.tripped(policy.circuitBreakerFailureThreshold, until: deadline)
                case .failed, .circuitOpen: held.circuit
                }
        }
        return outcome
    }

    // --- [ACCESSIBILITY]

    package var application: AXUIElement { timed(AXUIElementCreateApplication(pid)) }

    package func timed(_ element: AXUIElement) -> AXUIElement {
        _ = AXUIElementSetMessagingTimeout(element, Float(policy.messagingTimeout / .seconds(1)))
        return element
    }

    fileprivate func attributes(
        _ requested: [NSAccessibility.Attribute], of element: AXUIElement
    ) throws(DomainError<WindowServerReason>) -> (values: [NSAccessibility.Attribute: AttributeValue], dropped: [NSAccessibility.Attribute]) {
        let batch = batch(requested, of: timed(element), advertised: nil, interning: { _ in nil })
        switch batch.answer {
        case .success:
            let dropped = batch.slots.filter(\.observation.isUnanswered).map(\.attribute)
            let unanswered = Set(dropped)
            return (batch.values.filter { attribute, _ in !unanswered.contains(attribute) }, dropped)
        case let refused: throw DomainError<WindowServerReason>(refused, subject: requested.map(\.rawValue).joined(separator: ","), process: pid)
        }
    }

    private func batch(
        _ requested: [NSAccessibility.Attribute], of target: AXUIElement, advertised: Set<NSAccessibility.Attribute>?, interning intern: @escaping (AXUIElement) -> AccessibilityElement.ID?
    ) -> AXAttributeBatch {
        let batch = target.attributeBatch(Array(OrderedSet(requested)), interning: intern)
        switch batch.answer {
        case .success:
            let attempts = state.withLock { $0.live?.retries ?? [:] }
            let hasOmissions = batch.slots.contains { slot in
                switch slot.observation {
                case .unanswered: attempts[slot.attribute, default: 0] < policy.droppedAttributeRetryCap
                default: false
                }
            }
            let offered: Set<NSAccessibility.Attribute>? =
                switch (advertised, hasOmissions) {
                case (let advertised?, _): advertised
                case (nil, true):
                    switch target.attributeNames() {
                    case (.success, let names): Set(names)
                    default: nil
                    }
                case (nil, false): nil
                }
            let slots = batch.slots.map { slot -> AXAttributeBatch.Slot in
                let recovered =
                    switch slot.observation {
                    case .refused(.cannotComplete): recover(slot.attribute, of: target, interning: intern)
                    case .unanswered where offered?.contains(slot.attribute) != false: recover(slot.attribute, of: target, interning: intern)
                    default: Optional<AXAttributeBatch.Observation>.none
                    }
                switch (recovered ?? slot.observation).isUnanswered {
                case true: break
                case false: state.withLock { held in held.live?.retries[slot.attribute] = nil }
                }
                return AXAttributeBatch.Slot(attribute: slot.attribute, initial: slot.initial, recovery: recovered)
            }
            return AXAttributeBatch(answer: batch.answer, slots: slots)
        default: return batch
        }
    }

    private func recover(_ attribute: NSAccessibility.Attribute, of target: AXUIElement, interning intern: @escaping (AXUIElement) -> AccessibilityElement.ID?) -> AXAttributeBatch.Observation? {
        sequence(state: ()) { [self] _ -> AXAttributeBatch.Observation? in
            let canRetry = state.withLock { held -> Bool in
                switch (held.live?.retries[attribute] ?? 0, held.live != nil, Task.isCancelled) {
                case (let attempts, true, false) where attempts < policy.droppedAttributeRetryCap:
                    held.live?.retries[attribute] = attempts + 1
                    return true
                default: return false
                }
            }
            switch canRetry ? target.rawAttribute(attribute) : nil {
            case .some((.success, let value?)): return AttributeValue.observe(value, interning: intern)
            case .some((.success, nil)): return .unanswered
            case .some((let refused, _)): return .refused(refused)
            case nil: return nil
            }
        }.first { observation in !observation.isUnanswered }
    }

    fileprivate func window(_ id: CGWindowID) throws(DomainError<WindowServerReason>) -> AXUIElement? {
        switch windows.element(for: id) {
        case let cached?: cached
        case nil:
            switch application.rawAttribute(.windows) {
            case (.success, let listed):
                (listed as? [AnyObject] ?? []).lazy.compactMap(AXUIElement.decode).first { element in element.drawingWindowID == id }.map { (element: AXUIElement) -> AXUIElement in
                    windows.store(element, for: id)
                    return element
                }
            case (let refused, _): throw DomainError<WindowServerReason>(refused, subject: "AXWindows of pid \(pid)", process: pid)
            }
        }
    }

    fileprivate func menuItem(_ identifier: String, for window: CGWindowID) throws(DomainError<WindowServerReason>) -> AXUIElement {
        let bar = application.rawAttribute(.menuBar).value.flatMap(AXUIElement.decode)
        let item = bar.flatMap { (bar: AXUIElement) -> AXUIElement? in
            let levels = sequence(first: (frontier: [bar], seen: Set([bar]))) { level in
                let next = level.frontier.flatMap { parent in (parent.rawAttribute(.children).value as? [AnyObject] ?? []).compactMap(AXUIElement.decode) }.filter { child in
                    !level.seen.contains(child)
                }
                return next.isEmpty ? nil : (frontier: next, seen: level.seen.union(next))
            }
            return levels.prefix(policy.menuSearchMaxDepth + 1).lazy.flatMap(\.frontier).first { candidate in candidate.value(.identifier).value?.text == identifier }
        }
        return switch (bar, item) {
        case (_, let item?): item
        case (nil, nil): throw DomainError<WindowServerReason>(subject: "AXMenuBar of pid \(pid)", reason: .absent)
        case (.some, nil): throw DomainError<WindowServerReason>(subject: "menu action \(identifier) for window \(window)", reason: .absent)
        }
    }

    fileprivate func failure(_ status: AXError, _ subject: String, window: CGWindowID, call: AccessibilityCall = .read) -> DomainError<WindowServerReason> {
        let stale: CGWindowID? =
            switch status {
            case .invalidUIElement: window
            default: nil
            }
        _ = stale.map { stale in windows.remove(stale) }
        return DomainError<WindowServerReason>(status, subject: "\(subject) of window \(window)", process: pid, call: call)
    }

    fileprivate func check(_ status: AXError, _ subject: String, window: CGWindowID, call: AccessibilityCall = .read) throws(DomainError<WindowServerReason>) {
        try (status == .success ? .success(()) : Result<Void, DomainError<WindowServerReason>>.failure(failure(status, subject, window: window, call: call))).get()
    }
}

package final class ProcessAXWorkerPool: Sendable {
    // --- [STATE]

    private let connectionID: Int32
    private let policy: AXWorkerPolicy
    private struct Worker: Sendable {
        let worker: ProcessAXWorker<ContinuousClock>
        let watch: Task<Void, Never>

        func retire() {
            watch.cancel()
            worker.shutdown()
        }
    }

    private let workers = Mutex<[ProcessInstance: Worker]?>([:])

    // --- [INITIALIZATION]

    package init(connectionID: Int32, policy: AXWorkerPolicy = .default) { (self.connectionID, self.policy) = (connectionID, policy) }

    deinit { shutdown() }

    // --- [OPERATIONS]

    package func shutdown() { workers.withLock { table in table.take() }?.values.forEach { held in held.retire() } }

    package func worker(for pid: pid_t) throws(DomainError<WindowServerReason>) -> ProcessAXWorker<ContinuousClock> {
        let identity = try DomainError<WindowServerReason>.catching(subject: "pid \(pid)", as: { _ in .noSuchProcess }) { try ProcessInstance(of: pid) }
        let (held, retired) = try workers.withLock { table throws(DomainError<WindowServerReason>) -> (Worker, [Worker]) in
            switch (table != nil, table?[identity]) {
            case (false, _): throw .init(subject: "AX worker pool", reason: .cancelled)
            case (_, let held?): return (held, [])
            case (true, nil):
                let retired = table?.filter { instance, _ in instance.pid == pid || instance.hasExited } ?? [:]
                let held = Worker(worker: ProcessAXWorker<ContinuousClock>(pid: pid, connectionID: connectionID, policy: policy, identity: identity), watch: watch(identity))
                retired.keys.forEach { instance in table?[instance] = nil }
                table?[identity] = held
                return (held, Array(retired.values))
            }
        }
        retired.forEach { obsolete in obsolete.retire() }
        return held.worker
    }

    private func watch(_ identity: ProcessInstance) -> Task<Void, Never> {
        Task { [weak self] in
            let exited = await identity.exits().first { outcome in outcome.is(\.success) || identity.hasExited }
            exited.flatMap { _ in self?.workers.withLock { table in table?.removeValue(forKey: identity) } }?.retire()
        }
    }
}

package struct AXWindowAccess: Sendable {
    // --- [CALLS]

    package let frame: @Sendable (CGWindowID, pid_t) throws(DomainError<WindowServerReason>) -> CGRect?
    package let role: @Sendable (CGWindowID, pid_t) throws(DomainError<WindowServerReason>) -> NSAccessibility.Role?
    package let isSettable: @Sendable (NSAccessibility.Attribute, CGWindowID, pid_t) throws(DomainError<WindowServerReason>) -> Bool
    package let writeFrameAttribute: @Sendable (NSAccessibility.Attribute, AttributeValue.Scalar, CGWindowID, pid_t) throws(DomainError<WindowServerReason>) -> Void
    package let enhancedUserInterface: @Sendable (pid_t) throws(DomainError<WindowServerReason>) -> Bool
    package let setEnhancedUserInterface: @Sendable (Bool, pid_t) throws(DomainError<WindowServerReason>) -> Void
    package let performRaise: @Sendable (CGWindowID, pid_t) throws(DomainError<WindowServerReason>) -> Void
    package let performSystemMenuAction: @Sendable (SystemWindowAction, CGWindowID, pid_t) throws(DomainError<WindowServerReason>) -> Void
    var workers: (@Sendable (pid_t) throws(DomainError<WindowServerReason>) -> ProcessAXWorker<ContinuousClock>)?

    // --- [FACTORIES]

    package static func live(in pool: ProcessAXWorkerPool) -> Self { hosted(by: pool.worker(for:), target: nil) }

    package static func targeted(_ element: AXUIElement, windowID: CGWindowID, pid: pid_t, connectionID: Int32) -> Self {
        let worker = (try? ProcessInstance(of: pid)).map { identity in ProcessAXWorker<ContinuousClock>(pid: pid, connectionID: connectionID, identity: identity) }
        return hosted(
            by: { requested throws(DomainError<WindowServerReason>) in
                switch (worker, requested) {
                case (let worker?, pid): worker
                case (.some, _), (nil, _): throw DomainError<WindowServerReason>(subject: "pid \(requested)", reason: .noSuchProcess)
                }
            }, target: (element, windowID))
    }

    // --- [EXECUTION]

    package func perform<Value: Sendable>(
        pid: pid_t, priority: AXCallPriority = .high, operation: @escaping @Sendable () throws(DomainError<WindowServerReason>) -> Value
    ) async throws(DomainError<WindowServerReason>) -> Value {
        switch workers {
        case let workers?: try await workers(pid).perform(priority: priority, operation: operation).value(for: pid)
        case nil: try operation()
        }
    }

    private static func hosted(
        by workers: @escaping @Sendable (pid_t) throws(DomainError<WindowServerReason>) -> ProcessAXWorker<ContinuousClock>, target: (element: AXUIElement, id: CGWindowID)?
    ) -> Self {
        @Sendable func run<Value: Sendable>(
            _ pid: pid_t, _ priority: AXCallPriority, _ body: @escaping @Sendable (ProcessAXWorker<ContinuousClock>) throws(DomainError<WindowServerReason>) -> Value
        ) throws(DomainError<WindowServerReason>) -> Value {
            let worker = try workers(pid)
            return try worker.performSync(priority: priority) { () throws(DomainError<WindowServerReason>) -> Value in try body(worker) }.value(for: pid)
        }
        @Sendable func window(_ id: CGWindowID, of worker: ProcessAXWorker<ContinuousClock>) throws(DomainError<WindowServerReason>) -> AXUIElement? {
            switch target {
            case let target?: target.id == id ? worker.timed(target.element) : nil
            case nil: try worker.window(id).map(worker.timed)
            }
        }
        @Sendable func existing(_ id: CGWindowID, of worker: ProcessAXWorker<ContinuousClock>) throws(DomainError<WindowServerReason>) -> AXUIElement {
            switch try window(id, of: worker) {
            case let located?: located
            case nil: throw DomainError<WindowServerReason>(subject: "window \(id)", reason: .absent)
            }
        }
        return Self(
            frame: { id, pid throws(DomainError<WindowServerReason>) in
                try run(pid, .high) { worker throws(DomainError<WindowServerReason>) -> CGRect? in
                    try window(id, of: worker).flatMap { located throws(DomainError<WindowServerReason>) -> CGRect? in
                        let read = try worker.attributes([.position, .size], of: located)
                        let refusal = read.values.values.lazy.compactMap(\.refused).first.flatMap { refused in AXError(rawValue: refused.rawValue) } ?? .success
                        return switch (read.dropped, refusal) {
                        case ([], .success): read.values.frame
                        case ([], let status): throw worker.failure(status, "frame", window: id)
                        case (_, _): throw DomainError<WindowServerReason>(subject: "frame of window \(id)", reason: .unanswered)
                        }
                    }
                }
            },
            role: { id, pid throws(DomainError<WindowServerReason>) in
                try run(pid, .medium) { worker throws(DomainError<WindowServerReason>) -> NSAccessibility.Role? in
                    try window(id, of: worker).flatMap { located throws(DomainError<WindowServerReason>) -> NSAccessibility.Role? in
                        let read = located.value(.role)
                        return switch read.answer {
                        case .success: read.value?.text.map(NSAccessibility.Role.init(rawValue:))
                        case .attributeUnsupported, .noValue: nil
                        case let refused: throw worker.failure(refused, NSAccessibility.Attribute.role.rawValue, window: id)
                        }
                    }
                }
            },
            isSettable: { attribute, id, pid throws(DomainError<WindowServerReason>) in
                try run(pid, .medium) { worker throws(DomainError<WindowServerReason>) -> Bool in
                    try window(id, of: worker).map { located throws(DomainError<WindowServerReason>) -> Bool in
                        let read = located.isSettable(attribute)
                        return switch read.answer {
                        case .success: read.settable
                        case .attributeUnsupported, .noValue: false
                        case let refused: throw worker.failure(refused, attribute.rawValue, window: id)
                        }
                    } ?? false
                }
            },
            writeFrameAttribute: { attribute, value, id, pid throws(DomainError<WindowServerReason>) in
                try run(pid, .high) { worker throws(DomainError<WindowServerReason>) -> Void in
                    let located = try existing(id, of: worker)
                    let encoded: CFTypeRef? =
                        switch (attribute, value) {
                        case (_, .bool(let flag)): flag as NSNumber
                        case (.position, .rect(let frame)): AXValue.encode(frame.origin)
                        case (.size, .rect(let frame)): AXValue.encode(frame.size)
                        case (_, .number), (_, .text), (_, .date), (_, .rect): nil
                        }
                    let status: AXError =
                        switch encoded {
                        case let encoded?: located.writeAttribute(attribute, value: encoded)
                        case nil: throw DomainError<WindowServerReason>(subject: attribute.rawValue, reason: .invalidValue(value))
                        }
                    try worker.check(status, attribute.rawValue, window: id)
                }
            },
            enhancedUserInterface: { pid throws(DomainError<WindowServerReason>) in
                try run(pid, .high) { worker throws(DomainError<WindowServerReason>) -> Bool in
                    let read = worker.application.value(.enhancedUserInterface)
                    return switch read.answer {
                    case .success, .attributeUnsupported, .noValue: read.value?.bool ?? false
                    case let refused: throw DomainError<WindowServerReason>(refused, subject: "AXEnhancedUserInterface of pid \(pid)", process: pid)
                    }
                }
            },
            setEnhancedUserInterface: { enabled, pid throws(DomainError<WindowServerReason>) in
                try run(pid, .high) { worker throws(DomainError<WindowServerReason>) -> Void in
                    switch worker.application.writeAttribute(.enhancedUserInterface, value: enabled as NSNumber) {
                    case .success, .attributeUnsupported: ()
                    case let refused: throw DomainError<WindowServerReason>(refused, subject: "AXEnhancedUserInterface of pid \(pid)", process: pid)
                    }
                }
            },
            performRaise: { id, pid throws(DomainError<WindowServerReason>) in
                try run(pid, .high) { worker throws(DomainError<WindowServerReason>) -> Void in
                    try worker.check(existing(id, of: worker).performAction(.raise), NSAccessibility.Action.raise.rawValue, window: id, call: .action)
                }
            },
            performSystemMenuAction: { action, id, pid throws(DomainError<WindowServerReason>) in
                try run(pid, .medium) { worker throws(DomainError<WindowServerReason>) -> Void in
                    let located = try existing(id, of: worker)
                    let direct: AXError =
                        switch action {
                        case .enterFullScreen: located.writeAttribute(.fullScreen, value: true as NSNumber)
                        case .minimize: located.writeAttribute(.minimized, value: true as NSNumber)
                        case .close: located.press(.closeButton)
                        case .zoom: located.press(.zoomButton)
                        case .minimizeAll, .fill, .center, .leftHalf, .rightHalf, .topHalf, .bottomHalf, .topLeftQuarter, .topRightQuarter, .bottomLeftQuarter, .bottomRightQuarter,
                            .returnToPreviousSize:
                            .notImplemented
                        }
                    let status: AXError =
                        switch direct {
                        case .attributeUnsupported, .actionUnsupported, .noValue, .notImplemented: try worker.menuItem(action.rawValue, for: id).performAction(.press)
                        case let answered: answered
                        }
                    try worker.check(status, action.rawValue, window: id, call: .action)
                }
            }, workers: workers)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXUIElement {
    fileprivate func press(_ button: NSAccessibility.Attribute) -> AXError {
        let read = rawAttribute(button)
        return switch read.answer {
        case .success: read.value.flatMap(Self.decode)?.performAction(.press) ?? .noValue
        case let refused: refused
        }
    }
}
