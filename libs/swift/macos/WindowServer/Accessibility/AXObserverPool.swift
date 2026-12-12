package import Encoding
package import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import Concurrency
@unsafe @preconcurrency package import CoreFoundation
internal import CoreGraphics
internal import Dispatch
internal import Foundation
internal import OrderedCollections
internal import Processes
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

package final class AXObserverSession: Sendable {
    // --- [STATE]

    private static let handlers = CallbackRegistry<@Sendable (AXUIElement, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void>()

    private struct Target: Hashable, Sendable {
        let element: AXUIElement
        let name: NSAccessibility.Notification
    }

    private struct Registration: Sendable {
        let context: CallbackRegistry<@Sendable (AXUIElement, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void>.Registration
        var subscribers: Set<UUID>
        var answer: AXError

        var installed: Bool { answer == .success || answer == .notificationAlreadyRegistered }
    }

    private final class Delivery: Sendable {
        struct State: Sendable {
            var subscribers: [UUID: @Sendable (AXUIElement, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void] = [:]
            var targets: [Target: Registration] = [:]
        }

        let state = Mutex(State())
        let application: AXUIElement

        init(pid: pid_t) { application = AXUIElementCreateApplication(pid) }

        func emit(for target: Target, _ element: AXUIElement, _ name: NSAccessibility.Notification, _ fields: [NSAccessibility.NotificationUserInfoKey: Any]) {
            let handlers = state.withLock { current in current.targets[target]?.subscribers.compactMap { id in current.subscribers[id] } ?? [] }
            handlers.forEach { handler in handler(element, name, fields) }
        }
    }

    private struct Pooled: Sendable { weak var observer: Shared? }

    private final class Shared: Sendable {
        let delivery: Delivery
        let queue: DispatchQueue

        private static let callback: AXObserverCallbackWithInfo = { _, element, notification, info, context in
            unsafe AXObserverSession.handlers[context]?(element, NSAccessibility.Notification(rawValue: notification as String), info as? [NSAccessibility.NotificationUserInfoKey: Any] ?? [:])
        }

        private let source: RunLoopSource
        private let observer: AXObserver
        private let detachTimeout: Duration
        private let thread: DedicatedRunLoopThread?

        init(pid: pid_t, runLoop: CFRunLoop?, detachTimeout: Duration) throws(DomainError<WindowServerReason>) {
            let thread = runLoop == nil ? DedicatedRunLoopThread(name: "Accessibility.observer.\(pid)") : nil
            let created: (AXError, AXObserver?) = written(nil) { observer in unsafe AXObserverCreateWithInfoCallback(pid, Self.callback, &observer) }
            let (loop, observer): (CFRunLoop, AXObserver) =
                switch (runLoop ?? thread?.runLoop, created) {
                case let (loop?, (.success, observer?)): (loop, observer)
                case (nil, _): throw DomainError<WindowServerReason>(subject: "AXObserverRunLoop(\(pid))", reason: .notOpen)
                case let (_, (status, _)): throw DomainError<WindowServerReason>(status, subject: "AXObserverCreateWithInfoCallback(\(pid))")
                }
            (self.observer, self.detachTimeout, self.thread) = (observer, detachTimeout, thread)
            queue = DispatchQueue(label: "Accessibility.registration.\(pid)")
            delivery = Delivery(pid: pid)
            source = RunLoopSource(source: AXObserverGetRunLoopSource(observer), runLoop: loop)
        }

        deinit {
            thread?.stop()
            let (observer, deadline) = (observer, ContinuousClock.now + detachTimeout)
            let targets = delivery.state.withLock { current in exchange(&current.targets, with: [:]) }
            queue.async {
                targets.prefix { _ in ContinuousClock.now < deadline }.forEach { target, held in
                    held.context.cancel()
                    _ = AXObserverRemoveNotification(observer, target.element, target.name.rawValue as CFString)
                }
            }
        }

        func add(_ target: Target, for id: UUID) -> AXError {
            queue.sync {
                let pending = delivery.state.withLock {
                    current -> (context: CallbackRegistry<@Sendable (AXUIElement, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void>.Registration?, answer: AXError)
                    in
                    switch (current.subscribers[id], current.targets[target]) {
                    case (nil, _): return (nil, .invalidUIElementObserver)
                    case let (_?, held?) where held.installed && !held.subscribers.isEmpty:
                        current.targets[target]?.subscribers.insert(id)
                        return (nil, .notificationAlreadyRegistered)
                    case (_?, let held?):
                        current.targets[target]?.subscribers.insert(id)
                        return (held.context, held.answer)
                    case (_?, nil):
                        let context = AXObserverSession.handlers.register { [weak delivery] element, name, fields in delivery?.emit(for: target, element, name, fields) }
                        current.targets[target] = Registration(context: context, subscribers: [id], answer: .cannotComplete)
                        return (context, .cannotComplete)
                    }
                }
                switch pending.context {
                case nil: return pending.answer
                case let context?:
                    let answer = unsafe AXObserverAddNotification(observer, target.element, target.name.rawValue as CFString, context.context)
                    return delivery.state.withLock { current in
                        switch (answer, current.targets[target]?.context === context) {
                        case (.success, true), (.notificationAlreadyRegistered, true), (.cannotComplete, true): current.targets[target]?.answer = answer
                        case (_, true): current.targets[target] = nil
                        case (_, false): return .invalidUIElement
                        }
                        return current.subscribers[id] == nil ? .invalidUIElementObserver : answer
                    }
                }
            }
        }

        func remove(_ target: Target, for id: UUID) -> AXError { queue.sync { removeSubscriber(id, from: target) } }

        func retire(_ target: Target, for id: UUID) {
            let context = delivery.state.withLock { $0.targets[target]?.context }
            queue.async { [self] in
                switch delivery.state.withLock({ $0.targets[target]?.context }) {
                case let held? where held === context: _ = removeSubscriber(id, from: target)
                case .some, nil: break
                }
            }
        }

        private func removeSubscriber(_ id: UUID, from target: Target) -> AXError {
            let ownership = delivery.state.withLock { current in
                let removed = current.targets[target]?.subscribers.remove(id)
                return (removed, current.targets[target]?.subscribers.isEmpty)
            }
            let answer: AXError =
                switch ownership {
                case (.some, false?): .success
                case (.some, true?): AXObserverRemoveNotification(observer, target.element, target.name.rawValue as CFString)
                case (nil, true?): AXObserverRemoveNotification(observer, target.element, target.name.rawValue as CFString)
                case (.some, nil), (nil, false?), (nil, nil): .notificationNotRegistered
                }
            switch answer {
            case .success where ownership.1 == true, .notificationNotRegistered, .invalidUIElement, .invalidUIElementObserver:
                delivery.state.withLock { current in current.targets[target] = current.targets[target]?.subscribers.isEmpty == true ? nil : current.targets[target] }
            default: break
            }
            return answer
        }

        func release(_ id: UUID) {
            let targets = delivery.state.withLock { current in
                _ = current.subscribers.removeValue(forKey: id)
                return current.targets.filter { _, held in held.subscribers.contains(id) }.map(\.key)
            }
            queue.async { [self] in targets.forEach { target in _ = removeSubscriber(id, from: target) } }
        }
    }

    private static let pool = Mutex<[ProcessInstance: Pooled]>([:])
    private let shared: Shared
    private let id = UUID()

    // --- [INITIALIZATION]

    package init(
        pid: pid_t, runLoop: CFRunLoop? = nil, detachTimeout: Duration = AXWorkerPolicy.default.observerDetachTimeout,
        handler: @escaping @Sendable (AXUIElement, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void
    ) throws(DomainError<WindowServerReason>) {
        shared =
            switch runLoop {
            case let runLoop?: try Shared(pid: pid, runLoop: runLoop, detachTimeout: detachTimeout)
            case nil:
                try Self.pool.withLock { observers throws(DomainError<WindowServerReason>) -> Shared in
                    let process = try DomainError<WindowServerReason>.catching(subject: "pid \(pid)", as: { _ in .noSuchProcess }) { try ProcessInstance(of: pid) }
                    observers = observers.filter { _, pooled in pooled.observer != nil }
                    switch observers[process]?.observer {
                    case let held? where !process.hasExited: return held
                    case .some, nil:
                        let started = try Shared(pid: pid, runLoop: nil, detachTimeout: detachTimeout)
                        switch process.hasExited {
                        case true: throw .init(subject: "AX observer for \(process)", reason: .noSuchProcess)
                        case false:
                            observers[process] = Pooled(observer: started)
                            return started
                        }
                    }
                }
            }
        shared.delivery.state.withLock { current in current.subscribers[id] = handler }
    }

    deinit { invalidate() }

    // --- [OPERATIONS]

    @discardableResult package func addNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) -> AXError {
        shared.add(Target(element: element, name: notification), for: id)
    }

    @discardableResult package func removeNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) -> AXError {
        shared.remove(Target(element: element, name: notification), for: id)
    }

    func retireNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) { shared.retire(Target(element: element, name: notification), for: id) }

    func register(_ notifications: [NSAccessibility.Notification]) throws(DomainError<WindowServerReason>) -> @Sendable () -> Void {
        let answers = notifications.lazy.map { notification in (notification, self.addNotification(notification, for: self.shared.delivery.application)) }
        switch answers.first(where: { _, answer in answer != .success && answer != .notificationAlreadyRegistered }) {
        case nil: return invalidate
        case let (notification, answer)?:
            invalidate()
            throw DomainError<WindowServerReason>(answer, subject: "AXObserverAddNotification(\(notification.rawValue))")
        }
    }

    package func invalidate() { shared.release(id) }
}

final class AXWindowIdentityCache: Sendable {
    // --- [STATE]

    private enum Observation: Sendable {
        case tracking(AXObserverSession)
        case unavailable(until: ContinuousClock.Instant)

        var session: AXObserverSession? {
            switch self {
            case .tracking(let session): session
            case .unavailable: nil
            }
        }
    }

    private struct State: Sendable {
        var observer: Observation?
        var windows: OrderedDictionary<CGWindowID, AXUIElement> = [:]
        var ids: [AXUIElement: CGWindowID] = [:]
        var destroyed: OrderedDictionary<AXUIElement, CGWindowID> = [:]

        mutating func store(
            _ element: AXUIElement, for id: CGWindowID, capacity: Int, retryAfter: Duration, observing observe: @autoclosure () -> Result<AXObserverSession, DomainError<WindowServerReason>>
        ) -> (session: AXObserverSession?, evicted: [AXUIElement]) {
            let now = ContinuousClock.now
            observer =
                switch observer {
                case let .tracking(session): .tracking(session)
                case let .unavailable(until) where until > now: .unavailable(until: until)
                case .unavailable, nil:
                    switch observe() {
                    case .success(let session): .tracking(session)
                    case .failure: .unavailable(until: now + retryAfter)
                    }
                }
            let replaced = [ids[element], id].compactMap(\.self).compactMap { stale in remove(stale) }
            destroyed[element] = nil
            windows[id] = element
            ids[element] = id
            let overflow = Array(windows.keys.dropLast(capacity)).compactMap { oldest in remove(oldest) }
            return (observer?.session, (replaced + overflow).filter { evicted in evicted != element })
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
                    element, for: id, capacity: policy.windowCacheCapacity, retryAfter: policy.circuitBreakerCooldown,
                    observing: Result { () throws(DomainError<WindowServerReason>) in
                        try AXObserverSession(pid: pid, detachTimeout: policy.observerDetachTimeout) { [weak self] element, _, _ in self?.remove(element) }
                    })
            } ?? (nil, [])
        evicted.forEach { evicted in session?.removeNotification(.uiElementDestroyed, for: evicted) }
        let tracked = session?.addNotification(.uiElementDestroyed, for: element)
        _ = (tracked == .success || tracked == .notificationAlreadyRegistered ? nil : id).map { id in state.withLock { current in _ = current?.ids[element] == id ? current?.remove(id) : nil } }
    }

    func remove(_ id: CGWindowID) {
        let (element, session) = state.withLock { current in (current?.remove(id), current?.observer?.session) }
        _ = element.map { element in session?.removeNotification(.uiElementDestroyed, for: element) }
    }

    @discardableResult func remove(_ element: AXUIElement) -> CGWindowID? {
        let (id, session) = state.withLock { current in (current?.retire(element, capacity: policy.windowCacheCapacity), current?.observer?.session) }
        session?.retireNotification(.uiElementDestroyed, for: element)
        return id
    }

    func invalidate() { state.withLock { current in current.take() }?.observer?.session?.invalidate() }
}
