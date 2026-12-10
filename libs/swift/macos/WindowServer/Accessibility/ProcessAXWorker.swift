public import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Foundation
internal import PrivateSPI.SkyLightProcesses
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

// --- [SERVICES] ------------------------------------------------------------------------

private enum LiveAXObserverRegistry {
    final class Registration: Sendable {
        let observer: AXObserver
        let appElement: AXUIElement
        let notifications: [NSAccessibility.Notification]
        let source: Mutex<RunLoopSource?>
        let handler: @Sendable (AXNotificationEvent) -> Void

        init(
            observer: AXObserver,
            appElement: AXUIElement,
            notifications: [NSAccessibility.Notification],
            source: consuming RunLoopSource,
            handler: @escaping @Sendable (AXNotificationEvent) -> Void,
        ) {
            self.observer = observer
            self.appElement = appElement
            self.notifications = notifications
            self.source = Mutex(source)
            self.handler = handler
        }
    }

    struct State: Sendable {
        var nextToken: UInt = 1
        var registrations: [UInt: Registration] = [:]
    }

    static let state = Mutex(State())

    @unsafe
    static func dispatch(element: AXUIElement, notification: CFString, context: UnsafeMutableRawPointer?) {
        guard let context = unsafe context else { return }
        let token = UInt(bitPattern: context)
        let registration = state.withLock { current in current.registrations[token] }
        guard let registration, let pid = element.process else { return }
        let event = AXNotificationEvent(
            pid: pid,
            notification: NSAccessibility.Notification(rawValue: notification as String),
            windowID: element.drawingWindowID,
        )
        registration.handler(event)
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
        var queues: [AXCallPriority: [QueuedJob]] = [:]
        var consecutiveFailures = 0
        var openUntil: ClockType.Instant?
        var retryBudget: DroppedAttributeRetryBudget
        var stopped = false
        var runLoop: CFRunLoop?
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

    package static var liveObserver: ObserverStarter {
        { pid, notifications, handler throws(WindowServerError) in
            let token = LiveAXObserverRegistry.state.withLock { current in
                let assigned = current.nextToken
                current.nextToken &+= 1
                return assigned
            }
            var observerRef: AXObserver?
            let createError = unsafe AXObserverCreate(pid, liveAXObserverTrampoline, &observerRef)
            guard createError == .success, let observer = observerRef else {
                throw WindowServerError(createError, subject: "AXObserverCreate(\(pid))")
            }
            let appElement = AXUIElementCreateApplication(pid)
            let context = unsafe UnsafeMutableRawPointer(bitPattern: token)
            for (index, notification) in notifications.enumerated() {
                let addError = unsafe AXObserverAddNotification(observer, appElement, notification.rawValue as CFString, context)
                guard addError == .success || addError == .notificationAlreadyRegistered else {
                    for prior in notifications.prefix(index) {
                        _ = AXObserverRemoveNotification(observer, appElement, prior.rawValue as CFString)
                    }
                    throw WindowServerError(addError, subject: "AXObserverAddNotification(\(notification.rawValue))")
                }
            }
            let registration = LiveAXObserverRegistry.Registration(
                observer: observer,
                appElement: appElement,
                notifications: notifications,
                source: RunLoopSource(source: AXObserverGetRunLoopSource(observer)),
                handler: handler,
            )
            LiveAXObserverRegistry.state.withLock { current in
                current.registrations[token] = registration
            }
            return { @Sendable in
                let removed = LiveAXObserverRegistry.state.withLock { current in
                    current.registrations.removeValue(forKey: token)
                }
                guard let removed else { return }
                removed.source.withLock { slot in slot = nil }
                for notification in removed.notifications {
                    _ = AXObserverRemoveNotification(removed.observer, removed.appElement, notification.rawValue as CFString)
                }
            }
        }
    }

    // --- [PROPERTIES]

    package let pid: pid_t
    package let policy: AXWorkerPolicy
    private let connectionID: Int32
    private let responsivenessProbe: ResponsivenessProbe
    private let startObserver: ObserverStarter
    private let clock: ClockType
    private let state: Mutex<WorkerState>

    // --- [INITIALIZATION]

    package init(
        pid: pid_t,
        connectionID: Int32,
        policy: AXWorkerPolicy = .default,
        responsivenessProbe: @escaping ResponsivenessProbe = ProcessAXWorker.skyLightResponsivenessProbe,
        startObserver: @escaping ObserverStarter = ProcessAXWorker.liveObserver,
        clock: ClockType = ContinuousClock(),
        spawnDedicatedThread: Bool = true,
    ) {
        self.pid = pid
        self.connectionID = connectionID
        self.policy = policy
        self.responsivenessProbe = responsivenessProbe
        self.startObserver = startObserver
        self.clock = clock
        state = Mutex(WorkerState(retryBudget: DroppedAttributeRetryBudget(cap: policy.droppedAttributeRetryCap)))
        if spawnDedicatedThread {
            let ready = DispatchSemaphore(value: 0)
            let capturedLoop = Mutex<CFRunLoop?>(nil)
            let workerThread = Thread {
                guard let currentLoop = CFRunLoopGetCurrent() else {
                    ready.signal()
                    return
                }
                var context = unsafe CFRunLoopSourceContext()
                let keepAlive = unsafe CFRunLoopSourceCreate(nil, 0, &context).map { source in
                    RunLoopSource(source: source, runLoop: currentLoop)
                }
                capturedLoop.withLock { slot in
                    slot = currentLoop
                }
                ready.signal()
                withExtendedLifetime(keepAlive) {
                    CFRunLoopRun()
                }
            }
            workerThread.name = "rasm.ax.worker.\(pid)"
            workerThread.qualityOfService = QualityOfService.userInitiated
            workerThread.start()
            ready.wait()
            state.withLock { current in
                current.runLoop = capturedLoop.withLock { $0 }
            }
        }
    }

    deinit {
        shutdown()
    }

    // --- [LIFECYCLE]

    package func shutdown() {
        let (loopToStop, cancelledJobs) = state.withLock { current -> (CFRunLoop?, [QueuedJob]) in
            current.stopped = true
            let loop = current.runLoop.take()
            let pending = Array(current.queues.values.joined())
            current.queues.removeAll()
            return (loop, pending)
        }
        for job in cancelledJobs {
            job.cancel()
        }
        if let loopToStop {
            CFRunLoopStop(loopToStop)
        }
    }

    // --- [SCHEDULING]

    package func perform<Value: Sendable>(
        priority: AXCallPriority = .medium,
        operation: @escaping @Sendable () throws(WindowServerError) -> Value,
    ) async -> AXReadOutcome<Value> {
        if let preflight = checkCircuitAndResponsiveness(Value.self) {
            return preflight
        }

        if let runLoop = state.withLock({ current in current.stopped ? nil : current.runLoop }) {
            let outcome = await runOnWorkerRunLoop(runLoop, priority: priority, operation: operation)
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

    package func notifications(for events: [NSAccessibility.Notification]) -> AsyncStream<AXNotificationEvent> {
        let pid = pid
        let starter = startObserver

        return AsyncStream { continuation in
            do throws(WindowServerError) {
                let stopObserver = try starter(pid, events) { event in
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
        if let stallSeconds = responsivenessProbe(pid, connectionID) {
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
            let enqueued = state.withLock { current -> Bool in
                guard !current.stopped else { return false }
                let id = current.nextJobID
                current.nextJobID &+= 1
                let queued = QueuedJob(
                    id: id,
                    priority: priority,
                    run: {
                        continuation.resume(returning: Self.runImmediate(operation))
                    },
                    cancel: {
                        continuation.resume(returning: .failed(WindowServerError(subject: "AXWorker(\(workerPID))", reason: .cancelled)))
                    },
                )
                current.queues[priority, default: []].append(queued)
                return true
            }
            guard enqueued else {
                continuation.resume(returning: .failed(WindowServerError(subject: "AXWorker(\(workerPID))", reason: .cancelled)))
                return
            }
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [weak self] in
                guard let self, let nextJob = dequeueNextJob() else { return }
                nextJob.run()
            }
            CFRunLoopWakeUp(runLoop)
        }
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
            return current.queues[priority]?.removeFirst()
        }
    }
}

extension AXWindowAccess {
    package static func live(connectionID _: Int32, workerPolicy: AXWorkerPolicy = .default) -> Self {
        let state = LiveAXWindowCache(workerPolicy: workerPolicy)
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
    private let workerPolicy: AXWorkerPolicy
    private let windowCache = Mutex<[CGWindowID: AXUIElement]>([:])

    init(workerPolicy: AXWorkerPolicy) {
        self.workerPolicy = workerPolicy
    }

    func frame(of windowID: CGWindowID, pid: pid_t) throws(WindowServerError) -> CGRect? {
        guard let window = try findWindowElement(windowID: windowID, pid: pid) else { return nil }
        return window.frame
    }

    func role(of windowID: CGWindowID, pid: pid_t) throws(WindowServerError) -> NSAccessibility.Role? {
        guard let window = try findWindowElement(windowID: windowID, pid: pid) else { return nil }
        return window.role
    }

    func isSettable(_ attribute: NSAccessibility.Attribute, windowID: CGWindowID, pid: pid_t) throws(WindowServerError) -> Bool {
        guard let window = try findWindowElement(windowID: windowID, pid: pid) else { return false }
        let check = window.isSettable(attribute)
        guard check.answer == .success else {
            invalidateCache(for: windowID, error: check.answer)
            throw window.makeFailure(check.answer, reading: attribute.rawValue)
        }
        return check.settable
    }

    func writeFrameAttribute(
        _ attribute: NSAccessibility.Attribute,
        value: AttributeValue.Scalar,
        windowID: CGWindowID,
        pid: pid_t,
    ) throws(WindowServerError) {
        guard let window = try findWindowElement(windowID: windowID, pid: pid) else {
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
            invalidateCache(for: windowID, error: status)
            throw window.makeFailure(status, reading: attribute.rawValue)
        }
    }

    func enhancedUserInterface(for pid: pid_t) throws(WindowServerError) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        _ = app.setMessagingTimeout(workerPolicy.messagingTimeout)
        let read = app.value(.enhancedUserInterface)
        guard read.answer == .success || read.answer == .attributeUnsupported || read.answer == .noValue else {
            throw app.makeFailure(read.answer, reading: NSAccessibility.Attribute.enhancedUserInterface.rawValue)
        }
        return read.value?.bool ?? false
    }

    func setEnhancedUserInterface(_ enabled: Bool, for pid: pid_t) throws(WindowServerError) {
        let app = AXUIElementCreateApplication(pid)
        _ = app.setMessagingTimeout(workerPolicy.messagingTimeout)
        let status = app.writeAttribute(.enhancedUserInterface, value: NSNumber(value: enabled))
        guard status == .success || status == .attributeUnsupported else {
            throw app.makeFailure(status, reading: NSAccessibility.Attribute.enhancedUserInterface.rawValue)
        }
    }

    func performRaise(windowID: CGWindowID, pid: pid_t) throws(WindowServerError) {
        guard let window = try findWindowElement(windowID: windowID, pid: pid) else {
            throw WindowServerError(subject: "window \(windowID)", reason: .absent)
        }
        let status = window.performAction(.raise)
        guard status == .success else {
            invalidateCache(for: windowID, error: status)
            throw window.makeFailure(status, reading: NSAccessibility.Action.raise.rawValue, isAction: true)
        }
    }

    func performSystemMenuAction(_ selectorName: String, windowID: CGWindowID, pid: pid_t) throws(WindowServerError) {
        let app = AXUIElementCreateApplication(pid)
        _ = app.setMessagingTimeout(workerPolicy.messagingTimeout)
        guard let menuBar = app.rawAttribute(.menuBar).value.flatMap(AXUIElement.decode) else {
            throw WindowServerError(subject: "AXMenuBar of pid \(pid)", reason: .absent)
        }
        guard let windowMenu = findMenuItem(named: "Window", inside: menuBar) else {
            throw WindowServerError(subject: "Window menu of pid \(pid)", reason: .absent)
        }
        guard let targetItem = findMenuItemByIdentifierOrTitle(selectorName, inside: windowMenu) else {
            throw WindowServerError(subject: "Window menu action \(selectorName) for window \(windowID)", reason: .absent)
        }
        let status = targetItem.performAction(.press)
        guard status == .success else {
            throw targetItem.makeFailure(status, reading: selectorName, isAction: true)
        }
    }

    private func invalidateCache(for windowID: CGWindowID, error: AXError) {
        guard error == .invalidUIElement || error == .cannotComplete else { return }
        _ = windowCache.withLock { cache in cache.removeValue(forKey: windowID) }
    }

    private func findWindowElement(windowID: CGWindowID, pid: pid_t) throws(WindowServerError) -> AXUIElement? {
        if let cached = windowCache.withLock({ cache in cache[windowID] }),
            cached.process == pid,
            cached.drawingWindowID == windowID
        {
            _ = cached.setMessagingTimeout(workerPolicy.messagingTimeout)
            return cached
        }
        let app = AXUIElementCreateApplication(pid)
        _ = app.setMessagingTimeout(workerPolicy.messagingTimeout)
        let read = app.rawAttribute(.windows)
        guard read.answer == .success else {
            throw app.makeFailure(read.answer, reading: NSAccessibility.Attribute.windows.rawValue)
        }
        let windows = (read.value as? [AnyObject] ?? []).compactMap { candidate in AXUIElement.decode(candidate as CFTypeRef) }
        guard let matched = windows.first(where: { candidate in candidate.drawingWindowID == windowID }) else { return nil }
        _ = matched.setMessagingTimeout(workerPolicy.messagingTimeout)
        windowCache.withLock { cache in cache[windowID] = matched }
        return matched
    }

    private func findMenuItem(named title: String, inside root: AXUIElement) -> AXUIElement? {
        let children = (root.rawAttribute(.children).value as? [AnyObject] ?? []).compactMap { candidate in AXUIElement.decode(candidate as CFTypeRef) }
        return children.first { item in item.value(.title).value?.text == title }
    }

    private func findMenuItemByIdentifierOrTitle(_ query: String, inside menu: AXUIElement, depth: Int = 0) -> AXUIElement? {
        guard depth < 3 else { return nil }
        let children = (menu.rawAttribute(.children).value as? [AnyObject] ?? []).compactMap { candidate in AXUIElement.decode(candidate as CFTypeRef) }
        if let direct = children.first(where: { child in
            let values = child.attributes([.identifier, .title]).values
            return values[.identifier]?.text == query || values[.title]?.text == query
        }) {
            return direct
        }
        return children.lazy.compactMap { child in
            self.findMenuItemByIdentifierOrTitle(query, inside: child, depth: depth + 1)
        }.first
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private let liveAXObserverTrampoline: @convention(c) (AXObserver, AXUIElement, CFString, UnsafeMutableRawPointer?) -> Void = {
    _,
    element,
    notification,
    context in
    unsafe LiveAXObserverRegistry.dispatch(element: element, notification: notification, context: context)
}
