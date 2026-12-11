package import Errors
package import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
@unsafe @preconcurrency package import CoreFoundation
internal import CoreGraphics
internal import DequeModule
internal import Foundation
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

private enum LiveAXObserverRegistry {
    struct Entry: Sendable {
        let handler: @Sendable (AXUIElement, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void
    }

    struct State: Sendable {
        var nextToken: UInt = 1
        var entries: [UInt: Entry] = [:]
    }

    static let state = Mutex(State())

    static func register(handler: @escaping @Sendable (AXUIElement, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void) -> UInt {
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
        handler: @escaping @Sendable (AXUIElement, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void,
    ) throws(DomainError<WindowServerReason>) {
        try self.init(pid: pid, runLoop: runLoop, ownedThread: nil, detachTimeout: detachTimeout, handler: handler)
    }

    package convenience init(
        pid: pid_t,
        detachTimeout: Duration = AXWorkerPolicy.default.observerDetachTimeout,
        handler: @escaping @Sendable (AXUIElement, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void,
    ) throws(DomainError<WindowServerReason>) {
        guard let thread = DedicatedRunLoopThread(name: "rasm.ax.observer.\(pid)") else {
            throw DomainError<WindowServerReason>(subject: "AXObserverRunLoop(\(pid))", reason: .notOpen)
        }
        try self.init(pid: pid, runLoop: thread.runLoop, ownedThread: thread, detachTimeout: detachTimeout, handler: handler)
    }

    private init(
        pid: pid_t,
        runLoop: CFRunLoop,
        ownedThread: DedicatedRunLoopThread?,
        detachTimeout: Duration,
        handler: @escaping @Sendable (AXUIElement, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void,
    ) throws(DomainError<WindowServerReason>) {
        var observerRef: AXObserver?
        let createError = unsafe AXObserverCreateWithInfoCallback(pid, liveAXObserverInfoTrampoline, &observerRef)
        guard createError == .success, let observer = observerRef else {
            ownedThread?.stop()
            throw DomainError<WindowServerReason>(createError, subject: "AXObserverCreateWithInfoCallback(\(pid))")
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
        guard state.withLock({ current in !current.invalidated }) else { return .invalidUIElementObserver }
        let context = unsafe UnsafeMutableRawPointer(bitPattern: token)
        let status = unsafe AXObserverAddNotification(observer, element, notification.rawValue as CFString, context)
        guard status == .success || status == .notificationAlreadyRegistered else { return status }
        let tracked = TrackedNotification(element: element, notification: notification)
        let active = state.withLock { current in
            guard !current.invalidated else { return false }
            current.tracked.insert(tracked)
            return true
        }
        if !active {
            detach([tracked])
            return .invalidUIElementObserver
        }
        return status
    }

    @discardableResult
    package func removeNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) -> AXError {
        forgetNotification(notification, for: element)
        return AXObserverRemoveNotification(observer, element, notification.rawValue as CFString)
    }

    func forgetNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) {
        _ = state.withLock { current in
            current.tracked.remove(TrackedNotification(element: element, notification: notification))
        }
    }

    func register(
        _ notifications: [NSAccessibility.Notification],
        for element: AXUIElement,
    ) throws(DomainError<WindowServerReason>) -> @Sendable () -> Void {
        for notification in notifications {
            let answer = addNotification(notification, for: element)
            guard answer == .success || answer == .notificationAlreadyRegistered else {
                invalidate()
                throw DomainError<WindowServerReason>(answer, subject: "AXObserverAddNotification(\(notification.rawValue))")
            }
        }
        return { self.invalidate() }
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
        detach(pending)
    }

    private func detach(_ pending: [TrackedNotification]) {
        guard !pending.isEmpty else { return }
        let observerToDetach = observer
        let deadline = ContinuousClock.now.advanced(by: detachTimeout)
        let detachThread = Thread {
            for item in pending {
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .zero else { return }
                _ = item.element.setMessagingTimeout(max(Float.leastNonzeroMagnitude, remaining.floatingSeconds))
                _ = AXObserverRemoveNotification(observerToDetach, item.element, item.notification.rawValue as CFString)
            }
        }
        detachThread.name = "rasm.ax.observer.detach.\(pid)"
        detachThread.qualityOfService = .utility
        detachThread.start()
    }
}

final class AXWindowIdentityCache: Sendable {
    // --- [STATE]

    private struct Key: Hashable, Sendable {
        let element: AXUIElement

        static func == (lhs: Self, rhs: Self) -> Bool {
            CFEqual(lhs.element, rhs.element)
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(CFHash(element))
        }
    }

    private enum Observation: Sendable {
        case idle, unavailable, active(AXObserverSession), closed

        var session: AXObserverSession? {
            if case .active(let session) = self { session } else { nil }
        }
    }

    private struct State: Sendable {
        var observation: Observation = .idle
        var byID: [CGWindowID: Key] = [:]
        var byElement: [Key: CGWindowID] = [:]
        var recency: Deque<CGWindowID> = []
        var destroyed: [Key: CGWindowID] = [:]
        var destroyedRecency: Deque<Key> = []

        mutating func remove(_ id: CGWindowID) -> Key? {
            guard let key = byID.removeValue(forKey: id) else { return nil }
            byElement.removeValue(forKey: key)
            if let index = recency.firstIndex(of: id) { recency.remove(at: index) }
            return key
        }
    }

    private let pid: pid_t
    private let policy: AXWorkerPolicy
    private let state = Mutex(State())

    // --- [INITIALIZATION]

    init(pid: pid_t, policy: AXWorkerPolicy) {
        self.pid = pid
        self.policy = policy
    }

    deinit { invalidate() }

    // --- [OPERATIONS]

    func element(for id: CGWindowID) -> AXUIElement? {
        state.withLock { current in
            guard let key = current.byID[id] else { return nil }
            if let index = current.recency.firstIndex(of: id) { current.recency.remove(at: index) }
            current.recency.append(id)
            return key.element
        }
    }

    func id(of element: AXUIElement) -> CGWindowID? {
        state.withLock { current in current.byElement[Key(element: element)] }
    }

    func store(_ element: AXUIElement, for id: CGWindowID) {
        let key = Key(element: element)
        let (removed, needsObservation, inserted) = state.withLock { current -> ([Key], Bool, Bool) in
            if case .closed = current.observation { return ([], false, false) }
            if current.byID[id] == key { return ([], false, false) }
            let conflicts = Set([id, current.byElement[key] ?? id])
            let replaced = conflicts.compactMap { current.remove($0) }
            let overflow = current.recency.first.flatMap { oldest in
                current.byID.count >= policy.windowCacheCapacity ? current.remove(oldest) : nil
            }
            current.destroyed.removeValue(forKey: key)
            if let index = current.destroyedRecency.firstIndex(of: key) { current.destroyedRecency.remove(at: index) }
            current.byID[id] = key
            current.byElement[key] = id
            current.recency.append(id)
            let needsObservation: Bool = if case .idle = current.observation { true } else { false }
            return (replaced + (overflow.map { [$0] } ?? []), needsObservation, true)
        }
        guard inserted else { return }
        if needsObservation {
            let session = try? AXObserverSession(pid: pid, detachTimeout: policy.observerDetachTimeout) { [weak self] element, notification, _ in
                if notification == .uiElementDestroyed { _ = self?.remove(element) }
            }
            let accepted = state.withLock { current in
                guard case .idle = current.observation else { return false }
                current.observation = session.map(Observation.active) ?? .unavailable
                return true
            }
            if !accepted { session?.invalidate() }
        }
        let session = state.withLock { current in current.observation.session }
        removed.forEach { key in session?.removeNotification(.uiElementDestroyed, for: key.element) }
        session?.addNotification(.uiElementDestroyed, for: element)
        if state.withLock({ current in current.byElement[key] == nil }) {
            session?.forgetNotification(.uiElementDestroyed, for: element)
        }
    }

    func remove(_ id: CGWindowID) {
        let (key, session) = state.withLock { current in
            (current.remove(id), current.observation.session)
        }
        if let key { session?.removeNotification(.uiElementDestroyed, for: key.element) }
    }

    @discardableResult
    func remove(_ element: AXUIElement) -> CGWindowID? {
        let key = Key(element: element)
        let (id, session) = state.withLock { current -> (CGWindowID?, AXObserverSession?) in
            guard let id = current.byElement[key] else { return (current.destroyed[key], nil) }
            _ = current.remove(id)
            current.destroyed[key] = id
            current.destroyedRecency.append(key)
            if current.destroyed.count > policy.windowCacheCapacity, let oldest = current.destroyedRecency.popFirst() {
                current.destroyed.removeValue(forKey: oldest)
            }
            return (id, current.observation.session)
        }
        session?.forgetNotification(.uiElementDestroyed, for: element)
        return id
    }

    func invalidate() {
        let session = state.withLock { current in
            let former = current.observation.session
            current = State(observation: .closed)
            return former
        }
        session?.invalidate()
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
