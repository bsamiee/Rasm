package import Errors
package import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency package import CoreFoundation
internal import CoreGraphics
internal import Foundation
internal import OrderedCollections
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

package final class AXObserverSession: Sendable {
    // --- [STATE]

    private struct Live: ~Copyable, Sendable {
        let source: RunLoopSource
        var tracked: [NSAccessibility.Notification: Set<AXUIElement>] = [:]
    }

    private static let tokens = Atomic<UInt>(1)
    private static let handlers = Mutex<[UInt: @Sendable (AXUIElement, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void]>([:])
    private static let callback: AXObserverCallbackWithInfo = { _, element, notification, info, context in
        handlers.withLock { $0[UInt(bitPattern: context)] }?(element, NSAccessibility.Notification(rawValue: notification as String), info as? [NSAccessibility.NotificationUserInfoKey: Any] ?? [:])
    }

    private let pid: pid_t
    private let observer: AXObserver
    private let token = tokens.add(1, ordering: .relaxed).oldValue
    private let detachTimeout: Duration
    private let thread: DedicatedRunLoopThread?
    private let live: Mutex<Live?>

    // --- [INITIALIZATION]

    package init(
        pid: pid_t, runLoop: CFRunLoop? = nil, detachTimeout: Duration = AXWorkerPolicy.default.observerDetachTimeout,
        handler: @escaping @Sendable (AXUIElement, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void
    ) throws(DomainError<WindowServerReason>) {
        let thread = runLoop == nil ? DedicatedRunLoopThread(name: "rasm.ax.observer.\(pid)") : nil
        let created: (AXError, AXObserver?) = written(nil) { observer in unsafe AXObserverCreateWithInfoCallback(pid, Self.callback, &observer) }
        let (loop, observer): (CFRunLoop, AXObserver) =
            switch (runLoop ?? thread?.runLoop, created) {
            case let (loop?, (.success, observer?)): (loop, observer)
            case (nil, _): throw DomainError<WindowServerReason>(subject: "AXObserverRunLoop(\(pid))", reason: .notOpen)
            case let (_, (status, _)): throw DomainError<WindowServerReason>(status, subject: "AXObserverCreateWithInfoCallback(\(pid))")
            }
        (self.pid, self.observer, self.detachTimeout, self.thread) = (pid, observer, detachTimeout, thread)
        live = Mutex(Live(source: RunLoopSource(source: AXObserverGetRunLoopSource(observer), runLoop: loop)))
        Self.handlers.withLock { $0[token] = handler }
    }

    deinit { invalidate() }

    // --- [OPERATIONS]

    @discardableResult package func addNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) -> AXError {
        let status =
            live.withLock { $0 != nil } ? unsafe AXObserverAddNotification(observer, element, notification.rawValue as CFString, UnsafeMutableRawPointer(bitPattern: token)) : .invalidUIElementObserver
        return switch status {
        case .success, .notificationAlreadyRegistered: live.withLock { $0?.tracked[notification, default: []].insert(element) }.map { _ in status } ?? .invalidUIElementObserver
        default: status
        }
    }

    @discardableResult package func removeNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) -> AXError {
        forgetNotification(notification, for: element)
        return AXObserverRemoveNotification(observer, element, notification.rawValue as CFString)
    }

    func forgetNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) { _ = live.withLock { $0?.tracked[notification]?.remove(element) } }

    func register(_ notifications: [NSAccessibility.Notification]) throws(DomainError<WindowServerReason>) -> @Sendable () -> Void {
        let application = AXUIElementCreateApplication(pid)
        let answers = notifications.lazy.map { (notification: NSAccessibility.Notification) -> (NSAccessibility.Notification, AXError) in
            (notification, self.addNotification(notification, for: application))
        }
        return switch answers.first(where: { _, answer in ![AXError.success, .notificationAlreadyRegistered].contains(answer) }) {
        case nil: invalidate
        case let (notification, answer)?: throw DomainError<WindowServerReason>(answer, subject: "AXObserverAddNotification(\(notification.rawValue))")
        }
    }

    package func invalidate() {
        Self.handlers.withLock { $0[token] = nil }
        thread?.stop()
        let (observer, pid, deadline) = (observer, pid, ContinuousClock.now + detachTimeout)
        let ended: [NSAccessibility.Notification: Set<AXUIElement>]? = live.withLock { current in
            switch current.take() {
            case let ended?: ended.tracked
            case nil: nil
            }
        }
        ended.map { tracked in
            let detaching = Thread {
                let pending = tracked.lazy.flatMap { notification, elements in elements.lazy.map { element in (element, notification, ContinuousClock.now.duration(to: deadline)) } }
                pending.prefix { _, _, remaining in remaining > .zero }.forEach { element, notification, remaining in
                    _ = AXUIElementSetMessagingTimeout(element, Float(remaining / .seconds(1)))
                    _ = AXObserverRemoveNotification(observer, element, notification.rawValue as CFString)
                }
            }
            detaching.name = "rasm.ax.observer.detach.\(pid)"
            detaching.qualityOfService = .utility
            detaching.start()
        }
    }
}

final class AXWindowIdentityCache: Sendable {
    // --- [STATE]

    private struct State: Sendable {
        var observer: Result<AXObserverSession, DomainError<WindowServerReason>>?
        var windows: OrderedDictionary<CGWindowID, AXUIElement> = [:]
        var ids: [AXUIElement: CGWindowID] = [:]
        var destroyed: OrderedDictionary<AXUIElement, CGWindowID> = [:]

        mutating func store(
            _ element: AXUIElement, for id: CGWindowID, capacity: Int, observing observe: @autoclosure () -> Result<AXObserverSession, DomainError<WindowServerReason>>
        ) -> (session: AXObserverSession?, evicted: [AXUIElement]) {
            observer = observer ?? observe()
            let replaced = [ids[element], id].compactMap(\.self).compactMap { stale in remove(stale) }
            destroyed[element] = nil
            windows[id] = element
            ids[element] = id
            let overflow = Array(windows.keys.dropLast(capacity)).compactMap { oldest in remove(oldest) }
            return (observer?[case: \.success], (replaced + overflow).filter { evicted in evicted != element })
        }

        mutating func retire(_ element: AXUIElement, capacity: Int) -> CGWindowID? {
            let id = destroyed[element] ?? ids[element].flatMap { id in remove(id).map { _ in id } }
            destroyed[element] = id
            destroyed.removeFirst(max(0, destroyed.count - capacity))
            return id
        }

        mutating func remove(_ id: CGWindowID) -> AXUIElement? { windows.removeValue(forKey: id).flatMap { element in ids.removeValue(forKey: element).map { _ in element } } }
    }

    private let pid: pid_t
    private let policy: AXWorkerPolicy
    private let state = Mutex<State?>(State())

    // --- [INITIALIZATION]

    init(pid: pid_t, policy: AXWorkerPolicy) { (self.pid, self.policy) = (pid, policy) }

    deinit { invalidate() }

    // --- [OPERATIONS]

    func element(for id: CGWindowID) -> AXUIElement? {
        state.withLock { current in
            let element = current?.windows.removeValue(forKey: id)
            current?.windows[id] = element
            return element
        }
    }

    func id(of element: AXUIElement) -> CGWindowID? { state.withLock { $0?.ids[element] } }

    func store(_ element: AXUIElement, for id: CGWindowID) {
        let (session, evicted) =
            state.withLock { current in
                current?.store(
                    element, for: id, capacity: policy.windowCacheCapacity,
                    observing: Result { () throws(DomainError<WindowServerReason>) in
                        try AXObserverSession(pid: pid, detachTimeout: policy.observerDetachTimeout) { [weak self] element, _, _ in self?.remove(element) }
                    })
            } ?? (nil, [])
        evicted.forEach { evicted in session?.removeNotification(.uiElementDestroyed, for: evicted) }
        session?.addNotification(.uiElementDestroyed, for: element)
    }

    func remove(_ id: CGWindowID) {
        let (element, session) = state.withLock { current in (current?.remove(id), current?.observer?[case: \.success]) }
        _ = element.map { element in session?.removeNotification(.uiElementDestroyed, for: element) }
    }

    @discardableResult func remove(_ element: AXUIElement) -> CGWindowID? {
        let (id, session) = state.withLock { current in (current?.retire(element, capacity: policy.windowCacheCapacity), current?.observer?[case: \.success]) }
        session?.forgetNotification(.uiElementDestroyed, for: element)
        return id
    }

    func invalidate() { state.withLock { current in current.take() }?.observer?[case: \.success]?.invalidate() }
}
