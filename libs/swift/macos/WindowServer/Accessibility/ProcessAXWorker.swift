package import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
package import CoreGraphics
internal import Dispatch
internal import Encoding
internal import Foundation
internal import MacOSSPI
internal import OrderedCollections
package import Processes
internal import Synchronization
internal import System
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

package enum SystemWindowAction: Sendable {
    case enterFullScreen, minimize, minimizeAll, close, zoom
    case fill, center, returnToPreviousSize
    case leftHalf, rightHalf, topHalf, bottomHalf
    case topLeftQuarter, topRightQuarter, bottomLeftQuarter, bottomRightQuarter
}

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
    case failed(WindowServerError)

    init(catching operation: () throws(WindowServerError) -> Value) {
        self =
            switch Result(catching: operation) {
            case .success(let value): .success(value)
            case .failure(let error): .failed(error)
            }
    }

    package func get() throws(WindowServerError) -> Value {
        switch self {
        case .success(let value): value
        case .unresponsive, .circuitOpen: throw WindowServerError(.unresponsive)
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
    package let workerLanes: Int
    package let factsCapacity: Int

    package static let `default` = Self()

    // --- [INITIALIZATION]

    package init(
        messagingTimeout: Duration = .seconds(1), unresponsiveStallThreshold: Duration = .seconds(1), circuitBreakerFailureThreshold: Int = 3, circuitBreakerCooldown: Duration = .seconds(5),
        droppedAttributeRetryCap: Int = 3, observerDetachTimeout: Duration = .seconds(1), windowCacheCapacity: Int = 256, menuSearchMaxDepth: Int = 4,
        workerLanes: Int = min(max(4, ProcessInfo.processInfo.activeProcessorCount), 8), factsCapacity: Int = 16_384
    ) {
        (self.messagingTimeout, self.unresponsiveStallThreshold, self.circuitBreakerCooldown, self.observerDetachTimeout) = (
            messagingTimeout, unresponsiveStallThreshold, circuitBreakerCooldown, observerDetachTimeout
        )
        (self.circuitBreakerFailureThreshold, self.droppedAttributeRetryCap, self.windowCacheCapacity, self.menuSearchMaxDepth) = (
            max(1, circuitBreakerFailureThreshold), max(0, droppedAttributeRetryCap), max(1, windowCacheCapacity), max(1, menuSearchMaxDepth)
        )
        (self.workerLanes, self.factsCapacity) = (max(1, workerLanes), max(0, factsCapacity))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package final class ProcessAXWorker: Sendable {
    // --- [TYPES]

    private enum Circuit: Sendable {
        case closed(failures: Int)
        case open(until: ContinuousClock.Instant)

        func tripped(_ threshold: Int, until deadline: ContinuousClock.Instant) -> Self {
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
        var facts: OrderedDictionary<AXUIElement, AXElementFacts> = [:]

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

        mutating func learn(_ element: AXUIElement, _ learned: AXElementFacts?, capacity: Int) {
            facts[element] = learned
            facts.removeFirst(max(0, facts.count - capacity))
        }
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
    private let currentInstant: @Sendable () -> ContinuousClock.Instant
    private let stall: @Sendable () -> Duration?
    private let startObserver:
        (
            @Sendable (pid_t, [NSAccessibility.Notification], @escaping @Sendable ((notification: NSAccessibility.Notification, window: CGWindowID?)) -> Void) throws(WindowServerError) ->
                @Sendable () -> Void
        )?
    private let windows: AXWindowIdentityCache
    private let state: Mutex<State>

    private var cancellation: WindowServerError { WindowServerError(.cancelled) }

    // --- [INITIALIZATION]

    package init(
        pid: pid_t, connectionID: Int32, policy: AXWorkerPolicy = .default,
        responsivenessProbe: @escaping @Sendable (pid_t, Int32) -> Duration? = { pid, connection in
            ProcessSerial.of(pid).flatMap { serial in
                switch Result(catching: { () throws(WindowServerError) in try serial.pendingEventAge(connectionID: connection) }) {
                case .success(let age): age
                case .failure: nil
                }
            }
        },
        startObserver: (
            @Sendable (pid_t, [NSAccessibility.Notification], @escaping @Sendable ((notification: NSAccessibility.Notification, window: CGWindowID?)) -> Void) throws(WindowServerError) ->
                @Sendable () -> Void
        )? = nil, currentInstant: @escaping @Sendable () -> ContinuousClock.Instant = { .now }, route: AXWorkerRoute? = nil, identity: ProcessInstance? = nil
    ) {
        (self.pid, self.policy, self.identity, self.currentInstant, self.startObserver) = (pid, policy, identity, currentInstant, startObserver)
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
        default: ()
        }
        ended?.jobs.forEach { job in job.cancel() }
        ended?.observers.values.forEach { finish in finish() }
        windows.invalidate()
    }

    // --- [SCHEDULING]

    package func perform<Value: Sendable>(priority: AXCallPriority = .medium, operation: @escaping @Sendable () throws(WindowServerError) -> Value) async -> AXCallOutcome<Value> {
        switch state.withLock({ $0.live?.lane }) {
        case .main: await MainActor.run { self.execute(operation) }
        case .caller: execute(operation)
        case nil: .failed(cancellation)
        case .idle, .starting, .running: await perform(operation, priority: priority)
        }
    }

    package func performSync<Value: Sendable>(priority: AXCallPriority = .medium, operation: @escaping @Sendable () throws(WindowServerError) -> Value) -> AXCallOutcome<Value> {
        switch state.withLock({ $0.live?.lane }) {
        case .main: CFRunLoopGetMain().run { self.execute(operation) }
        case .caller: execute(operation)
        case nil: .failed(cancellation)
        case .running(let thread, _) where CFRunLoopGetCurrent() === thread.runLoop: AXCallOutcome(catching: operation)
        case _ where Task.isCancelled: .failed(cancellation)
        case .idle, .starting, .running: BlockingSlot<AXCallOutcome<Value>>.wait { deliver in self.submit(operation, priority: priority, id: UUID(), deliver: deliver) }
        }
    }

    private func perform<Value: Sendable>(_ operation: @escaping @Sendable () throws(WindowServerError) -> Value, priority: AXCallPriority) async -> AXCallOutcome<Value> {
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
        await perform(priority: priority) { () throws(WindowServerError) in try self.attributes(requested, of: element) }
    }

    package func readElementSync(of element: AXUIElement) -> AXCallOutcome<(element: AccessibilityElement, handles: [AXUIElement])> {
        performSync { () throws(WindowServerError) in
            let target = self.timed(element)
            var handles = [target]
            let intern = { (ref: AXUIElement) in
                handles.append(ref)
                return AccessibilityElement.ID(rawValue: handles.count - 1)
            }
            let known = self.state.withLock { held in held.live?.facts[element] }
            let (answer, read, learned) = target.element(
                0, known: known, reading: { requested, advertised in self.batch(requested, of: target, advertised: advertised, interning: intern) }, interning: intern)
            self.state.withLock { held in held.live?.learn(element, learned, capacity: self.policy.factsCapacity) }
            switch answer {
            case .success: return (read, handles)
            case let refused: throw WindowServerError(refused, process: self.pid)
            }
        }
    }

    package func forget(_ elements: some Sequence<AXUIElement>) { state.withLock { held in elements.forEach { element in held.live?.facts[element] = nil } } }

    package func access<Value: Sendable>(_ element: AXUIElement, _ operation: @escaping @Sendable (AXUIElement) throws(WindowServerError) -> Value) async -> AXCallOutcome<Value> {
        await perform { () throws(WindowServerError) in try operation(self.timed(element)) }
    }

    package func notifications(for events: [NSAccessibility.Notification]) async throws(WindowServerError) -> AsyncStream<(notification: NSAccessibility.Notification, window: CGWindowID?)> {
        let (stream, continuation) = AsyncStream.makeStream(of: (notification: NSAccessibility.Notification, window: CGWindowID?).self)
        let id = UUID()
        continuation.onTermination = { [weak self] _ in self?.state.withLock { held in held.live?.observers.removeValue(forKey: id) }?() }
        try await perform { [self] () throws(WindowServerError) in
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
                        switch (notification, known) {
                        case (.windowCreated, let windowID?): windows?.store(element, for: windowID)
                        default: ()
                        }
                        continuation.yield((notification, known))
                    }.register(events)
                }
            let finish: @Sendable () -> Void = {
                stop()
                continuation.finish()
            }
            state.withLock { held in held.observe(id, until: finish) }?()
        }.get()
        return stream
    }

    private func submit<Value: Sendable>(
        _ operation: @escaping @Sendable () throws(WindowServerError) -> Value, priority: AXCallPriority, id: UUID, cancelled: @escaping @Sendable () -> Bool = { false },
        deliver: @escaping @Sendable (AXCallOutcome<Value>) -> Void
    ) {
        let cancel: @Sendable () -> Void = { deliver(.failed(self.cancellation)) }
        let run: @Sendable () -> Void = { deliver(cancelled() ? .failed(self.cancellation) : self.execute(operation)) }
        let job = Job(id: id, priority: priority, run: run, cancel: cancel)
        switch state.withLock({ held in cancelled() ? .cancelled : held.live?.admit(job) ?? .cancelled }) {
        case .start: DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.startLane() }
        case .drain(let thread): schedule(on: thread)
        case .queued: ()
        case .cancelled: cancel()
        }
    }

    private func startLane() {
        switch state.withLock({ $0.live?.lane }) {
        case .starting:
            let thread = RunLoopPool.accessibilityWorker(for: pid, lanes: policy.workerLanes)
            let ready = state.withLock { held -> Int? in
                held.live?.lane = .running(thread, owned: false)
                return held.live?.jobs.count
            }
            switch ready {
            case let count?: (0..<count).forEach { _ in schedule(on: thread) }
            case nil: ()
            }
        default: ()
        }
    }

    private func schedule(on thread: DedicatedRunLoopThread) { thread.runLoop.perform { [weak self] in self?.state.withLock { held in held.live?.next() }?() } }

    // --- [EXECUTION]

    private func execute<Value: Sendable>(_ operation: () throws(WindowServerError) -> Value) -> AXCallOutcome<Value> {
        let now = currentInstant()
        let (running, circuit) = state.withLock { held in (held.live != nil, held.circuit) }
        let refusals: [() -> AXCallOutcome<Value>?] = [
            { [self] in Task.isCancelled || !running ? .failed(cancellation) : nil },
            { [self] in identity.flatMap { expected -> AXCallOutcome<Value>? in expected.hasExited ? .failed(WindowServerError(.noSuchProcess)) : nil } },
            {
                switch circuit {
                case .open(let until) where now < until: .circuitOpen(retryAfter: now.duration(to: until))
                case .open, .closed: nil
                }
            }, { [self] in stall().flatMap { age -> AXCallOutcome<Value>? in age >= policy.unresponsiveStallThreshold ? .unresponsive(stall: age) : nil } }
        ]
        let outcome = refusals.lazy.compactMap { refusal in refusal() }.first ?? AXCallOutcome(catching: operation)
        let deadline = currentInstant().advanced(by: policy.circuitBreakerCooldown)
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

    package func bounded(_ element: AXUIElement, within allowance: Duration) -> AXError { AXUIElementSetMessagingTimeout(element, Float(min(allowance, policy.messagingTimeout) / .seconds(1))) }

    fileprivate func attributes(
        _ requested: [NSAccessibility.Attribute], of element: AXUIElement
    ) throws(WindowServerError) -> (values: [NSAccessibility.Attribute: AttributeValue], dropped: [NSAccessibility.Attribute]) {
        let batch = batch(requested, of: timed(element), advertised: nil, interning: { _ in nil })
        switch batch.answer {
        case .success:
            let dropped = batch.slots.filter(\.observation.isUnanswered).map(\.attribute)
            let unanswered = Set(dropped)
            return (batch.values.filter { attribute, _ in !unanswered.contains(attribute) }, dropped)
        case let refused: throw WindowServerError(refused, process: pid)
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
                switch (recovered ?? slot.observation).isUnanswered ? nil : slot.attribute {
                case let attribute?: state.withLock { held in held.live?.retries[attribute] = nil }
                case nil: ()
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
            case (.success, let value?)?: return AttributeValue.observe(value, interning: intern)
            case (.success, nil)?: return .unanswered
            case (let refused, _)?: return .refused(refused)
            case nil: return nil
            }
        }.first { observation in !observation.isUnanswered }
    }

    fileprivate func window(_ id: CGWindowID) throws(WindowServerError) -> AXUIElement? {
        switch windows.element(for: id) {
        case let cached?: cached
        case nil:
            switch application.elements(.windows) {
            case (.success, let listed):
                (listed ?? []).first { element in element.drawingWindowID == id }.map { (element: AXUIElement) -> AXUIElement in
                    windows.store(element, for: id)
                    return element
                }
            case (let refused, _): throw WindowServerError(refused, process: pid)
            }
        }
    }

    fileprivate func menuItem(_ selector: Selector) throws(WindowServerError) -> AXUIElement {
        let identifier = NSStringFromSelector(selector)
        let bar = application.rawAttribute(.menuBar).value.flatMap(AXUIElement.decode)
        let item = bar.flatMap { (bar: AXUIElement) -> AXUIElement? in
            let levels = sequence(first: (frontier: [bar], seen: Set([bar]))) { level in
                let next = level.frontier.flatMap { parent in parent.elements(.children).elements ?? [] }.filter { child in !level.seen.contains(child) }
                return next.isEmpty ? nil : (frontier: next, seen: level.seen.union(next))
            }
            return levels.prefix(policy.menuSearchMaxDepth + 1).lazy.flatMap(\.frontier).first { candidate in candidate.value(.identifier).value?.text == identifier }
        }
        return switch item {
        case let item?: item
        case nil: throw .init(.absent)
        }
    }

    fileprivate func failure(_ status: AXError, window: CGWindowID, call: AccessibilityCall = .read) -> WindowServerError {
        switch status {
        case .invalidUIElement: windows.remove(window)
        default: ()
        }
        return WindowServerError(status, process: pid, call: call)
    }

    fileprivate func check(_ status: AXError, window: CGWindowID, call: AccessibilityCall = .read) throws(WindowServerError) {
        switch status {
        case .success: ()
        case let failed: throw failure(failed, window: window, call: call)
        }
    }
}

package final class ProcessAXWorkerPool: Sendable {
    // --- [STATE]

    private let connectionID: Int32
    private let policy: AXWorkerPolicy
    private struct Worker: Sendable {
        let worker: ProcessAXWorker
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

    package func worker(for pid: pid_t) throws(WindowServerError) -> ProcessAXWorker {
        let (held, retired) = try workers.withLock { table throws(WindowServerError) -> (Worker, [Worker]) in
            switch (table != nil, table?.first { instance, _ in instance.pid == pid }?.value) {
            case (false, _): throw .init(.cancelled)
            case (_, let held?): return (held, [])
            case (true, nil):
                let identity = try WindowServerError.catching(as: { _ in .noSuchProcess }, { try ProcessInstance(of: pid) })
                let retired = table?.filter { instance, _ in instance.hasExited } ?? [:]
                let held = Worker(worker: ProcessAXWorker(pid: pid, connectionID: connectionID, policy: policy, identity: identity), watch: watch(identity))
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

    package let frame: @Sendable (CGWindowID, pid_t) throws(WindowServerError) -> CGRect?
    package let role: @Sendable (CGWindowID, pid_t) throws(WindowServerError) -> NSAccessibility.Role?
    package let isSettable: @Sendable (NSAccessibility.Attribute, CGWindowID, pid_t) throws(WindowServerError) -> Bool
    package let writeFrameAttribute: @Sendable (NSAccessibility.Attribute, AttributeValue.Scalar, CGWindowID, pid_t) throws(WindowServerError) -> Void
    package let enhancedUserInterface: @Sendable (pid_t) throws(WindowServerError) -> Bool
    package let setEnhancedUserInterface: @Sendable (Bool, pid_t) throws(WindowServerError) -> Void
    package let performRaise: @Sendable (CGWindowID, pid_t) throws(WindowServerError) -> Void
    package let performSystemMenuAction: @Sendable (SystemWindowAction, CGWindowID, pid_t) throws(WindowServerError) -> Void
    var workers: (@Sendable (pid_t) throws(WindowServerError) -> ProcessAXWorker)?

    // --- [FACTORIES]

    package static func live(in pool: ProcessAXWorkerPool) -> Self { hosted(by: pool.worker(for:), target: nil) }

    package static func targeted(_ element: AXUIElement, windowID: CGWindowID, pid: pid_t, connectionID: Int32) -> Self {
        let worker: ProcessAXWorker? =
            switch Result(catching: { () throws(Errno) in try ProcessInstance(of: pid) }) {
            case .success(let identity): ProcessAXWorker(pid: pid, connectionID: connectionID, identity: identity)
            case .failure: nil
            }
        return hosted(
            by: { requested throws(WindowServerError) in
                switch (worker, requested) {
                case (let worker?, pid): worker
                case (.some, _), (nil, _): throw WindowServerError(.noSuchProcess)
                }
            }, target: (element, windowID))
    }

    // --- [EXECUTION]

    package func perform<Value: Sendable>(pid: pid_t, priority: AXCallPriority = .high, operation: @escaping @Sendable () throws(WindowServerError) -> Value) async throws(WindowServerError) -> Value {
        switch workers {
        case let workers?: try await workers(pid).perform(priority: priority, operation: operation).get()
        case nil: try operation()
        }
    }

    private static func hosted(by workers: @escaping @Sendable (pid_t) throws(WindowServerError) -> ProcessAXWorker, target: (element: AXUIElement, id: CGWindowID)?) -> Self {
        @Sendable func run<Value: Sendable>(
            _ pid: pid_t, _ priority: AXCallPriority, _ body: @escaping @Sendable (ProcessAXWorker) throws(WindowServerError) -> Value
        ) throws(WindowServerError) -> Value {
            let worker = try workers(pid)
            return try worker.performSync(priority: priority) { () throws(WindowServerError) -> Value in try body(worker) }.get()
        }
        @Sendable func window(_ id: CGWindowID, of worker: ProcessAXWorker) throws(WindowServerError) -> AXUIElement? {
            switch target {
            case let target?: target.id == id ? worker.timed(target.element) : nil
            case nil: try worker.window(id).map(worker.timed)
            }
        }
        @Sendable func existing(_ id: CGWindowID, of worker: ProcessAXWorker) throws(WindowServerError) -> AXUIElement {
            switch try window(id, of: worker) {
            case let located?: located
            case nil: throw WindowServerError(.absent)
            }
        }
        return Self(
            frame: { id, pid throws(WindowServerError) in
                try run(pid, .high) { worker throws(WindowServerError) -> CGRect? in
                    try window(id, of: worker).flatMap { located throws(WindowServerError) -> CGRect? in
                        let read = try worker.attributes([.position, .size], of: located)
                        let refusal = read.values.values.lazy.compactMap(\.refused).first.flatMap { refused in AXError(rawValue: refused.rawValue) } ?? .success
                        return switch (read.dropped, refusal) {
                        case ([], .success): read.values.frame
                        case ([], let status): throw worker.failure(status, window: id)
                        case (_, _): throw WindowServerError(.unanswered)
                        }
                    }
                }
            },
            role: { id, pid throws(WindowServerError) in
                try run(pid, .medium) { worker throws(WindowServerError) -> NSAccessibility.Role? in
                    try window(id, of: worker).flatMap { located throws(WindowServerError) -> NSAccessibility.Role? in
                        let read = located.value(.role)
                        return switch read.answer {
                        case .success: read.value?.text.map(NSAccessibility.Role.init(rawValue:))
                        case .attributeUnsupported, .noValue: nil
                        case let refused: throw worker.failure(refused, window: id)
                        }
                    }
                }
            },
            isSettable: { attribute, id, pid throws(WindowServerError) in
                try run(pid, .medium) { worker throws(WindowServerError) -> Bool in
                    try window(id, of: worker).map { located throws(WindowServerError) -> Bool in
                        let read = located.isSettable(attribute)
                        return switch read.answer {
                        case .success: read.settable
                        case .attributeUnsupported, .noValue: false
                        case let refused: throw worker.failure(refused, window: id)
                        }
                    } ?? false
                }
            },
            writeFrameAttribute: { attribute, value, id, pid throws(WindowServerError) in
                try run(pid, .high) { worker throws(WindowServerError) -> Void in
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
                        case nil: throw WindowServerError(.invalidValue(value))
                        }
                    try worker.check(status, window: id)
                }
            },
            enhancedUserInterface: { pid throws(WindowServerError) in
                try run(pid, .high) { worker throws(WindowServerError) -> Bool in
                    let read = worker.application.value(.enhancedUserInterface)
                    return switch read.answer {
                    case .success, .attributeUnsupported, .noValue: read.value?.bool ?? false
                    case let refused: throw WindowServerError(refused, process: pid)
                    }
                }
            },
            setEnhancedUserInterface: { enabled, pid throws(WindowServerError) in
                try run(pid, .high) { worker throws(WindowServerError) -> Void in
                    switch worker.application.writeAttribute(.enhancedUserInterface, value: enabled as NSNumber) {
                    case .success: ()
                    case let refused: throw WindowServerError(refused, process: pid, call: .action)
                    }
                }
            },
            performRaise: { id, pid throws(WindowServerError) in
                try run(pid, .high) { worker throws(WindowServerError) -> Void in try worker.check(existing(id, of: worker).performAction(.raise), window: id, call: .action) }
            },
            performSystemMenuAction: { action, id, pid throws(WindowServerError) in
                try run(pid, .medium) { worker throws(WindowServerError) -> Void in
                    let located = try existing(id, of: worker)
                    let (direct, selector): (AXError, Selector) =
                        switch action {
                        case .enterFullScreen: (located.writeAttribute(.fullScreen, value: true as NSNumber), #selector(NSWindow.toggleFullScreen(_:)))
                        case .minimize: (located.writeAttribute(.minimized, value: true as NSNumber), #selector(NSWindow.performMiniaturize(_:)))
                        case .close: (located.press(.closeButton), #selector(NSWindow.performClose(_:)))
                        case .zoom: (located.press(.zoomButton), #selector(NSWindow.performZoom(_:)))
                        case .minimizeAll: (.notImplemented, #selector(NSApplication.miniaturizeAll(_:)))
                        case .fill: (.notImplemented, #selector(NSWindow._zoomFill(_:)))
                        case .center: (.notImplemented, #selector(NSWindow._zoomCenter(_:)))
                        case .leftHalf: (.notImplemented, #selector(NSWindow._zoomLeft(_:)))
                        case .rightHalf: (.notImplemented, #selector(NSWindow._zoomRight(_:)))
                        case .topHalf: (.notImplemented, #selector(NSWindow._zoomTop(_:)))
                        case .bottomHalf: (.notImplemented, #selector(NSWindow._zoomBottom(_:)))
                        case .topLeftQuarter: (.notImplemented, #selector(NSWindow._zoomTopLeft(_:)))
                        case .topRightQuarter: (.notImplemented, #selector(NSWindow._zoomTopRight(_:)))
                        case .bottomLeftQuarter: (.notImplemented, #selector(NSWindow._zoomBottomLeft(_:)))
                        case .bottomRightQuarter: (.notImplemented, #selector(NSWindow._zoomBottomRight(_:)))
                        case .returnToPreviousSize: (.notImplemented, #selector(NSWindow._zoomUndo(_:)))
                        }
                    let status: AXError =
                        switch direct {
                        case .attributeUnsupported, .actionUnsupported, .noValue, .notImplemented: try worker.menuItem(selector).performAction(.press)
                        case let answered: answered
                        }
                    try worker.check(status, window: id, call: .action)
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
