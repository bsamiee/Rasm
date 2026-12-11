internal import Encoding
public import Errors
public import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Darwin
internal import DequeModule
internal import Foundation
internal import PrivateSPI.SkyLightProcesses
package import Processes
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum AXCallPriority: Int, Comparable, Hashable, Sendable, CaseIterable {
    case high = 2
    case medium = 1
    case low = 0

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

package enum AXReadOutcome<Value: Sendable>: Sendable {
    case success(Value)
    case partial(Value, droppedAttributes: [NSAccessibility.Attribute])
    case unresponsive(stallSeconds: Double)
    case circuitOpen(retryAfter: Duration)
    case failed(DomainError<WindowServerReason>)

    package func value(for pid: pid_t) throws(DomainError<WindowServerReason>) -> Value {
        switch self {
            case .success(let value), .partial(let value, _): value
            case .unresponsive, .circuitOpen: throw DomainError<WindowServerReason>(subject: "pid \(pid)", reason: .unresponsive)
            case .failed(let error): throw error
        }
    }
}

public struct AXNotificationEvent: Hashable, Sendable {
    public let pid: pid_t
    public let notification: NSAccessibility.Notification
    public let windowID: CGWindowID?

    public init(pid: pid_t, notification: NSAccessibility.Notification, windowID: CGWindowID?) {
        self.pid = pid
        self.notification = notification
        self.windowID = windowID
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct AXWorkerPolicy: Equatable, Sendable {
    // --- [PROPERTIES]

    public let messagingTimeout: Float
    public let unresponsiveStallThreshold: Duration
    public let circuitBreakerFailureThreshold: Int
    public let circuitBreakerCooldown: Duration
    public let droppedAttributeRetryCap: Int
    public let observerDetachTimeout: Duration
    public let windowCacheCapacity: Int
    public let menuSearchMaxDepth: Int

    // --- [CONSTANTS]

    public static let `default` = Self()

    // --- [INITIALIZATION]

    public init(
        messagingTimeout: Float = 1.0,
        unresponsiveStallThreshold: Duration = .seconds(1),
        circuitBreakerFailureThreshold: Int = 3,
        circuitBreakerCooldown: Duration = .seconds(5),
        droppedAttributeRetryCap: Int = 3,
        observerDetachTimeout: Duration = .seconds(1),
        windowCacheCapacity: Int = 256,
        menuSearchMaxDepth: Int = 4,
    ) {
        self.messagingTimeout = messagingTimeout
        self.unresponsiveStallThreshold = unresponsiveStallThreshold
        self.circuitBreakerFailureThreshold = circuitBreakerFailureThreshold
        self.circuitBreakerCooldown = circuitBreakerCooldown
        self.droppedAttributeRetryCap = droppedAttributeRetryCap
        self.observerDetachTimeout = observerDetachTimeout
        self.windowCacheCapacity = max(1, windowCacheCapacity)
        self.menuSearchMaxDepth = max(1, menuSearchMaxDepth)
    }
}

public struct DroppedAttributeRetryBudget: Equatable, Sendable {
    // --- [PROPERTIES]

    private let cap: Int
    private var counts: [NSAccessibility.Attribute: Int] = [:]

    // --- [INITIALIZATION]

    public init(cap: Int) {
        self.cap = max(0, cap)
    }

    // --- [MUTATIONS]

    public mutating func consumeRetry(for attribute: NSAccessibility.Attribute) -> Bool {
        let current = counts[attribute, default: 0]
        guard current < cap else { return false }
        counts[attribute] = current + 1
        return true
    }

    public mutating func reset(attribute: NSAccessibility.Attribute? = nil) {
        if let attribute {
            counts.removeValue(forKey: attribute)
        } else {
            counts.removeAll(keepingCapacity: true)
        }
    }

    public func remainingRetries(for attribute: NSAccessibility.Attribute) -> Int {
        max(0, cap - counts[attribute, default: 0])
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package final class ProcessAXWorker<ClockType: Clock & Sendable>: Sendable where ClockType.Duration == Duration {
    // --- [TYPES]

    private struct QueuedJob: Sendable {
        let id: UUID
        let run: @Sendable () -> Void
        let cancel: @Sendable () -> Void
    }

    private enum Lane: Sendable {
        case immediate
        case idle
        case starting
        case running(CFRunLoop)
        case stopped
    }

    private enum Enqueue: Sendable {
        case start
        case drain(CFRunLoop)
        case queued
        case rejected
    }

    private struct WorkerState: Sendable {
        var lane: Lane
        var queues: [AXCallPriority: Deque<QueuedJob>] = [:]
        var observerStops: [UUID: @Sendable () -> Void] = [:]
        var consecutiveFailures = 0
        var openUntil: ClockType.Instant?
        var retryBudget: DroppedAttributeRetryBudget
    }

    private final class SyncOutcomeLatch<Value: Sendable>: Sendable {
        private let condition = NSCondition()
        private let result = Mutex<AXReadOutcome<Value>?>(nil)

        func deliver(_ outcome: AXReadOutcome<Value>) {
            condition.lock()
            result.withLock { slot in slot = outcome }
            condition.signal()
            condition.unlock()
        }

        func wait() -> AXReadOutcome<Value> {
            condition.lock()
            defer { condition.unlock() }
            while true {
                if let outcome = result.withLock({ $0 }) { return outcome }
                condition.wait()
            }
        }
    }

    // --- [LIVE_WITNESSES]

    package static var skyLightResponsivenessProbe: @Sendable (pid_t, Int32) -> Double? {
        { pid, connectionID in
            var psn: UInt64 = 0
            guard unsafe rasm_sls_pid_psn_get(pid, &psn) else { return nil }
            var seconds: Double = 0
            var flags: UInt32 = 0
            let status = unsafe rasm_sls_app_unresponsive_status_get(connectionID, psn, &seconds, &flags)
            guard status == 0, seconds.isFinite,
                SLSApplicationResponsiveness(rawValue: flags).contains(.unresponsive)
            else { return nil }
            return max(0, seconds)
        }
    }

    package static func liveObserver(
        runLoop: CFRunLoop,
        detachTimeout: Duration = AXWorkerPolicy.default.observerDetachTimeout,
    )
        -> @Sendable (
            pid_t,
            [NSAccessibility.Notification],
            @escaping @Sendable (AXNotificationEvent) -> Void,
        ) throws(DomainError<WindowServerReason>) -> @Sendable () -> Void
    {
        { pid, notifications, handler throws(DomainError<WindowServerReason>) in
            let session = try AXObserverSession(
                pid: pid,
                runLoop: runLoop,
                detachTimeout: detachTimeout,
                handler: { element, notification, _ in
                    handler(AXNotificationEvent(pid: pid, notification: notification, windowID: element.drawingWindowID))
                },
            )
            return try session.register(notifications, for: AXUIElementCreateApplication(pid))
        }
    }

    // --- [PROPERTIES]

    package let pid: pid_t
    package let policy: AXWorkerPolicy
    private let connectionID: Int32
    fileprivate let identity: ProcessInstance?
    private let responsivenessProbe: @Sendable (pid_t, Int32) -> Double?
    private let customObserverStarter:
        (
            @Sendable (
                pid_t,
                [NSAccessibility.Notification],
                @escaping @Sendable (AXNotificationEvent) -> Void,
            ) throws(DomainError<WindowServerReason>) -> @Sendable () -> Void
        )?
    private let clock: ClockType
    private let state: Mutex<WorkerState>
    fileprivate let windows: AXWindowIdentityCache

    private var cancellation: DomainError<WindowServerReason> {
        DomainError<WindowServerReason>(subject: "AXWorker(\(pid))", reason: .cancelled)
    }

    // --- [INITIALIZATION]

    package init(
        pid: pid_t,
        connectionID: Int32,
        policy: AXWorkerPolicy = .default,
        responsivenessProbe: @escaping @Sendable (pid_t, Int32) -> Double? = ProcessAXWorker.skyLightResponsivenessProbe,
        startObserver:
            (
                @Sendable (
                    pid_t,
                    [NSAccessibility.Notification],
                    @escaping @Sendable (AXNotificationEvent) -> Void,
                ) throws(DomainError<WindowServerReason>) -> @Sendable () -> Void
            )? = nil,
        clock: ClockType = ContinuousClock(),
        spawnDedicatedThread: Bool = true,
        identity: ProcessInstance? = nil,
    ) {
        self.pid = pid
        self.connectionID = connectionID
        self.policy = policy
        self.identity = identity
        self.responsivenessProbe = responsivenessProbe
        customObserverStarter = startObserver
        self.clock = clock
        state = Mutex(
            WorkerState(
                lane: spawnDedicatedThread && pid != getpid() ? .idle : .immediate,
                retryBudget: DroppedAttributeRetryBudget(cap: policy.droppedAttributeRetryCap),
            )
        )
        windows = AXWindowIdentityCache(pid: pid, policy: policy)
    }

    deinit {
        shutdown()
    }

    // --- [LIFECYCLE]

    package func shutdown() {
        let (runLoop, cancelledJobs, stopObservers) = state.withLock { current -> (CFRunLoop?, [QueuedJob], [@Sendable () -> Void]) in
            let loop: CFRunLoop? =
                switch current.lane {
                    case .running(let runLoop): runLoop
                    case .idle, .starting, .immediate, .stopped: nil
                }
            current.lane = .stopped
            let pending = current.queues.values.flatMap(Array.init)
            current.queues.removeAll()
            let observers = Array(current.observerStops.values)
            current.observerStops.removeAll()
            return (loop, pending, observers)
        }
        cancelledJobs.forEach { job in job.cancel() }
        stopObservers.forEach { stop in stop() }
        windows.invalidate()
        if let runLoop {
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
                CFRunLoopStop(runLoop)
            }
            CFRunLoopWakeUp(runLoop)
        }
    }

    // --- [SCHEDULING]

    package func perform<Value: Sendable>(
        priority: AXCallPriority = .medium,
        operation: @escaping @Sendable () throws(DomainError<WindowServerReason>) -> Value,
    ) async -> AXReadOutcome<Value> {
        guard !Task.isCancelled else { return .failed(cancellation) }
        if pid == getpid() {
            return await MainActor.run { self.execute(operation) }
        }
        if case .immediate = state.withLock(\.lane) {
            return execute(operation)
        }
        let id = UUID()
        let failure: AXReadOutcome<Value> = .failed(cancellation)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.enqueue(
                    priority: priority,
                    job: QueuedJob(
                        id: id,
                        run: { continuation.resume(returning: self.execute(operation)) },
                        cancel: { continuation.resume(returning: failure) },
                    ),
                )
            }
        } onCancel: {
            self.cancel(id, priority: priority)
        }
    }

    package func performSync<Value: Sendable>(
        priority: AXCallPriority = .medium,
        operation: @escaping @Sendable () throws(DomainError<WindowServerReason>) -> Value,
    ) -> AXReadOutcome<Value> {
        guard !Task.isCancelled else { return .failed(cancellation) }
        if pid == getpid() {
            guard !Thread.isMainThread else { return execute(operation) }
            let latch = SyncOutcomeLatch<Value>()
            let runLoop: CFRunLoop = CFRunLoopGetMain()
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
                latch.deliver(self.execute(operation))
            }
            CFRunLoopWakeUp(runLoop)
            return latch.wait()
        }
        switch state.withLock(\.lane) {
            case .immediate:
                return execute(operation)
            case .running(let loop) where CFRunLoopGetCurrent() === loop:
                return switch Result(catching: operation) {
                    case .success(let value): .success(value)
                    case .failure(let error): .failed(error)
                }
            case .idle, .starting, .running, .stopped:
                let latch = SyncOutcomeLatch<Value>()
                let failure: AXReadOutcome<Value> = .failed(cancellation)
                enqueue(
                    priority: priority,
                    job: QueuedJob(
                        id: UUID(),
                        run: { latch.deliver(self.execute(operation)) },
                        cancel: { latch.deliver(failure) },
                    ),
                )
                return latch.wait()
        }
    }

    private func enqueue(priority: AXCallPriority, job: QueuedJob) {
        let effect = state.withLock { current -> Enqueue in
            guard !Task.isCancelled else { return .rejected }
            switch current.lane {
                case .stopped, .immediate:
                    return .rejected
                case .idle:
                    current.queues[priority, default: []].append(job)
                    current.lane = .starting
                    return .start
                case .starting:
                    current.queues[priority, default: []].append(job)
                    return .queued
                case .running(let loop):
                    current.queues[priority, default: []].append(job)
                    return .drain(loop)
            }
        }
        switch effect {
            case .rejected:
                job.cancel()
            case .queued:
                break
            case .drain(let loop):
                scheduleDrain(on: loop)
            case .start:
                let thread = Thread { [weak self] in
                    guard let loop = CFRunLoopGetCurrent() else { self?.shutdown(); return }
                    var context = unsafe CFRunLoopSourceContext()
                    guard let source = unsafe CFRunLoopSourceCreate(nil, 0, &context) else { self?.shutdown(); return }
                    let keepAlive = RunLoopSource(source: source, runLoop: loop)
                    guard self?.publish(loop) == true else { return }
                    withExtendedLifetime(keepAlive) { CFRunLoopRun() }
                    self?.shutdown()
                }
                thread.name = "rasm.ax.worker.\(pid)"
                thread.qualityOfService = .userInitiated
                thread.start()
        }
    }

    private func publish(_ runLoop: CFRunLoop) -> Bool {
        let count = state.withLock { current -> Int? in
            guard case .starting = current.lane else { return nil }
            current.lane = .running(runLoop)
            let total: Int = current.queues.values.reduce(0) { sum, queue in sum + queue.count }
            return total
        }
        guard let count else { return false }
        (0..<count).forEach { _ in scheduleDrain(on: runLoop) }
        return true
    }

    private func cancel(_ id: UUID, priority: AXCallPriority) {
        let job = state.withLock { current -> QueuedJob? in
            guard let index = current.queues[priority]?.firstIndex(where: { job in job.id == id }) else { return nil }
            return current.queues[priority]?.remove(at: index)
        }
        job?.cancel()
    }

    private func scheduleDrain(on runLoop: CFRunLoop) {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [weak self] in
            let job = self?.state.withLock { current -> QueuedJob? in
                guard case .running = current.lane,
                    let priority = AXCallPriority.allCases.first(where: { !(current.queues[$0]?.isEmpty ?? true) })
                else { return nil }
                return current.queues[priority]?.popFirst()
            }
            job?.run()
        }
        CFRunLoopWakeUp(runLoop)
    }

    // --- [EXECUTION]

    private func execute<Value: Sendable>(_ operation: @Sendable () throws(DomainError<WindowServerReason>) -> Value) -> AXReadOutcome<Value> {
        guard !Task.isCancelled else { return .failed(cancellation) }
        if case .stopped = state.withLock(\.lane) { return .failed(cancellation) }
        if let identity, (try? ProcessInstance(of: pid)) != identity {
            return .failed(DomainError<WindowServerReason>(subject: "pid \(pid)", reason: .noSuchProcess))
        }
        let now = clock.now
        let remaining = state.withLock { current -> Duration? in
            guard let deadline = current.openUntil else { return nil }
            guard now >= deadline else { return now.duration(to: deadline) }
            current.openUntil = nil
            current.consecutiveFailures = 0
            return nil
        }
        if let remaining { return .circuitOpen(retryAfter: remaining) }
        let outcome: AXReadOutcome<Value> =
            if pid != getpid(),
                let seconds = responsivenessProbe(pid, connectionID),
                seconds.isFinite, Duration.seconds(seconds) >= policy.unresponsiveStallThreshold
            {
                .unresponsive(stallSeconds: seconds)
            } else {
                switch Result(catching: operation) {
                    case .success(let value): .success(value)
                    case .failure(let error): .failed(error)
                }
            }
        let deadline = clock.now.advanced(by: policy.circuitBreakerCooldown)
        state.withLock { current in
            switch outcome {
                case .success, .partial:
                    current.consecutiveFailures = 0
                    current.openUntil = nil
                case .unresponsive:
                    current.consecutiveFailures += 1
                case .failed(let error) where [.unresponsive, .unanswered, .unansweredMayHaveRun].contains(error.reason):
                    current.consecutiveFailures += 1
                case .failed, .circuitOpen:
                    return
            }
            if current.consecutiveFailures >= policy.circuitBreakerFailureThreshold, current.consecutiveFailures > 0 {
                current.openUntil = deadline
            }
        }
        return outcome
    }

    package func readAttributes(
        of element: AXUIElement,
        attributes: [NSAccessibility.Attribute],
        priority: AXCallPriority = .medium,
    ) async -> AXReadOutcome<[NSAccessibility.Attribute: AttributeValue]> {
        let result = await perform(priority: priority) { () throws(DomainError<WindowServerReason>) -> ([NSAccessibility.Attribute: AttributeValue], [NSAccessibility.Attribute]) in
            try self.readAttributesOnWorker(of: element, attributes: attributes)
        }
        return switch result {
            case .success(let (values, dropped)), .partial(let (values, dropped), _):
                dropped.isEmpty ? .success(values) : .partial(values, droppedAttributes: dropped)
            case .unresponsive(let seconds): .unresponsive(stallSeconds: seconds)
            case .circuitOpen(let retry): .circuitOpen(retryAfter: retry)
            case .failed(let error): .failed(error)
        }
    }

    fileprivate func readAttributesOnWorker(
        of element: AXUIElement,
        attributes: [NSAccessibility.Attribute],
    ) throws(DomainError<WindowServerReason>) -> (values: [NSAccessibility.Attribute: AttributeValue], dropped: [NSAccessibility.Attribute]) {
        _ = element.setMessagingTimeout(policy.messagingTimeout)
        let read = element.attributes(attributes)
        guard read.answer == .success else {
            throw DomainError<WindowServerReason>(read.answer, subject: attributes.map(\.rawValue).joined(separator: ","))
        }
        let failed = attributes.filter { attribute in
            read.values[attribute]?.refused?.rawValue == AXError.cannotComplete.rawValue
        }
        let retried = failed.map { attribute -> (NSAccessibility.Attribute, AttributeValue?) in
            let retry = sequence(state: ()) { _ in
                self.consumeRetryBudget(for: attribute) ? element.value(attribute) : nil
            }.first { read in read.answer != .cannotComplete }
            guard let retry else { return (attribute, read.values[attribute]) }
            resetRetryBudget(for: attribute)
            let value: AttributeValue? =
                switch retry.answer {
                    case .success: retry.value
                    case .attributeUnsupported, .noValue: nil
                    default: .refused(error: .init(rawValue: retry.answer.rawValue))
                }
            return (attribute, value)
        }
        let unresolved = retried.filter { _, value in value?.refused?.rawValue == AXError.cannotComplete.rawValue }.map(\.0)
        let values = read.values.filter { attribute, _ in !failed.contains(attribute) }
            .merging(retried.compactMap { attribute, value in value.map { (attribute, $0) } }) { _, retry in retry }
        attributes.filter { !failed.contains($0) }.forEach { self.resetRetryBudget(for: $0) }
        return (values.filter { attribute, _ in !unresolved.contains(attribute) }, unresolved)
    }

    package func consumeRetryBudget(for attribute: NSAccessibility.Attribute) -> Bool {
        state.withLock { current in current.retryBudget.consumeRetry(for: attribute) }
    }

    package func resetRetryBudget(for attribute: NSAccessibility.Attribute? = nil) {
        state.withLock { current in current.retryBudget.reset(attribute: attribute) }
    }

    // --- [OBSERVATION]

    package func makeObserverSession(
        handler: @escaping @Sendable (AXUIElement, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void
    ) throws(DomainError<WindowServerReason>) -> AXObserverSession {
        if case .stopped = state.withLock(\.lane) { throw cancellation }
        return try AXObserverSession(pid: pid, detachTimeout: policy.observerDetachTimeout, handler: handler)
    }

    package func notifications(for events: [NSAccessibility.Notification]) -> AsyncStream<AXNotificationEvent> {
        AsyncStream { continuation in
            let id = UUID()
            let task = Task {
                let started = await self.perform { () throws(DomainError<WindowServerReason>) -> @Sendable () -> Void in
                    if let customObserverStarter = self.customObserverStarter {
                        return try customObserverStarter(self.pid, events) { continuation.yield($0) }
                    }
                    let session = try self.makeObserverSession { [windows = self.windows, pid = self.pid] element, notification, _ in
                        let id: CGWindowID? =
                            if notification == .uiElementDestroyed {
                                windows.remove(element)
                            } else {
                                windows.id(of: element) ?? element.drawingWindowID
                            }
                        if notification == .windowCreated, let id { windows.store(element, for: id) }
                        continuation.yield(AXNotificationEvent(pid: pid, notification: notification, windowID: id))
                    }
                    return try session.register(events, for: AXUIElementCreateApplication(self.pid))
                }
                guard case .success(let stop) = started else { continuation.finish(); return }
                let stopAndFinish: @Sendable () -> Void = {
                    stop()
                    continuation.finish()
                }
                let installed = self.state.withLock { current in
                    guard !Task.isCancelled else { return false }
                    guard case .stopped = current.lane else {
                        current.observerStops[id] = stopAndFinish
                        return true
                    }
                    return false
                }
                if !installed { stopAndFinish() }
            }
            continuation.onTermination = { @Sendable [weak self] _ in
                task.cancel()
                let stop = self?.state.withLock { current in current.observerStops.removeValue(forKey: id) }
                stop?()
            }
        }
    }
}

package final class ProcessAXWorkerPool: Sendable {
    // --- [STATE]

    private struct PooledWorker: Sendable {
        let identity: ProcessInstance
        let worker: ProcessAXWorker<ContinuousClock>
        let exitWatch: Task<Void, Never>
    }

    private let connectionID: Int32
    private let policy: AXWorkerPolicy
    private let workers = Mutex<[pid_t: PooledWorker]>([:])

    // --- [INITIALIZATION]

    package init(connectionID: Int32, policy: AXWorkerPolicy = .default) {
        self.connectionID = connectionID
        self.policy = policy
    }

    deinit {
        shutdownAll()
    }

    // --- [OPERATIONS]

    package func worker(for pid: pid_t) throws(DomainError<WindowServerReason>) -> ProcessAXWorker<ContinuousClock> {
        let (worker, obsolete) = workers.withLock { table -> (ProcessAXWorker<ContinuousClock>?, [PooledWorker]) in
            guard let identity = try? ProcessInstance(of: pid) else {
                return (nil, table.removeValue(forKey: pid).map { [$0] } ?? [])
            }
            if let existing = table[pid], existing.identity == identity {
                return (existing.worker, [])
            }
            let replacedIdentity = table[pid]?.identity
            let stale = table.values.filter { pooled in pooled.identity == replacedIdentity || pooled.identity.hasExited }
            stale.forEach { pooled in table.removeValue(forKey: pooled.identity.pid) }
            let created = ProcessAXWorker<ContinuousClock>(pid: pid, connectionID: connectionID, policy: policy, identity: identity)
            let exitWatch = Task { [weak self] in
                for await outcome in identity.exits() {
                    guard !Task.isCancelled else { break }
                    let exited =
                        switch outcome {
                            case .success: true
                            case .failure: identity.hasExited
                        }
                    guard exited else { continue }
                    let removed = self?.workers.withLock { current -> PooledWorker? in
                        guard current[pid]?.identity == identity else { return nil }
                        return current.removeValue(forKey: pid)
                    }
                    removed?.worker.shutdown()
                    break
                }
            }
            table[pid] = PooledWorker(identity: identity, worker: created, exitWatch: exitWatch)
            return (created, stale)
        }
        for pooled in obsolete {
            pooled.exitWatch.cancel()
            pooled.worker.shutdown()
        }
        guard let worker else { throw DomainError<WindowServerReason>(subject: "pid \(pid)", reason: .noSuchProcess) }
        return worker
    }

    package func shutdownAll() {
        let removed = workers.withLock { table in
            let all = Array(table.values)
            table.removeAll()
            return all
        }
        for pooled in removed {
            pooled.exitWatch.cancel()
            pooled.worker.shutdown()
        }
    }
}

package struct AXWindowAccess: Sendable {
    // --- [STATE]

    private struct Injection: Sendable {
        let frame: @Sendable (CGWindowID, pid_t) throws(DomainError<WindowServerReason>) -> CGRect?
        let role: @Sendable (CGWindowID, pid_t) throws(DomainError<WindowServerReason>) -> NSAccessibility.Role?
        let isSettable: @Sendable (NSAccessibility.Attribute, CGWindowID, pid_t) throws(DomainError<WindowServerReason>) -> Bool
        let writeFrameAttribute: @Sendable (NSAccessibility.Attribute, AttributeValue.Scalar, CGWindowID, pid_t) throws(DomainError<WindowServerReason>) -> Void
        let enhancedUserInterface: @Sendable (pid_t) throws(DomainError<WindowServerReason>) -> Bool
        let setEnhancedUserInterface: @Sendable (Bool, pid_t) throws(DomainError<WindowServerReason>) -> Void
        let performRaise: @Sendable (CGWindowID, pid_t) throws(DomainError<WindowServerReason>) -> Void
        let performSystemMenuAction: @Sendable (SystemWindowAction, CGWindowID, pid_t) throws(DomainError<WindowServerReason>) -> Void
    }

    private struct Host: Sendable {
        let pool: ProcessAXWorkerPool
        let target: (element: AXUIElement, id: CGWindowID, identity: ProcessInstance?)?
    }

    private enum Source: Sendable {
        case host(Host)
        case injected(Injection)
    }

    private let source: Source

    // --- [INITIALIZATION]

    private init(_ host: Host) {
        source = .host(host)
    }

    package init(
        frame: @escaping @Sendable (CGWindowID, pid_t) throws(DomainError<WindowServerReason>) -> CGRect? = { _, _ in nil },
        role: @escaping @Sendable (CGWindowID, pid_t) throws(DomainError<WindowServerReason>) -> NSAccessibility.Role? = { _, _ in nil },
        isSettable: @escaping @Sendable (NSAccessibility.Attribute, CGWindowID, pid_t) throws(DomainError<WindowServerReason>) -> Bool = { _, _, _ in false },
        writeFrameAttribute: @escaping @Sendable (NSAccessibility.Attribute, AttributeValue.Scalar, CGWindowID, pid_t) throws(DomainError<WindowServerReason>) -> Void = { _, _, _, _ in },
        enhancedUserInterface: @escaping @Sendable (pid_t) throws(DomainError<WindowServerReason>) -> Bool = { _ in false },
        setEnhancedUserInterface: @escaping @Sendable (Bool, pid_t) throws(DomainError<WindowServerReason>) -> Void = { _, _ in },
        performRaise: @escaping @Sendable (CGWindowID, pid_t) throws(DomainError<WindowServerReason>) -> Void = { _, _ in },
        performSystemMenuAction: @escaping @Sendable (SystemWindowAction, CGWindowID, pid_t) throws(DomainError<WindowServerReason>) -> Void = { _, _, _ in },
    ) {
        source = .injected(
            Injection(
                frame: frame,
                role: role,
                isSettable: isSettable,
                writeFrameAttribute: writeFrameAttribute,
                enhancedUserInterface: enhancedUserInterface,
                setEnhancedUserInterface: setEnhancedUserInterface,
                performRaise: performRaise,
                performSystemMenuAction: performSystemMenuAction,
            )
        )
    }

    package static func live(connectionID: Int32, workerPolicy: AXWorkerPolicy = .default) -> Self {
        Self(Host(pool: ProcessAXWorkerPool(connectionID: connectionID, policy: workerPolicy), target: nil))
    }

    package static func targeted(
        _ element: AXUIElement,
        windowID: CGWindowID,
        pid: pid_t,
        connectionID: Int32,
    ) -> Self {
        Self(
            Host(
                pool: ProcessAXWorkerPool(connectionID: connectionID),
                target: (element, windowID, try? ProcessInstance(of: pid)),
            )
        )
    }

    // --- [OPERATIONS]

    package func perform<Value: Sendable>(
        pid: pid_t,
        priority: AXCallPriority = .high,
        operation: @escaping @Sendable () throws(DomainError<WindowServerReason>) -> Value,
    ) async throws(DomainError<WindowServerReason>) -> Value {
        switch source {
            case .host(let host): try await Self.validatedWorker(host, pid: pid).perform(priority: priority, operation: operation).value(for: pid)
            case .injected: try operation()
        }
    }

    package func frame(_ windowID: CGWindowID, _ pid: pid_t) throws(DomainError<WindowServerReason>) -> CGRect? {
        try runOnWorker(pid: pid, priority: .high, injected: { injection throws(DomainError<WindowServerReason>) in try injection.frame(windowID, pid) }) {
            worker throws(DomainError<WindowServerReason>) -> CGRect? in
            guard let window = try findWindowElement(windowID: windowID, worker: worker) else { return nil }
            let read = try worker.readAttributesOnWorker(of: window, attributes: [.position, .size])
            guard read.dropped.isEmpty else {
                throw DomainError<WindowServerReason>(subject: "frame of window \(windowID)", reason: .unanswered)
            }
            if let refusal = read.values.values.compactMap(\.refused).first,
                let status = AXError(rawValue: refusal.rawValue)
            {
                try check(status, subject: "frame", window: windowID, cache: worker.windows)
            }
            return read.values.frame
        }
    }

    package func role(_ windowID: CGWindowID, _ pid: pid_t) throws(DomainError<WindowServerReason>) -> NSAccessibility.Role? {
        try runOnWorker(pid: pid, priority: .medium, injected: { injection throws(DomainError<WindowServerReason>) in try injection.role(windowID, pid) }) {
            worker throws(DomainError<WindowServerReason>) -> NSAccessibility.Role? in
            guard let window = try findWindowElement(windowID: windowID, worker: worker) else { return nil }
            let read = window.value(.role)
            guard read.answer != .attributeUnsupported, read.answer != .noValue else { return nil }
            try check(read.answer, subject: NSAccessibility.Attribute.role.rawValue, window: windowID, cache: worker.windows)
            return read.value?.text.map(NSAccessibility.Role.init(rawValue:))
        }
    }

    package func isSettable(_ attribute: NSAccessibility.Attribute, _ windowID: CGWindowID, _ pid: pid_t) throws(DomainError<WindowServerReason>) -> Bool {
        try runOnWorker(pid: pid, priority: .medium, injected: { injection throws(DomainError<WindowServerReason>) in try injection.isSettable(attribute, windowID, pid) }) {
            worker throws(DomainError<WindowServerReason>) -> Bool in
            guard let window = try findWindowElement(windowID: windowID, worker: worker) else { return false }
            let read = window.isSettable(attribute)
            guard read.answer != .attributeUnsupported, read.answer != .noValue else { return false }
            try check(read.answer, subject: attribute.rawValue, window: windowID, cache: worker.windows)
            return read.settable
        }
    }

    package func writeFrameAttribute(
        _ attribute: NSAccessibility.Attribute,
        _ value: AttributeValue.Scalar,
        _ windowID: CGWindowID,
        _ pid: pid_t,
    ) throws(DomainError<WindowServerReason>) {
        try runOnWorker(pid: pid, priority: .high, injected: { injection throws(DomainError<WindowServerReason>) in try injection.writeFrameAttribute(attribute, value, windowID, pid) }) {
            worker throws(DomainError<WindowServerReason>) -> Void in
            guard let window = try findWindowElement(windowID: windowID, worker: worker) else {
                throw DomainError<WindowServerReason>(subject: "window \(windowID)", reason: .absent)
            }
            let encoded: CFTypeRef? =
                switch (attribute, value) {
                    case (_, .bool(let flag)): NSNumber(value: flag)
                    case (.position, .rect(let frame)): AXValue.encode(frame.origin)
                    case (.size, .rect(let frame)): AXValue.encode(frame.size)
                    case (_, .number), (_, .text), (_, .date), (_, .rect): nil
                }
            guard let encoded else {
                throw DomainError<WindowServerReason>(subject: attribute.rawValue, reason: .invalidValue(value))
            }
            try check(window.writeAttribute(attribute, value: encoded), subject: attribute.rawValue, window: windowID, cache: worker.windows)
        }
    }

    package func enhancedUserInterface(_ pid: pid_t) throws(DomainError<WindowServerReason>) -> Bool {
        try runOnWorker(pid: pid, priority: .high, injected: { injection throws(DomainError<WindowServerReason>) in try injection.enhancedUserInterface(pid) }) {
            worker throws(DomainError<WindowServerReason>) -> Bool in
            let app = AXUIElementCreateApplication(pid)
            _ = app.setMessagingTimeout(worker.policy.messagingTimeout)
            let read = app.value(.enhancedUserInterface)
            guard [.success, .attributeUnsupported, .noValue].contains(read.answer) else {
                throw DomainError<WindowServerReason>(read.answer, subject: "AXEnhancedUserInterface of pid \(pid)")
            }
            return read.value?.bool ?? false
        }
    }

    package func setEnhancedUserInterface(_ enabled: Bool, _ pid: pid_t) throws(DomainError<WindowServerReason>) {
        try runOnWorker(pid: pid, priority: .high, injected: { injection throws(DomainError<WindowServerReason>) in try injection.setEnhancedUserInterface(enabled, pid) }) {
            worker throws(DomainError<WindowServerReason>) -> Void in
            let app = AXUIElementCreateApplication(pid)
            _ = app.setMessagingTimeout(worker.policy.messagingTimeout)
            let status = app.writeAttribute(.enhancedUserInterface, value: NSNumber(value: enabled))
            guard [.success, .attributeUnsupported].contains(status) else {
                throw DomainError<WindowServerReason>(status, subject: "AXEnhancedUserInterface of pid \(pid)")
            }
        }
    }

    package func performRaise(_ windowID: CGWindowID, _ pid: pid_t) throws(DomainError<WindowServerReason>) {
        try runOnWorker(pid: pid, priority: .high, injected: { injection throws(DomainError<WindowServerReason>) in try injection.performRaise(windowID, pid) }) {
            worker throws(DomainError<WindowServerReason>) -> Void in
            guard let window = try findWindowElement(windowID: windowID, worker: worker) else {
                throw DomainError<WindowServerReason>(subject: "window \(windowID)", reason: .absent)
            }
            try check(window.performAction(.raise), subject: NSAccessibility.Action.raise.rawValue, window: windowID, cache: worker.windows, isAction: true)
        }
    }

    package func performSystemMenuAction(_ action: SystemWindowAction, _ windowID: CGWindowID, _ pid: pid_t) throws(DomainError<WindowServerReason>) {
        let identifier = action.selectorIdentifier
        try runOnWorker(pid: pid, priority: .medium, injected: { injection throws(DomainError<WindowServerReason>) in try injection.performSystemMenuAction(action, windowID, pid) }) {
            worker throws(DomainError<WindowServerReason>) -> Void in
            guard let window = try findWindowElement(windowID: windowID, worker: worker) else {
                throw DomainError<WindowServerReason>(subject: "window \(windowID)", reason: .absent)
            }
            let direct: AXError? =
                switch action {
                    case .enterFullScreen: window.writeAttribute(.fullScreen, value: NSNumber(value: true))
                    case .minimize: window.writeAttribute(.minimized, value: NSNumber(value: true))
                    case .close: pressButton(.closeButton, in: window)
                    case .zoom: pressButton(.zoomButton, in: window)
                    case .minimizeAll, .fill, .center, .leftHalf, .rightHalf, .topHalf, .bottomHalf,
                        .topLeftQuarter, .topRightQuarter, .bottomLeftQuarter, .bottomRightQuarter, .returnToPreviousSize:
                        nil
                }
            if let direct, ![.attributeUnsupported, .actionUnsupported, .noValue, .notImplemented].contains(direct) {
                try check(direct, subject: identifier, window: windowID, cache: worker.windows, isAction: true)
                return
            }
            let app = AXUIElementCreateApplication(pid)
            _ = app.setMessagingTimeout(worker.policy.messagingTimeout)
            guard let menuBar = app.rawAttribute(.menuBar).value.flatMap(AXUIElement.decode) else {
                throw DomainError<WindowServerReason>(subject: "AXMenuBar of pid \(pid)", reason: .absent)
            }
            let maxDepth = worker.policy.menuSearchMaxDepth
            let menuItem = sequence(
                state: (pending: Deque([(menuBar, 0)]), seen: Set([menuBar]))
            ) { state -> AXUIElement? in
                guard let (item, depth) = state.pending.popFirst() else { return nil }
                if depth < maxDepth {
                    let children = (item.rawAttribute(.children).value as? [AnyObject] ?? []).compactMap(AXUIElement.decode)
                        .filter { state.seen.insert($0).inserted }
                    state.pending.append(contentsOf: children.map { ($0, depth + 1) })
                }
                return item
            }.first { item in
                item.value(.identifier).value?.text == identifier
            }
            guard let menuItem else {
                throw DomainError<WindowServerReason>(subject: "menu action \(identifier) for window \(windowID)", reason: .absent)
            }
            try check(menuItem.performAction(.press), subject: identifier, window: windowID, cache: worker.windows, isAction: true)
        }
    }

    // --- [WINDOW_RESOLUTION]

    private func runOnWorker<Value: Sendable>(
        pid: pid_t,
        priority: AXCallPriority,
        injected: (Injection) throws(DomainError<WindowServerReason>) -> Value,
        operation: @escaping @Sendable (ProcessAXWorker<ContinuousClock>) throws(DomainError<WindowServerReason>) -> Value,
    ) throws(DomainError<WindowServerReason>) -> Value {
        switch source {
            case .injected(let injection): return try injected(injection)
            case .host(let host):
                let worker = try Self.validatedWorker(host, pid: pid)
                let outcome = worker.performSync(priority: priority) { () throws(DomainError<WindowServerReason>) -> Value in
                    try operation(worker)
                }
                return try outcome.value(for: pid)
        }
    }

    private static func validatedWorker(_ host: Host, pid: pid_t) throws(DomainError<WindowServerReason>) -> ProcessAXWorker<ContinuousClock> {
        let worker = try host.pool.worker(for: pid)
        if let target = host.target, target.identity == nil || target.identity != worker.identity {
            throw DomainError<WindowServerReason>(subject: "pid \(pid)", reason: .noSuchProcess)
        }
        return worker
    }

    private func pressButton(_ attribute: NSAccessibility.Attribute, in window: AXUIElement) -> AXError {
        let read = window.rawAttribute(attribute)
        guard read.answer == .success else { return read.answer }
        return read.value.flatMap(AXUIElement.decode)?.performAction(.press) ?? .noValue
    }

    private func check(
        _ error: AXError,
        subject: String,
        window: CGWindowID,
        cache: AXWindowIdentityCache,
        isAction: Bool = false,
    ) throws(DomainError<WindowServerReason>) {
        guard error != .success else { return }
        if error == .invalidUIElement { cache.remove(window) }
        throw DomainError<WindowServerReason>(error, subject: "\(subject) of window \(window)", isAction: isAction)
    }

    private func findWindowElement(
        windowID: CGWindowID,
        worker: ProcessAXWorker<ContinuousClock>,
    ) throws(DomainError<WindowServerReason>) -> AXUIElement? {
        if case .host(let host) = source, let target = host.target {
            guard target.id == windowID else { return nil }
            _ = target.element.setMessagingTimeout(worker.policy.messagingTimeout)
            return target.element
        }
        if let cached = worker.windows.element(for: windowID) { return cached }
        let app = AXUIElementCreateApplication(worker.pid)
        _ = app.setMessagingTimeout(worker.policy.messagingTimeout)
        let read = app.rawAttribute(.windows)
        guard read.answer == .success else {
            throw DomainError<WindowServerReason>(read.answer, subject: "AXWindows of pid \(worker.pid)")
        }
        let windows = (read.value as? [AnyObject] ?? []).compactMap(AXUIElement.decode)
        guard let matched = windows.first(where: { element in element.drawingWindowID == windowID }) else { return nil }
        _ = matched.setMessagingTimeout(worker.policy.messagingTimeout)
        worker.windows.store(matched, for: windowID)
        return matched
    }
}
