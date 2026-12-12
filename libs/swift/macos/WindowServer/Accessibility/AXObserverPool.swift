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
        let registrations: Registrations
        private let source: RunLoopSource
        private let thread: DedicatedRunLoopThread?

        private static let callback: AXObserverCallbackWithInfo = { _, element, notification, info, context in
            unsafe AXObserverSession.handlers[context]?(
                element, NSAccessibility.Notification(rawValue: notification as String),
                Dictionary(uniqueKeysWithValues: (info as? [String: Any] ?? [:]).map { key, value in (NSAccessibility.NotificationUserInfoKey(rawValue: key), value) }))
        }

        init(pid: pid_t, runLoop: CFRunLoop?) throws(DomainError<WindowServerReason>) {
            let created: (AXError, AXObserver?) = written(nil) { observer in unsafe AXObserverCreateWithInfoCallback(pid, Self.callback, &observer) }
            let observer =
                switch created {
                case (.success, let observer?): observer
                case (let status, _): throw DomainError<WindowServerReason>(status, subject: "AXObserverCreateWithInfoCallback(\(pid))")
                }
            let (loop, thread): (CFRunLoop, DedicatedRunLoopThread?) =
                switch runLoop {
                case let loop?: (loop, nil)
                case nil:
                    {
                        let started = DedicatedRunLoopThread(name: "Accessibility.observer.\(pid)")
                        return (started.runLoop, started)
                    }()
                }
            self.thread = thread
            registrations = Registrations(observer: observer, pid: pid)
            source = RunLoopSource(source: AXObserverGetRunLoopSource(observer), runLoop: loop)
        }

        deinit { thread?.stop() }
    }

    private final class Registrations: Sendable {
        let delivery: Delivery
        private let queue: DispatchQueue
        private let observer: AXObserver

        init(observer: AXObserver, pid: pid_t) {
            self.observer = observer
            queue = DispatchQueue(label: "Accessibility.registration.\(pid)")
            delivery = Delivery(pid: pid)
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

        func remove(_ target: Target, for id: UUID, by deadline: ContinuousClock.Instant) -> AXError { queue.sync { removeSubscriber(id, from: target, by: deadline) } }

        func retire(_ target: Target, for id: UUID, by deadline: ContinuousClock.Instant) {
            let context = delivery.state.withLock { $0.targets[target]?.context }
            queue.async { [self] in
                switch delivery.state.withLock({ $0.targets[target]?.context }) {
                case let held? where held === context: _ = removeSubscriber(id, from: target, by: deadline)
                case .some, nil: break
                }
            }
        }

        private func removeSubscriber(_ id: UUID, from target: Target, by deadline: ContinuousClock.Instant) -> AXError {
            let ownership = delivery.state.withLock { current in
                let removed = current.targets[target]?.subscribers.remove(id)
                return (removed, current.targets[target]?.subscribers.isEmpty)
            }
            let answer: AXError
            switch ownership {
            case (.some, false?): answer = .success
            case (_, true?):
                let remaining = Float(ContinuousClock.now.duration(to: deadline) / .seconds(1))
                answer = remaining > 0 ? detach(target, timeout: remaining) : .cannotComplete
            case (.some, nil), (nil, false?), (nil, nil): answer = .notificationNotRegistered
            }
            switch answer {
            case .success where ownership.1 == true, .notificationNotRegistered, .invalidUIElement, .invalidUIElementObserver:
                delivery.state.withLock { current in current.targets[target] = current.targets[target]?.subscribers.isEmpty == true ? nil : current.targets[target] }
            default: break
            }
            return answer
        }

        private func detach(_ target: Target, timeout: Float) -> AXError {
            switch AXUIElementSetMessagingTimeout(target.element, timeout) {
            case .success: AXObserverRemoveNotification(observer, target.element, target.name.rawValue as CFString)
            case let refused: refused
            }
        }

        func release(_ id: UUID, by deadline: ContinuousClock.Instant) {
            let targets = delivery.state.withLock { current in
                current.subscribers.removeValue(forKey: id).map { _ in current.targets.filter { _, held in held.subscribers.contains(id) }.map(\.key) } ?? []
            }
            queue.async { [self] in targets.forEach { target in _ = removeSubscriber(id, from: target, by: deadline) } }
        }
    }

    private static let pool = Mutex<[ProcessInstance: Pooled]>([:])
    private let shared: Mutex<Shared?>
    private let detachTimeout: Duration
    private let id = UUID()

    // --- [INITIALIZATION]

    package init(
        pid: pid_t, runLoop: CFRunLoop? = nil, detachTimeout: Duration = AXWorkerPolicy.default.observerDetachTimeout,
        handler: @escaping @Sendable (AXUIElement, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void
    ) throws(DomainError<WindowServerReason>) {
        let observer =
            switch runLoop {
            case let runLoop?: try Shared(pid: pid, runLoop: runLoop)
            case nil: try Self.pooledObserver(pid: pid)
            }
        shared = Mutex(observer)
        self.detachTimeout = detachTimeout
        observer.registrations.delivery.state.withLock { current in current.subscribers[id] = handler }
    }

    deinit { invalidate() }

    private static func pooledObserver(pid: pid_t) throws(DomainError<WindowServerReason>) -> Shared {
        let process = try DomainError<WindowServerReason>.catching(subject: "pid \(pid)", as: { _ in .noSuchProcess }) { try ProcessInstance(of: pid) }
        let observer: Shared
        switch pool.withLock({ observers in observers[process]?.observer }) {
        case let held?: observer = held
        case nil:
            let started = try Shared(pid: pid, runLoop: nil)
            observer = pool.withLock { observers in
                observers = observers.filter { _, pooled in pooled.observer != nil }
                let selected = observers[process]?.observer ?? started
                observers[process] = Pooled(observer: selected)
                return selected
            }
        }
        return switch process.hasExited {
        case false: observer
        case true: throw .init(subject: "AX observer for \(process)", reason: .noSuchProcess)
        }
    }

    // --- [OPERATIONS]

    @discardableResult package func addNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) -> AXError {
        shared.withLock { $0?.registrations }?.add(Target(element: element, name: notification), for: id) ?? .invalidUIElementObserver
    }

    @discardableResult package func removeNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) -> AXError {
        shared.withLock { $0?.registrations }?.remove(Target(element: element, name: notification), for: id, by: ContinuousClock.now + detachTimeout) ?? .invalidUIElementObserver
    }

    func retireNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) {
        shared.withLock { $0?.registrations }?.retire(Target(element: element, name: notification), for: id, by: ContinuousClock.now + detachTimeout)
    }

    func register(_ notifications: [NSAccessibility.Notification]) throws(DomainError<WindowServerReason>) -> @Sendable () -> Void {
        let registrations = shared.withLock { $0?.registrations }
        let answers = notifications.lazy.map { [id] notification in
            (notification, registrations.map { $0.add(Target(element: $0.delivery.application, name: notification), for: id) } ?? .invalidUIElementObserver)
        }
        switch answers.first(where: { _, answer in answer != .success && answer != .notificationAlreadyRegistered }) {
        case nil: return invalidate
        case let (notification, answer)?:
            invalidate()
            throw DomainError<WindowServerReason>(answer, subject: "AXObserverAddNotification(\(notification.rawValue))")
        }
    }

    package func invalidate() { shared.withLock { $0.take() }?.registrations.release(id, by: ContinuousClock.now + detachTimeout) }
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
        evicted.forEach { evicted in session?.retireNotification(.uiElementDestroyed, for: evicted) }
        let tracked = session?.addNotification(.uiElementDestroyed, for: element)
        _ = (tracked == .success || tracked == .notificationAlreadyRegistered ? nil : id).map { id in state.withLock { current in _ = current?.ids[element] == id ? current?.remove(id) : nil } }
    }

    func remove(_ id: CGWindowID) {
        let (element, session) = state.withLock { current in (current?.remove(id), current?.observer?.session) }
        _ = element.map { element in session?.retireNotification(.uiElementDestroyed, for: element) }
    }

    @discardableResult func remove(_ element: AXUIElement) -> CGWindowID? {
        let (id, session) = state.withLock { current in (current?.retire(element, capacity: policy.windowCacheCapacity), current?.observer?.session) }
        session?.retireNotification(.uiElementDestroyed, for: element)
        return id
    }

    func invalidate() { state.withLock { current in current.take() }?.observer?.session?.invalidate() }
}
