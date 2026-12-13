internal import Encoding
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
        let generation: UUID
        let context: CallbackRegistry<@Sendable (AXUIElement, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void>.Registration
        var subscribers: Set<UUID>
        var answer: AXError
        var retryTimeout: Duration?

        var installed: Bool { answer == .success || answer == .notificationAlreadyRegistered }
    }

    private final class Delivery: Sendable {
        struct State: Sendable {
            var subscribers: [UUID: @Sendable (AXUIElement, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void] = [:]
            var targets: OrderedDictionary<Target, Registration> = [:]
            var retryScheduled = false

            mutating func unsubscribe(_ id: UUID, from target: Target) -> (orphan: UUID?, answer: AXError) {
                let removed = targets[target]?.subscribers.remove(id)
                return switch (removed, targets[target]) {
                case (.some, let held?) where held.subscribers.isEmpty: (held.generation, .success)
                case (nil, let held?) where held.subscribers.isEmpty: (nil, .cannotComplete)
                case (.some, _): (nil, .success)
                case (nil, _): (nil, .notificationNotRegistered)
                }
            }
        }

        let state = Mutex(State())
        let application: AXUIElement

        init(pid: pid_t) { application = AXUIElementCreateApplication(pid) }

        func emit(for target: Target, generation: UUID, _ element: AXUIElement, _ name: NSAccessibility.Notification, _ fields: [NSAccessibility.NotificationUserInfoKey: Any]) {
            let recipients = state.withLock { current in current.targets[target].flatMap { held in held.generation == generation ? held.subscribers : nil } ?? [] }
            recipients.forEach { id in
                let handler = state.withLock { current in current.targets[target].flatMap { held in held.generation == generation && held.subscribers.contains(id) ? current.subscribers[id] : nil } }
                handler?(element, name, fields)
            }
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

        init(process: ProcessInstance, runLoop: CFRunLoop?) throws(WindowServerError) {
            let pid = process.pid
            let created: (AXError, AXObserver?) = written(nil) { observer in unsafe AXObserverCreateWithInfoCallback(pid, Self.callback, &observer) }
            let observer =
                switch created {
                case (.success, let observer?): observer
                case (let status, _): throw WindowServerError(status, subject: "AXObserverCreateWithInfoCallback(\(pid))")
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
            registrations = Registrations(observer: observer, process: process)
            source = RunLoopSource(source: AXObserverGetRunLoopSource(observer), runLoop: loop)
        }

        deinit { thread?.stop() }
    }

    private final class Registrations: Sendable {
        private enum Addition {
            case answer(AXError)
            case add(Registration)
            case detach(UUID)
        }

        let delivery: Delivery
        private let queue: DispatchQueue
        private let observer: AXObserver
        private let process: ProcessInstance

        init(observer: AXObserver, process: ProcessInstance) {
            self.observer = observer
            self.process = process
            queue = DispatchQueue(label: "Accessibility.registration.\(process.pid)")
            delivery = Delivery(pid: process.pid)
        }

        func add(_ target: Target, for id: UUID, by deadline: ContinuousClock.Instant) -> AXError { queue.sync { install(target, for: id, by: deadline) } }

        private func install(_ target: Target, for id: UUID, by deadline: ContinuousClock.Instant) -> AXError {
            let pending: Addition =
                process.hasExited
                ? .answer(.invalidUIElementObserver)
                : delivery.state.withLock { current -> Addition in
                    switch (current.subscribers[id], current.targets[target]) {
                    case (nil, _): return .answer(.invalidUIElementObserver)
                    case (_?, let held?) where held.subscribers.isEmpty: return .detach(held.generation)
                    case (_?, let held?):
                        current.targets[target]?.subscribers.insert(id)
                        return held.installed ? .answer(.notificationAlreadyRegistered) : .add(held)
                    case (_?, nil):
                        let generation = UUID()
                        let context = AXObserverSession.handlers.register { [weak delivery] element, name, fields in delivery?.emit(for: target, generation: generation, element, name, fields) }
                        let registration = Registration(generation: generation, context: context, subscribers: [id], answer: .cannotComplete)
                        current.targets[target] = registration
                        return .add(registration)
                    }
                }
            switch pending {
            case .answer(let answer): return answer
            case .detach(let generation):
                let detached = detach(target, generation: generation, by: deadline)
                return detached.retry ? detached.answer : install(target, for: id, by: deadline)
            case .add(let held):
                let answer = unsafe AXObserverAddNotification(observer, target.element, target.name.rawValue as CFString, held.context.context)
                return delivery.state.withLock { current in
                    switch answer {
                    case .success, .notificationAlreadyRegistered, .cannotComplete: current.targets[target]?.answer = answer
                    default: current.targets[target] = nil
                    }
                    return current.subscribers[id] == nil ? .invalidUIElementObserver : answer
                }
            }
        }

        func remove(_ target: Target, for id: UUID, within timeout: Duration) -> AXError {
            let deadline = ContinuousClock.now + timeout
            return queue.sync {
                let removed = delivery.state.withLock { current in
                    let removed = current.unsubscribe(id, from: target)
                    return (orphan: removed.answer == .cannotComplete ? current.targets[target]?.generation : removed.orphan, answer: removed.answer)
                }
                return removed.orphan.map { generation in detach(target, generation: generation, by: deadline, timeout: timeout).answer } ?? removed.answer
            }
        }

        func retire(_ target: Target, for id: UUID, within timeout: Duration) {
            let deadline = ContinuousClock.now + timeout
            let orphan = delivery.state.withLock { $0.unsubscribe(id, from: target).orphan }
            _ = orphan.map { generation in queue.async { [weak self] in _ = self?.detach(target, generation: generation, by: deadline, timeout: timeout) } }
        }

        private func scheduleCleanup() {
            let deadline = delivery.state.withLock { current -> DispatchTime? in
                switch current.targets.values.first(where: { $0.retryTimeout != nil }) {
                case .some where !current.retryScheduled:
                    current.retryScheduled = true
                    return .now() + AXWorkerPolicy.default.circuitBreakerCooldown / .seconds(1)
                default: return nil
                }
            }
            deadline.map { deadline in queue.asyncAfter(deadline: deadline) { [weak self] in self?.retryCleanup() } }
        }

        private func retryCleanup() {
            let next = delivery.state.withLock { current in
                current.retryScheduled = false
                return current.targets.first { $0.value.retryTimeout != nil }
            }
            _ = next.flatMap { target, held in held.retryTimeout.map { timeout in detach(target, generation: held.generation, by: ContinuousClock.now + timeout, timeout: timeout) } }
            scheduleCleanup()
        }

        private func detach(
            _ target: Target, generation: UUID, by deadline: ContinuousClock.Instant, timeout: Duration = AXWorkerPolicy.default.observerDetachTimeout
        ) -> (answer: AXError, retry: Bool) {
            switch delivery.state.withLock({ $0.targets[target] }) {
            case let held? where held.generation == generation && held.subscribers.isEmpty: break
            default: return (.notificationNotRegistered, false)
            }
            let remaining = Float(ContinuousClock.now.duration(to: deadline) / .seconds(1))
            let answer: AXError =
                switch (process.hasExited, remaining) {
                case (true, _): .invalidUIElementObserver
                case (false, ...0): .cannotComplete
                case (false, _):
                    switch AXUIElementSetMessagingTimeout(target.element, remaining) {
                    case .success: AXObserverRemoveNotification(observer, target.element, target.name.rawValue as CFString)
                    case let refused: refused
                    }
                }
            switch answer {
            case .success, .notificationNotRegistered, .invalidUIElement, .invalidUIElementObserver:
                delivery.state.withLock { current in current.targets[target] = nil }
                return (answer, false)
            default:
                delivery.state.withLock { current in
                    var held = current.targets.removeValue(forKey: target)
                    held?.retryTimeout = timeout > .zero ? timeout : AXWorkerPolicy.default.observerDetachTimeout
                    current.targets[target] = held
                }
                scheduleCleanup()
                return (answer, true)
            }
        }

        func release(_ id: UUID, within timeout: Duration) {
            let deadline = ContinuousClock.now + timeout
            let orphans = delivery.state.withLock { current in
                _ = current.subscribers.removeValue(forKey: id)
                let targets = current.targets.keys
                return targets.compactMap { target in current.unsubscribe(id, from: target).orphan.map { (target, $0) } }
            }
            queue.async { [weak self] in orphans.forEach { target, generation in _ = self?.detach(target, generation: generation, by: deadline, timeout: timeout) } }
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
    ) throws(WindowServerError) {
        let process = try WindowServerError.catching(subject: "pid \(pid)", as: { _ in .noSuchProcess }) { try ProcessInstance(of: pid) }
        let observer = try process.read(exited: WindowServerError(subject: "AX observer for \(process)", reason: .noSuchProcess)) { () throws(WindowServerError) in
            switch runLoop {
            case let runLoop?: try Shared(process: process, runLoop: runLoop)
            case nil: try Self.pooledObserver(for: process)
            }
        }
        shared = Mutex(observer)
        self.detachTimeout = detachTimeout
        observer.registrations.delivery.state.withLock { current in current.subscribers[id] = handler }
    }

    deinit { invalidate() }

    private static func pooledObserver(for process: ProcessInstance) throws(WindowServerError) -> Shared {
        switch pool.withLock({ observers in observers[process]?.observer }) {
        case let held?: return held
        case nil:
            let started = try Shared(process: process, runLoop: nil)
            return pool.withLock { observers in
                observers = observers.filter { _, pooled in pooled.observer != nil }
                let selected = observers[process]?.observer ?? started
                observers[process] = Pooled(observer: selected)
                return selected
            }
        }
    }

    // --- [OPERATIONS]

    @discardableResult package func addNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) -> AXError {
        shared.withLock { $0?.registrations }?.add(Target(element: element, name: notification), for: id, by: ContinuousClock.now + detachTimeout) ?? .invalidUIElementObserver
    }

    @discardableResult package func removeNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) -> AXError {
        shared.withLock { $0?.registrations }?.remove(Target(element: element, name: notification), for: id, within: detachTimeout) ?? .invalidUIElementObserver
    }

    func retireNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) {
        shared.withLock { $0?.registrations }?.retire(Target(element: element, name: notification), for: id, within: detachTimeout)
    }

    func register(_ notifications: [NSAccessibility.Notification]) throws(WindowServerError) -> @Sendable () -> Void {
        let registrations = shared.withLock { $0?.registrations }
        let answers = notifications.lazy.map { [id, detachTimeout] notification in
            (notification, registrations.map { $0.add(Target(element: $0.delivery.application, name: notification), for: id, by: ContinuousClock.now + detachTimeout) } ?? .invalidUIElementObserver)
        }
        switch answers.first(where: { _, answer in answer != .success && answer != .notificationAlreadyRegistered }) {
        case nil: return invalidate
        case let (notification, answer)?:
            invalidate()
            throw WindowServerError(answer, subject: "AXObserverAddNotification(\(notification.rawValue))")
        }
    }

    package func invalidate() { shared.withLock { $0.take() }?.registrations.release(id, within: detachTimeout) }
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
            _ element: AXUIElement, for id: CGWindowID, capacity: Int, retryAfter: Duration, observing observe: @autoclosure () -> Result<AXObserverSession, WindowServerError>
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
        let session = state.withLock { current in
            let stored = current?.store(
                element, for: id, capacity: policy.windowCacheCapacity, retryAfter: policy.circuitBreakerCooldown,
                observing: Result { () throws(WindowServerError) in try AXObserverSession(pid: pid, detachTimeout: policy.observerDetachTimeout) { [weak self] element, _, _ in self?.remove(element) }
                })
            stored?.evicted.forEach { evicted in stored?.session?.retireNotification(.uiElementDestroyed, for: evicted) }
            return stored?.session
        }
        let tracked = session?.addNotification(.uiElementDestroyed, for: element)
        state.withLock { current in
            switch (current?.ids[element], tracked) {
            case (nil, _): session?.retireNotification(.uiElementDestroyed, for: element)
            case (.some, .success), (.some, .notificationAlreadyRegistered): break
            case (let held?, _) where held == id:
                _ = current?.remove(id)
                session?.retireNotification(.uiElementDestroyed, for: element)
            case (.some, _): break
            }
        }
    }

    func remove(_ id: CGWindowID) {
        state.withLock { current in
            let element = current?.remove(id)
            _ = element.map { element in current?.observer?.session?.retireNotification(.uiElementDestroyed, for: element) }
        }
    }

    @discardableResult func remove(_ element: AXUIElement) -> CGWindowID? {
        state.withLock { current in
            let id = current?.retire(element, capacity: policy.windowCacheCapacity)
            current?.observer?.session?.retireNotification(.uiElementDestroyed, for: element)
            return id
        }
    }

    func invalidate() { state.withLock { current in current.take() }?.observer?.session?.invalidate() }
}
