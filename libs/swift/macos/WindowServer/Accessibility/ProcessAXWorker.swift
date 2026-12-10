public import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Darwin
internal import DequeModule
internal import Foundation
internal import PrivateSPI.SkyLightProcesses
internal import Processes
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
    case failed(WindowServerError)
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
    ) {
        self.messagingTimeout = messagingTimeout
        self.unresponsiveStallThreshold = unresponsiveStallThreshold
        self.circuitBreakerFailureThreshold = circuitBreakerFailureThreshold
        self.circuitBreakerCooldown = circuitBreakerCooldown
        self.droppedAttributeRetryCap = droppedAttributeRetryCap
        self.observerDetachTimeout = observerDetachTimeout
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

private struct ProcessStamp: Equatable, Sendable {
    let pid: pid_t
    let pidVersion: Int32?
    let started: UInt64

    static func resolve(pid: pid_t) -> Self? {
        guard let instance = try? ProcessInstance(of: pid) else { return nil }
        let version = (try? instance.auditToken()).map { token in audit_token_to_pidversion(token) }
        return Self(pid: pid, pidVersion: version, started: instance.started)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private enum LiveAXObserverRegistry {
    struct Entry: Sendable {
        let handler: AXObserverSession.InfoHandler
    }

    struct State: Sendable {
        var nextToken: UInt = 1
        var entries: [UInt: Entry] = [:]
    }

    static let state = Mutex(State())

    static func register(handler: @escaping AXObserverSession.InfoHandler) -> UInt {
        state.withLock { current in
            let token = current.nextToken
            current.nextToken &+= 1
            current.entries[token] = Entry(handler: handler)
            return token
        }
    }

    static func unregister(token: UInt) {
        _ = state.withLock { current in current.entries.removeValue(forKey: token) }
    }

    @unsafe
    static func dispatch(
        element: AXUIElement,
        notification: CFString,
        info: CFDictionary?,
        context: UnsafeMutableRawPointer?,
    ) {
        guard let context = unsafe context else { return }
        let token = UInt(bitPattern: context)
        let handler = state.withLock { current in current.entries[token]?.handler }
        guard let handler else { return }
        let rawInfo = info as? [String: Any] ?? [:]
        let details = Dictionary(
            uniqueKeysWithValues: rawInfo.map { key, value in
                (NSAccessibility.NotificationUserInfoKey(rawValue: key), value)
            }
        )
        handler(element, NSAccessibility.Notification(rawValue: notification as String), details)
    }
}

package final class AXObserverSession: Sendable {
    // --- [TYPES]

    package typealias InfoHandler = @Sendable (AXUIElement, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void

    private struct TrackedNotification: Hashable, Sendable {
        let element: AXUIElement
        let notification: NSAccessibility.Notification
    }

    private struct SessionState: ~Copyable, Sendable {
        var source: RunLoopSource?
        var tracked: Set<TrackedNotification> = []
        var invalidated = false
    }

    // --- [PROPERTIES]

    private let pid: pid_t
    private let observer: AXObserver
    private let token: UInt
    private let detachTimeout: Duration
    private let ownedThread: DedicatedRunLoopThread?
    private let state: Mutex<SessionState>

    // --- [INITIALIZATION]

    package convenience init(
        pid: pid_t,
        runLoop: CFRunLoop,
        detachTimeout: Duration = AXWorkerPolicy.default.observerDetachTimeout,
        handler: @escaping InfoHandler,
    ) throws(WindowServerError) {
        try self.init(pid: pid, runLoop: runLoop, ownedThread: nil, detachTimeout: detachTimeout, handler: handler)
    }

    fileprivate convenience init(
        pid: pid_t,
        ownedThread: DedicatedRunLoopThread,
        detachTimeout: Duration,
        handler: @escaping InfoHandler,
    ) throws(WindowServerError) {
        try self.init(pid: pid, runLoop: ownedThread.runLoop, ownedThread: ownedThread, detachTimeout: detachTimeout, handler: handler)
    }

    private init(
        pid: pid_t,
        runLoop: CFRunLoop,
        ownedThread: DedicatedRunLoopThread?,
        detachTimeout: Duration,
        handler: @escaping InfoHandler,
    ) throws(WindowServerError) {
        var observerRef: AXObserver?
        let createError = unsafe AXObserverCreateWithInfoCallback(pid, liveAXObserverInfoTrampoline, &observerRef)
        guard createError == .success, let observer = observerRef else {
            ownedThread?.stop()
            throw WindowServerError(createError, subject: "AXObserverCreateWithInfoCallback(\(pid))")
        }
        self.pid = pid
        self.observer = observer
        self.detachTimeout = detachTimeout
        self.ownedThread = ownedThread
        token = LiveAXObserverRegistry.register(handler: handler)
        state = Mutex(
            SessionState(
                source: RunLoopSource(source: AXObserverGetRunLoopSource(observer), runLoop: runLoop)
            )
        )
    }

    deinit {
        invalidate()
    }

    // --- [OPERATIONS]

    @discardableResult
    package func addNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) -> AXError {
        let active = state.withLock { current in !current.invalidated }
        guard active else { return .invalidUIElementObserver }
        let context = unsafe UnsafeMutableRawPointer(bitPattern: token)
        let status = unsafe AXObserverAddNotification(observer, element, notification.rawValue as CFString, context)
        if status == .success || status == .notificationAlreadyRegistered {
            state.withLock { current in
                guard !current.invalidated else { return }
                current.tracked.insert(TrackedNotification(element: element, notification: notification))
            }
        }
        return status
    }

    @discardableResult
    package func removeNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) -> AXError {
        _ = state.withLock { current in
            current.tracked.remove(TrackedNotification(element: element, notification: notification))
        }
        return AXObserverRemoveNotification(observer, element, notification.rawValue as CFString)
    }

    package func invalidate() {
        LiveAXObserverRegistry.unregister(token: token)
        let pending = state.withLock { current -> [TrackedNotification] in
            guard !current.invalidated else { return [] }
            current.invalidated = true
            current.source = nil
            let items = Array(current.tracked)
            current.tracked.removeAll(keepingCapacity: false)
            return items
        }
        ownedThread?.stop()
        guard !pending.isEmpty else { return }
        let observerToDetach = observer
        let timeoutSeconds = max(Float(0.05), detachTimeout.floatingSeconds)
        let detachThread = Thread {
            for item in pending {
                _ = item.element.setMessagingTimeout(timeoutSeconds)
                _ = AXObserverRemoveNotification(observerToDetach, item.element, item.notification.rawValue as CFString)
            }
        }
        detachThread.name = "rasm.ax.observer.detach.\(pid)"
        detachThread.qualityOfService = .utility
        detachThread.start()
    }
}

package final class ProcessAXWorker<ClockType: Clock & Sendable>: Sendable where ClockType.Duration == Duration {
    // --- [TYPES]

    package typealias ResponsivenessProbe = @Sendable (pid_t, Int32) -> Double?
    package typealias ObserverStarter =
        @Sendable (
            pid_t,
            [NSAccessibility.Notification],
            @escaping @Sendable (AXNotificationEvent) -> Void,
        ) throws(WindowServerError) -> @Sendable () -> Void

    private struct QueuedJob: Sendable {
        let id: UInt64
        let priority: AXCallPriority
        let run: @Sendable () -> Void
        let cancel: @Sendable () -> Void
    }

    private struct WorkerState: Sendable {
        var nextJobID: UInt64 = 1
        var queues: [AXCallPriority: Deque<QueuedJob>] = [:]
        var consecutiveFailures = 0
        var openUntil: ClockType.Instant?
        var retryBudget: DroppedAttributeRetryBudget
        var stopped = false
        var workerThread: DedicatedRunLoopThread?
    }

    // --- [LIVE_WITNESSES]

    package static var skyLightResponsivenessProbe: ResponsivenessProbe {
        { pid, connectionID in
            var psn: UInt64 = 0
            guard unsafe rasm_sls_pid_psn_get(pid, &psn) else { return nil }
            var seconds: Double = 0
            var flags: UInt32 = 0
            let status = unsafe rasm_sls_app_unresponsive_status_get(connectionID, psn, &seconds, &flags)
            guard status == 0 else { return nil }
            let isUnresponsive = SLSApplicationResponsiveness(rawValue: flags).contains(.unresponsive)
            return isUnresponsive ? max(0, seconds) : nil
        }
    }

    package static func liveObserver(
        runLoop: CFRunLoop,
        detachTimeout: Duration = AXWorkerPolicy.default.observerDetachTimeout,
    ) -> ObserverStarter {
        { pid, notifications, handler throws(WindowServerError) in
            let session = try AXObserverSession(
                pid: pid,
                runLoop: runLoop,
                detachTimeout: detachTimeout,
                handler: Self.eventAdapter(handler),
            )
            return try Self.register(notifications, for: pid, on: session)
        }
    }

    // --- [PROPERTIES]

    package let pid: pid_t
    package let policy: AXWorkerPolicy
    private let connectionID: Int32
    private let isOwnProcess: Bool
    private let responsivenessProbe: ResponsivenessProbe
    private let customObserverStarter: ObserverStarter?
    private let clock: ClockType
    private let state: Mutex<WorkerState>

    // --- [INITIALIZATION]

    package init(
        pid: pid_t,
        connectionID: Int32,
        policy: AXWorkerPolicy = .default,
        responsivenessProbe: @escaping ResponsivenessProbe = ProcessAXWorker.skyLightResponsivenessProbe,
        startObserver: ObserverStarter? = nil,
        clock: ClockType = ContinuousClock(),
        spawnDedicatedThread: Bool = true,
    ) {
        self.pid = pid
        self.connectionID = connectionID
        self.policy = policy
        isOwnProcess = pid == getpid()
        self.responsivenessProbe = responsivenessProbe
        customObserverStarter = startObserver
        self.clock = clock
        let thread = (spawnDedicatedThread && pid != getpid()) ? DedicatedRunLoopThread(name: "rasm.ax.worker.\(pid)") : nil
        state = Mutex(
            WorkerState(
                retryBudget: DroppedAttributeRetryBudget(cap: policy.droppedAttributeRetryCap),
                workerThread: thread,
            )
        )
    }

    deinit {
        shutdown()
    }

    // --- [LIFECYCLE]

    package func shutdown() {
        let (threadToStop, cancelledJobs) = state.withLock { current -> (DedicatedRunLoopThread?, [QueuedJob]) in
            current.stopped = true
            let thread = current.workerThread.take()
            let pending = AXCallPriority.allCases.flatMap { level -> [QueuedJob] in
                current.queues[level].map(Array.init) ?? []
            }
            current.queues.removeAll()
            return (thread, pending)
        }
        for job in cancelledJobs {
            job.cancel()
        }
        threadToStop?.stop()
    }

    // --- [SCHEDULING]

    package func perform<Value: Sendable>(
        priority: AXCallPriority = .medium,
        operation: @escaping @Sendable () throws(WindowServerError) -> Value,
    ) async -> AXReadOutcome<Value> {
        if let preflight = checkCircuitAndResponsiveness(Value.self) {
            return preflight
        }

        if isOwnProcess {
            let outcome = await MainActor.run {
                Self.runImmediate(operation)
            }
            updateCircuitBreaker(for: outcome)
            return outcome
        }

        if let runLoop = state.withLock({ current in current.stopped ? nil : current.workerThread?.runLoop }) {
            let outcome = await runOnWorkerRunLoop(runLoop, priority: priority, operation: operation)
            updateCircuitBreaker(for: outcome)
            return outcome
        }

        let result = Self.runImmediate(operation)
        updateCircuitBreaker(for: result)
        return result
    }

    package func performSync<Value: Sendable>(
        priority: AXCallPriority = .medium,
        operation: @escaping @Sendable () throws(WindowServerError) -> Value,
    ) -> AXReadOutcome<Value> {
        if let preflight = checkCircuitAndResponsiveness(Value.self) {
            return preflight
        }

        if isOwnProcess {
            let outcome: AXReadOutcome<Value> =
                if Thread.isMainThread {
                    Self.runImmediate(operation)
                } else {
                    Self.runSyncOnRunLoop(CFRunLoopGetMain(), operation: operation)
                }
            updateCircuitBreaker(for: outcome)
            return outcome
        }

        if let runLoop = state.withLock({ current in current.stopped ? nil : current.workerThread?.runLoop }) {
            let outcome: AXReadOutcome<Value> =
                if CFRunLoopGetCurrent() === runLoop {
                    Self.runImmediate(operation)
                } else {
                    runSyncOnWorkerRunLoop(runLoop, priority: priority, operation: operation)
                }
            updateCircuitBreaker(for: outcome)
            return outcome
        }

        let result = Self.runImmediate(operation)
        updateCircuitBreaker(for: result)
        return result
    }

    package func readAttributes(
        of element: AXUIElement,
        attributes: [NSAccessibility.Attribute],
        priority: AXCallPriority = .medium,
    ) async -> AXReadOutcome<[NSAccessibility.Attribute: AttributeValue]> {
        let timeout = policy.messagingTimeout
        return await perform(priority: priority) { () throws(WindowServerError) -> [NSAccessibility.Attribute: AttributeValue] in
            _ = element.setMessagingTimeout(timeout)
            let read = element.attributes(attributes)
            guard read.answer == .success else {
                throw element.makeFailure(read.answer, reading: attributes.map(\.rawValue).joined(separator: ","))
            }
            return read.values
        }
    }

    package func consumeRetryBudget(for attribute: NSAccessibility.Attribute) -> Bool {
        state.withLock { current in
            current.retryBudget.consumeRetry(for: attribute)
        }
    }

    package func resetRetryBudget(for attribute: NSAccessibility.Attribute? = nil) {
        state.withLock { current in
            current.retryBudget.reset(attribute: attribute)
        }
    }

    // --- [OBSERVATION]

    package func makeObserverSession(
        handler: @escaping AXObserverSession.InfoHandler
    ) throws(WindowServerError) -> AXObserverSession {
        if let runLoop = state.withLock({ current in current.stopped ? nil : current.workerThread?.runLoop }) {
            return try AXObserverSession(pid: pid, runLoop: runLoop, detachTimeout: policy.observerDetachTimeout, handler: handler)
        }
        guard let thread = DedicatedRunLoopThread(name: "rasm.ax.observer.\(pid)") else {
            throw WindowServerError(subject: "AXObserverRunLoop(\(pid))", reason: .notOpen)
        }
        return try AXObserverSession(
            pid: pid,
            ownedThread: thread,
            detachTimeout: policy.observerDetachTimeout,
            handler: handler,
        )
    }

    package func notifications(for events: [NSAccessibility.Notification]) -> AsyncStream<AXNotificationEvent> {
        AsyncStream { continuation in
            do throws(WindowServerError) {
                let stopObserver = try startNotificationObserver(for: events) { event in
                    continuation.yield(event)
                }
                continuation.onTermination = { @Sendable _ in
                    stopObserver()
                }
            } catch {
                continuation.finish()
            }
        }
    }

    private func startNotificationObserver(
        for events: [NSAccessibility.Notification],
        handler: @escaping @Sendable (AXNotificationEvent) -> Void,
    ) throws(WindowServerError) -> @Sendable () -> Void {
        if let customObserverStarter {
            return try customObserverStarter(pid, events, handler)
        }
        let session = try makeObserverSession(handler: Self.eventAdapter(handler))
        return try Self.register(events, for: pid, on: session)
    }

    private static func eventAdapter(
        _ handler: @escaping @Sendable (AXNotificationEvent) -> Void
    ) -> AXObserverSession.InfoHandler {
        { element, notification, _ in
            guard let resolvedPID = element.process else { return }
            handler(AXNotificationEvent(pid: resolvedPID, notification: notification, windowID: element.drawingWindowID))
        }
    }

    private static func register(
        _ notifications: [NSAccessibility.Notification],
        for pid: pid_t,
        on session: AXObserverSession,
    ) throws(WindowServerError) -> @Sendable () -> Void {
        let appElement = AXUIElementCreateApplication(pid)
        for notification in notifications {
            let addError = session.addNotification(notification, for: appElement)
            guard addError == .success || addError == .notificationAlreadyRegistered else {
                session.invalidate()
                throw WindowServerError(addError, subject: "AXObserverAddNotification(\(notification.rawValue))")
            }
        }
        return { @Sendable in
            session.invalidate()
        }
    }

    // --- [PRIVATE_HELPERS]

    private enum AXGateState {
        case stopped
        case circuitOpen(Duration)
        case ready
    }

    private func checkCircuitAndResponsiveness<Value: Sendable>(_: Value.Type) -> AXReadOutcome<Value>? {
        let now = clock.now
        let gate = state.withLock { current -> AXGateState in
            if current.stopped {
                return .stopped
            }
            guard let openUntil = current.openUntil else { return .ready }
            if now < openUntil {
                return .circuitOpen(now.duration(to: openUntil))
            }
            current.openUntil = nil
            current.consecutiveFailures = 0
            return .ready
        }
        switch gate {
            case .stopped:
                return .failed(WindowServerError(subject: "AXWorker(\(pid))", reason: .cancelled))
            case .circuitOpen(let remaining):
                return .circuitOpen(retryAfter: remaining)
            case .ready:
                break
        }
        if !isOwnProcess, let stallSeconds = responsivenessProbe(pid, connectionID) {
            let stallDuration = Duration.seconds(stallSeconds)
            if stallDuration >= policy.unresponsiveStallThreshold {
                recordFailure()
                return .unresponsive(stallSeconds: stallSeconds)
            }
        }
        return nil
    }

    private func updateCircuitBreaker<Value: Sendable>(for outcome: AXReadOutcome<Value>) {
        switch outcome {
            case .success, .partial:
                state.withLock { current in
                    current.consecutiveFailures = 0
                    current.openUntil = nil
                }
            case .unresponsive:
                recordFailure()
            case .failed(let error):
                switch error.reason {
                    case .unresponsive, .unanswered, .unansweredMayHaveRun:
                        recordFailure()
                    default:
                        break
                }
            case .circuitOpen:
                break
        }
    }

    private func recordFailure() {
        let threshold = policy.circuitBreakerFailureThreshold
        let cooldown = policy.circuitBreakerCooldown
        let openDeadline = clock.now.advanced(by: cooldown)
        state.withLock { current in
            current.consecutiveFailures += 1
            if current.consecutiveFailures >= threshold {
                current.openUntil = openDeadline
            }
        }
    }

    private func runOnWorkerRunLoop<Value: Sendable>(
        _ runLoop: CFRunLoop,
        priority: AXCallPriority,
        operation: @escaping @Sendable () throws(WindowServerError) -> Value,
    ) async -> AXReadOutcome<Value> {
        let workerPID = pid
        return await withCheckedContinuation { continuation in
            let enqueued = enqueueJob(
                priority: priority,
                run: { continuation.resume(returning: Self.runImmediate(operation)) },
                cancel: { continuation.resume(returning: .failed(WindowServerError(subject: "AXWorker(\(workerPID))", reason: .cancelled))) },
            )
            guard enqueued else {
                continuation.resume(returning: .failed(WindowServerError(subject: "AXWorker(\(workerPID))", reason: .cancelled)))
                return
            }
            scheduleDrain(on: runLoop)
        }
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

        func wait(fallbackSubject: String) -> AXReadOutcome<Value> {
            condition.lock()
            while result.withLock({ $0 == nil }) {
                condition.wait()
            }
            let resolved = result.withLock { $0 }
            condition.unlock()
            return resolved ?? .failed(WindowServerError(subject: fallbackSubject, reason: .cancelled))
        }
    }

    private func runSyncOnWorkerRunLoop<Value: Sendable>(
        _ runLoop: CFRunLoop,
        priority: AXCallPriority,
        operation: @escaping @Sendable () throws(WindowServerError) -> Value,
    ) -> AXReadOutcome<Value> {
        let workerPID = pid
        let latch = SyncOutcomeLatch<Value>()
        let enqueued = enqueueJob(
            priority: priority,
            run: { latch.deliver(Self.runImmediate(operation)) },
            cancel: { latch.deliver(.failed(WindowServerError(subject: "AXWorker(\(workerPID))", reason: .cancelled))) },
        )
        guard enqueued else {
            return .failed(WindowServerError(subject: "AXWorker(\(workerPID))", reason: .cancelled))
        }
        scheduleDrain(on: runLoop)
        return latch.wait(fallbackSubject: "AXWorker(\(workerPID))")
    }

    private static func runSyncOnRunLoop<Value: Sendable>(
        _ runLoop: CFRunLoop,
        operation: @escaping @Sendable () throws(WindowServerError) -> Value,
    ) -> AXReadOutcome<Value> {
        let latch = SyncOutcomeLatch<Value>()
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
            latch.deliver(Self.runImmediate(operation))
        }
        CFRunLoopWakeUp(runLoop)
        return latch.wait(fallbackSubject: "AXWorker(main)")
    }

    private func enqueueJob(
        priority: AXCallPriority,
        run: @escaping @Sendable () -> Void,
        cancel: @escaping @Sendable () -> Void,
    ) -> Bool {
        state.withLock { current -> Bool in
            guard !current.stopped else { return false }
            let id = current.nextJobID
            current.nextJobID &+= 1
            let queued = QueuedJob(id: id, priority: priority, run: run, cancel: cancel)
            current.queues[priority, default: Deque()].append(queued)
            return true
        }
    }

    private func scheduleDrain(on runLoop: CFRunLoop) {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [weak self] in
            guard let self, let nextJob = dequeueNextJob() else { return }
            nextJob.run()
        }
        CFRunLoopWakeUp(runLoop)
    }

    private static func runImmediate<Value: Sendable>(
        _ operation: @Sendable () throws(WindowServerError) -> Value
    ) -> AXReadOutcome<Value> {
        do throws(WindowServerError) {
            return try .success(operation())
        } catch {
            return .failed(error)
        }
    }

    private func dequeueNextJob() -> QueuedJob? {
        state.withLock { current in
            guard !current.stopped else { return nil }
            guard let priority = AXCallPriority.allCases.first(where: { level in !(current.queues[level]?.isEmpty ?? true) }) else {
                return nil
            }
            return current.queues[priority]?.popFirst()
        }
    }
}

package final class ProcessAXWorkerPool: Sendable {
    // --- [STATE]

    private struct PooledWorker: Sendable {
        let stamp: ProcessStamp
        let worker: ProcessAXWorker<ContinuousClock>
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

    package func worker(for pid: pid_t) throws(WindowServerError) -> ProcessAXWorker<ContinuousClock> {
        try resolveWorker(for: pid).worker
    }

    package func shutdownAll() {
        let removed = workers.withLock { table -> [ProcessAXWorker<ContinuousClock>] in
            let all = table.values.map(\.worker)
            table.removeAll(keepingCapacity: false)
            return all
        }
        for worker in removed {
            worker.shutdown()
        }
    }

    fileprivate func resolveWorker(for pid: pid_t) throws(WindowServerError) -> (worker: ProcessAXWorker<ContinuousClock>, stamp: ProcessStamp) {
        guard let currentStamp = ProcessStamp.resolve(pid: pid) else {
            let stale = workers.withLock { table in table.removeValue(forKey: pid)?.worker }
            stale?.shutdown()
            throw WindowServerError(subject: "pid \(pid)", reason: .noSuchProcess)
        }
        if let existing = workers.withLock({ table in table[pid] }), existing.stamp == currentStamp {
            return (existing.worker, existing.stamp)
        }
        let created = ProcessAXWorker(pid: pid, connectionID: connectionID, policy: policy)
        let (winner, obsolete) = workers.withLock { table -> (PooledWorker, ProcessAXWorker<ContinuousClock>?) in
            if let existing = table[pid], existing.stamp == currentStamp {
                return (existing, created)
            }
            let prior = table[pid]?.worker
            let next = PooledWorker(stamp: currentStamp, worker: created)
            table[pid] = next
            return (next, prior)
        }
        obsolete?.shutdown()
        return (winner.worker, winner.stamp)
    }
}

extension AXWindowAccess {
    package static func live(connectionID: Int32, workerPolicy: AXWorkerPolicy = .default) -> Self {
        let state = LiveAXWindowCache(connectionID: connectionID, workerPolicy: workerPolicy)
        return Self(
            frame: { windowID, pid throws(WindowServerError) in
                try state.frame(of: windowID, pid: pid)
            },
            role: { windowID, pid throws(WindowServerError) in
                try state.role(of: windowID, pid: pid)
            },
            isSettable: { attribute, windowID, pid throws(WindowServerError) in
                try state.isSettable(attribute, windowID: windowID, pid: pid)
            },
            writeFrameAttribute: { attribute, value, windowID, pid throws(WindowServerError) in
                try state.writeFrameAttribute(attribute, value: value, windowID: windowID, pid: pid)
            },
            enhancedUserInterface: { pid throws(WindowServerError) in
                try state.enhancedUserInterface(for: pid)
            },
            setEnhancedUserInterface: { enabled, pid throws(WindowServerError) in
                try state.setEnhancedUserInterface(enabled, for: pid)
            },
            performRaise: { windowID, pid throws(WindowServerError) in
                try state.performRaise(windowID: windowID, pid: pid)
            },
            performSystemMenuAction: { selectorName, windowID, pid throws(WindowServerError) in
                try state.performSystemMenuAction(selectorName, windowID: windowID, pid: pid)
            },
        )
    }
}

private final class LiveAXWindowCache: Sendable {
    // --- [STATE]

    private struct CachedWindow: Sendable {
        let element: AXUIElement
        let stamp: ProcessStamp
    }

    private let workerPolicy: AXWorkerPolicy
    private let pool: ProcessAXWorkerPool
    private let windowCache = Mutex<[CGWindowID: CachedWindow]>([:])

    // --- [INITIALIZATION]

    init(connectionID: Int32, workerPolicy: AXWorkerPolicy) {
        self.workerPolicy = workerPolicy
        pool = ProcessAXWorkerPool(connectionID: connectionID, policy: workerPolicy)
    }

    // --- [OPERATIONS]

    func frame(of windowID: CGWindowID, pid: pid_t) throws(WindowServerError) -> CGRect? {
        try runOnWorker(pid: pid, priority: .high) { stamp throws(WindowServerError) -> CGRect? in
            try self.findWindowElement(windowID: windowID, stamp: stamp)?.frame
        }
    }

    func role(of windowID: CGWindowID, pid: pid_t) throws(WindowServerError) -> NSAccessibility.Role? {
        try runOnWorker(pid: pid, priority: .medium) { stamp throws(WindowServerError) -> NSAccessibility.Role? in
            try self.findWindowElement(windowID: windowID, stamp: stamp)?.role
        }
    }

    func isSettable(_ attribute: NSAccessibility.Attribute, windowID: CGWindowID, pid: pid_t) throws(WindowServerError) -> Bool {
        try runOnWorker(pid: pid, priority: .medium) { stamp throws(WindowServerError) -> Bool in
            guard let window = try self.findWindowElement(windowID: windowID, stamp: stamp) else { return false }
            let check = window.isSettable(attribute)
            guard check.answer == .success else {
                self.invalidateCache(for: windowID, error: check.answer)
                throw window.makeFailure(check.answer, reading: attribute.rawValue)
            }
            return check.settable
        }
    }

    func writeFrameAttribute(
        _ attribute: NSAccessibility.Attribute,
        value: AttributeValue.Scalar,
        windowID: CGWindowID,
        pid: pid_t,
    ) throws(WindowServerError) {
        try runOnWorker(pid: pid, priority: .high) { stamp throws(WindowServerError) -> Void in
            guard let window = try self.findWindowElement(windowID: windowID, stamp: stamp) else {
                throw WindowServerError(subject: "window \(windowID)", reason: .absent)
            }
            let encoded: CFTypeRef? =
                switch value {
                    case .bool(let flag): NSNumber(value: flag)
                    case .rect(let frame):
                        attribute == .position ? AXValue.encode(frame.origin) : AXValue.encode(frame.size)
                    case .number, .text, .date: nil
                }
            guard let encoded else {
                throw WindowServerError(subject: attribute.rawValue, reason: .invalidValue(value))
            }
            let status = window.writeAttribute(attribute, value: encoded)
            guard status == .success else {
                self.invalidateCache(for: windowID, error: status)
                throw window.makeFailure(status, reading: attribute.rawValue)
            }
        }
    }

    func enhancedUserInterface(for pid: pid_t) throws(WindowServerError) -> Bool {
        try runOnWorker(pid: pid, priority: .high) { _ throws(WindowServerError) -> Bool in
            let app = AXUIElementCreateApplication(pid)
            _ = app.setMessagingTimeout(self.workerPolicy.messagingTimeout)
            let read = app.value(.enhancedUserInterface)
            guard read.answer == .success || read.answer == .attributeUnsupported || read.answer == .noValue else {
                throw app.makeFailure(read.answer, reading: NSAccessibility.Attribute.enhancedUserInterface.rawValue)
            }
            return read.value?.bool ?? false
        }
    }

    func setEnhancedUserInterface(_ enabled: Bool, for pid: pid_t) throws(WindowServerError) {
        try runOnWorker(pid: pid, priority: .high) { _ throws(WindowServerError) -> Void in
            let app = AXUIElementCreateApplication(pid)
            _ = app.setMessagingTimeout(self.workerPolicy.messagingTimeout)
            let status = app.writeAttribute(.enhancedUserInterface, value: NSNumber(value: enabled))
            guard status == .success || status == .attributeUnsupported else {
                throw app.makeFailure(status, reading: NSAccessibility.Attribute.enhancedUserInterface.rawValue)
            }
        }
    }

    func performRaise(windowID: CGWindowID, pid: pid_t) throws(WindowServerError) {
        try runOnWorker(pid: pid, priority: .high) { stamp throws(WindowServerError) -> Void in
            guard let window = try self.findWindowElement(windowID: windowID, stamp: stamp) else {
                throw WindowServerError(subject: "window \(windowID)", reason: .absent)
            }
            let status = window.performAction(.raise)
            guard status == .success else {
                self.invalidateCache(for: windowID, error: status)
                throw window.makeFailure(status, reading: NSAccessibility.Action.raise.rawValue, isAction: true)
            }
        }
    }

    func performSystemMenuAction(_ query: String, windowID: CGWindowID, pid: pid_t) throws(WindowServerError) {
        let identifiers = Set([query, SystemTilingAction(rawValue: query)?.selectorIdentifier].compactMap(\.self))
        try runOnWorker(pid: pid, priority: .medium) { _ throws(WindowServerError) -> Void in
            let app = AXUIElementCreateApplication(pid)
            _ = app.setMessagingTimeout(self.workerPolicy.messagingTimeout)
            guard let menuBar = app.rawAttribute(.menuBar).value.flatMap(AXUIElement.decode) else {
                throw WindowServerError(subject: "AXMenuBar of pid \(pid)", reason: .absent)
            }
            guard let windowMenu = self.findMenuItem(named: "Window", inside: menuBar) else {
                throw WindowServerError(subject: "Window menu of pid \(pid)", reason: .absent)
            }
            guard let targetItem = self.findMenuItem(matching: identifiers, inside: windowMenu) else {
                throw WindowServerError(subject: "Window menu action \(query) for window \(windowID)", reason: .absent)
            }
            let status = targetItem.performAction(.press)
            guard status == .success else {
                throw targetItem.makeFailure(status, reading: query, isAction: true)
            }
        }
    }

    // --- [PRIVATE_HELPERS]

    private func runOnWorker<Value: Sendable>(
        pid: pid_t,
        priority: AXCallPriority,
        operation: @escaping @Sendable (ProcessStamp) throws(WindowServerError) -> Value,
    ) throws(WindowServerError) -> Value {
        let (worker, stamp) = try pool.resolveWorker(for: pid)
        let outcome = worker.performSync(priority: priority) { () throws(WindowServerError) -> Value in
            try operation(stamp)
        }
        return switch outcome {
            case .success(let value), .partial(let value, _):
                value
            case .unresponsive, .circuitOpen:
                throw WindowServerError(subject: "pid \(pid)", reason: .unresponsive)
            case .failed(let error):
                throw error
        }
    }

    private func invalidateCache(for windowID: CGWindowID, error: AXError) {
        guard error == .invalidUIElement || error == .cannotComplete else { return }
        _ = windowCache.withLock { cache in cache.removeValue(forKey: windowID) }
    }

    private func findWindowElement(windowID: CGWindowID, stamp: ProcessStamp) throws(WindowServerError) -> AXUIElement? {
        if let cached = windowCache.withLock({ cache in cache[windowID] }) {
            if cached.stamp == stamp, cached.element.process == stamp.pid, cached.element.drawingWindowID == windowID {
                _ = cached.element.setMessagingTimeout(workerPolicy.messagingTimeout)
                return cached.element
            }
            _ = windowCache.withLock { cache in cache.removeValue(forKey: windowID) }
        }
        let app = AXUIElementCreateApplication(stamp.pid)
        _ = app.setMessagingTimeout(workerPolicy.messagingTimeout)
        let read = app.rawAttribute(.windows)
        guard read.answer == .success else {
            throw app.makeFailure(read.answer, reading: NSAccessibility.Attribute.windows.rawValue)
        }
        let windows = (read.value as? [AnyObject] ?? []).compactMap { candidate in AXUIElement.decode(candidate as CFTypeRef) }
        guard let matched = windows.first(where: { candidate in candidate.drawingWindowID == windowID }) else { return nil }
        _ = matched.setMessagingTimeout(workerPolicy.messagingTimeout)
        windowCache.withLock { cache in cache[windowID] = CachedWindow(element: matched, stamp: stamp) }
        return matched
    }

    private func findMenuItem(named title: String, inside root: AXUIElement) -> AXUIElement? {
        let children = (root.rawAttribute(.children).value as? [AnyObject] ?? []).compactMap { candidate in AXUIElement.decode(candidate as CFTypeRef) }
        return children.first { item in item.value(.title).value?.text == title }
    }

    private func findMenuItem(matching queries: Set<String>, inside menu: AXUIElement, depth: Int = 0) -> AXUIElement? {
        guard depth < 3 else { return nil }
        let children = (menu.rawAttribute(.children).value as? [AnyObject] ?? []).compactMap { candidate in AXUIElement.decode(candidate as CFTypeRef) }
        if let direct = children.first(where: { child in
            let values = child.attributes([.identifier, .title]).values
            let identifierMatch = values[.identifier]?.text.map { text in queries.contains(text) } ?? false
            let titleMatch = values[.title]?.text.map { text in queries.contains(text) } ?? false
            return identifierMatch || titleMatch
        }) {
            return direct
        }
        return children.lazy.compactMap { child in
            self.findMenuItem(matching: queries, inside: child, depth: depth + 1)
        }.first
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private extension Duration {
    var floatingSeconds: Float {
        Float(components.seconds) + Float(components.attoseconds) * 1e-18
    }
}

private let liveAXObserverInfoTrampoline: AXObserverCallbackWithInfo = {
    _,
    element,
    notification,
    info,
    context in
    unsafe LiveAXObserverRegistry.dispatch(element: element, notification: notification, info: info, context: context)
}
