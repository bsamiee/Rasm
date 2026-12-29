package import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
import Concurrency
@unsafe @preconcurrency package import CoreFoundation
import Darwin
import Dispatch
import Foundation
import OrderedCollections
package import Processes
import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

package final class AXObserverSession: Sendable {
    private struct Target: Hashable, Sendable {
        let element: AXUIElement
        let name: NSAccessibility.Notification
    }

    private struct Registration: Sendable {
        enum Phase: Equatable, Sendable {
            case unconfirmed
            case registered
            case retiring(UUID)
        }

        let generation: UUID
        let callback: CallbackRegistry<@Sendable (AXUIElement, CFString, CFDictionary) -> Void>.Registration
        var subscribers: [UUID: UUID]
        var phase = Phase.unconfirmed
    }

    private struct State: Sendable {
        var handlers: [UUID: @Sendable (ElementNotification<AXElementHandle>) -> Void] = [:]
        var targets: [Target: Registration] = [:]

        mutating func unsubscribe(_ id: UUID, from target: Target) -> (answer: AXError, retired: Registration?) {
            switch targets[target]?.subscribers.removeValue(forKey: id) {
            case .some where targets[target]?.subscribers.isEmpty == true:
                targets[target]?.phase = .retiring(id)
                return (.success, targets[target])
            case .some: return (.success, nil)
            case nil where targets[target]?.phase == .retiring(id): return (.success, targets[target])
            case nil: return (.notificationNotRegistered, nil)
            }
        }
    }

    private final class SharedObserver: Sendable {
        private static let callbacks = CallbackRegistry<@Sendable (AXUIElement, CFString, CFDictionary) -> Void>()
        private static let callback: AXObserverCallbackWithInfo = { _, element, notification, info, context in
            autoreleasepool { () -> Void in unsafe SharedObserver.callbacks[context]?(element, notification, info) }
        }

        private let observer: AXObserver
        private let source: RunLoopSource
        private let process: ProcessInstance
        private let retirement: ProcessRequests
        let queue: DispatchSerialQueue
        private let registrationQueueKey = DispatchSpecificKey<Void>()
        private let state = Mutex(State())

        init(process: ProcessInstance, runLoop: CFRunLoop, mode: CFRunLoopMode) throws(AccessibilityError) {
            let created: (AXError, AXObserver?) = written(nil) { observer in unsafe AXObserverCreateWithInfoCallback(process.pid, Self.callback, &observer) }
            observer =
                switch created {
                case (.success, let observer?): observer
                case (.success, nil): throw .malformed
                case (let answer, _): throw .init(answer, process: process.pid)
                }
            self.process = process
            retirement = ProcessRequests(pid: process.pid, identity: process)
            let target: DispatchQueue? =
                switch process.pid {
                case getpid(): .main
                default: nil
                }
            queue = DispatchSerialQueue(label: String(reflecting: Self.self), qos: .userInitiated, target: target)
            source = RunLoopSource(source: AXObserverGetRunLoopSource(observer), runLoop: runLoop, mode: mode)
            queue.setSpecific(key: registrationQueueKey, value: ())
        }

        // --- [DELIVERY]

        private func emit(_ element: AXUIElement, name: CFString, info: CFDictionary, registered target: Target, generation: UUID) {
            let recipients: [UUID: UUID] = state.withLock { state in
                switch state.targets[target] {
                case let registration? where registration.generation == generation: registration.subscribers
                default: [:]
                }
            }
            lazy var notice = ElementNotification(element, name: name, info: info, target: target.element)
            let exited = process.hasExited
            recipients.forEach { id, ticket in
                let handler: (@Sendable (ElementNotification<AXElementHandle>) -> Void)? = state.withLock { state in
                    switch state.targets[target]?.subscribers[id] {
                    case ticket? where !exited: state.handlers[id]
                    default: nil
                    }
                }
                handler?(notice)
            }
        }

        func subscribe(_ id: UUID, handler: @escaping @Sendable (ElementNotification<AXElementHandle>) -> Void) { state.withLock { $0.handlers[id] = handler } }

        // --- [REGISTRATION]

        func register(_ target: Target, for id: UUID) -> AXError {
            @Sendable func watch() -> AXError { add(target, for: id, call: .read) }
            let unavailable = Task.isCancelled || DispatchQueue.getSpecific(key: registrationQueueKey) != nil
            return switch (unavailable, process.pid, Thread.isMainThread) {
            case (true, _, _): .cannotComplete
            case (false, getpid(), true): watch()
            default: queue.sync(execute: watch)
            }
        }

        func change(
            _ names: OrderedSet<NSAccessibility.Notification>, adding additions: Set<NSAccessibility.Notification>, on element: AXUIElement, for id: UUID
        ) -> [NSAccessibility.Notification: AXError] {
            Dictionary(
                uniqueKeysWithValues: names.map { name in
                    let target = Target(element: element, name: name)
                    let answer: AXError =
                        switch (Task.isCancelled, additions.contains(name)) {
                        case (true, _): .cannotComplete
                        case (false, true): add(target, for: id, call: .action)
                        case (false, false): remove(target, for: id)
                        }
                    return (name, answer)
                })
        }

        private func registration(for target: Target, deliveringTo id: UUID) -> (AXError, Registration?) {
            state.withLock { state in
                switch (state.handlers[id], state.targets[target]) {
                case (nil, _): return (.invalidUIElementObserver, nil)
                case (_, let registered?) where !registered.subscribers.isEmpty:
                    let existing = registered.subscribers[id]
                    state.targets[target]?.subscribers[id] = existing ?? UUID()
                    switch (registered.phase, existing) {
                    case (.registered, nil): return (.success, nil)
                    case (.registered, .some): return (.notificationAlreadyRegistered, nil)
                    default: return (.success, registered)
                    }
                default:
                    let generation = UUID()
                    let callback = Self.callbacks.register { [weak self] element, name, info in self?.emit(element, name: name, info: info, registered: target, generation: generation) }
                    let registered = Registration(generation: generation, callback: callback, subscribers: [id: UUID()])
                    state.targets[target] = registered
                    return (.success, registered)
                }
            }
        }

        private func add(_ target: Target, for id: UUID, call: AccessibilityCall) -> AXError {
            let (status, registered): (AXError, Registration?) =
                switch process.hasExited {
                case true: (.invalidUIElementObserver, nil)
                case false where (target.element.actualProcess ?? target.element.process) != process.pid: (.invalidUIElement, nil)
                case false: registration(for: target, deliveringTo: id)
                }
            switch registered {
            case nil: return status
            case let registered?:
                let native = install(target, using: registered, call: call)
                let exited = process.hasExited
                return state.withLock { state in
                    switch state.targets[target] {
                    case let current? where current.generation == registered.generation && !current.subscribers.isEmpty && !exited:
                        switch native {
                        case .success: state.targets[target]?.phase = .registered
                        case .cannotComplete: break
                        case _ where current.subscribers.count == 1 && current.subscribers[id] != nil: state.targets[target] = nil
                        default: state.targets[target]?.subscribers[id] = nil
                        }
                        return current.subscribers[id].map { _ in native } ?? .invalidUIElementObserver
                    default: return .invalidUIElementObserver
                    }
                }
            }
        }

        private func install(_ target: Target, using registered: Registration, call: AccessibilityCall) -> AXError {
            let name = target.name.rawValue as CFString
            func register() -> AXError { send(to: target, call: call) { unsafe AXObserverAddNotification(observer, target.element, name, registered.callback.context) } }
            return switch register() {
            case .notificationAlreadyRegistered:
                switch unregister(target, call: call) {
                case let removal where removal.confirmsNotificationRemoval:
                    switch register() {
                    case .notificationAlreadyRegistered: .cannotComplete
                    case let answer: answer
                    }
                case let error: error
                }
            case let answer: answer
            }
        }

        // --- [REMOVAL]

        private func send(to target: Target, call: AccessibilityCall, _ operation: () -> AXError) -> AXError {
            switch process.hasExited {
            case true: return .invalidUIElementObserver
            case false: do throws(AccessibilityError) { return try ProcessRequests.send(target.element, call: call, until: nil, operation) } catch { return Self.status(for: error) }
            }
        }

        static func status(for error: AccessibilityError) -> AXError {
            switch error.cause {
            case .noSuchProcess, .notOpen: .invalidUIElementObserver
            case .accessibility(let status): status.code
            default: .cannotComplete
            }
        }

        private func unregister(_ target: Target, call: AccessibilityCall) -> AXError {
            send(to: target, call: call) { AXObserverRemoveNotification(observer, target.element, target.name.rawValue as CFString) }
        }

        private func remove(_ target: Target, for id: UUID) -> AXError {
            let removed = state.withLock { $0.unsubscribe(id, from: target) }
            removed.retired?.callback.cancel()
            return removed.retired.map { detach(target, generation: $0.generation) } ?? removed.answer
        }

        private func detach(_ target: Target, generation: UUID) -> AXError {
            let answer: AXError =
                switch state.withLock({ $0.targets[target]?.generation }) {
                case generation?: unregister(target, call: .action)
                default: .notificationNotRegistered
                }
            switch answer.confirmsNotificationRemoval || process.hasExited {
            case true: discard(target, generation: generation)
            case false: break
            }
            return answer
        }

        private func discard(_ target: Target, generation: UUID) {
            state.withLock { state in
                switch (state.targets[target]?.generation, state.targets[target]?.subscribers.isEmpty) {
                case (generation?, true?): state.targets[target] = nil
                default: ()
                }
            }
        }

        private func retire(_ registrations: [(target: Target, generation: UUID)], on object: ObjectIdentifier, timeout: Duration?, startingAt start: ContinuousClock.Instant) async {
            defer { registrations.forEach { discard($0.target, generation: $0.generation) } }
            _ = try? await retirement.perform(
                ignoringCircuit: true, call: .action, timeout: timeout, executor: queue, object: object, startingAt: start, preservingPartialReplies: true, mapping: { $0 }, observing: { $0 },
                operation: { [self] () throws(AccessibilityError) in registrations.forEach { _ = detach($0.target, generation: $0.generation) } })
        }

        func release(_ id: UUID, timeout: Duration?, completion: @escaping @Sendable () -> Void) {
            let (handler, retired) = state.withLock { state in
                let handler = state.handlers.removeValue(forKey: id)
                let retired = Array(state.targets.keys).compactMap { target in state.unsubscribe(id, from: target).retired.map { (target, $0) } }
                return (handler, retired)
            }
            let removals = withExtendedLifetime(handler) {
                retired.map { target, registration in
                    registration.callback.cancel()
                    return (target: target, generation: registration.generation)
                }
            }
            let retiring: Task<Void, Never>? =
                switch removals.isEmpty {
                case true: nil
                case false:
                    Task.detached { [self, start = retirement.currentInstant(), targets = Dictionary(grouping: removals, by: { ObjectIdentifier($0.target.element) })] in
                        await withDiscardingTaskGroup { group in
                            targets.forEach { object, registrations in group.addTask { await self.retire(registrations, on: object, timeout: timeout, startingAt: start) } }
                        }
                        completion()
                    }
                }
            switch retiring {
            case nil: completion()
            case .some: ()
            }
        }
    }

    private struct ObserverKey: Hashable, Sendable {
        let process: ProcessInstance
        let loop: ObjectIdentifier
        let mode: String
    }

    private struct PoolEntry: Sendable {
        weak var observer: SharedObserver?
        var starting: Deferred<SharedObserver, AccessibilityError>?
    }

    private struct Subscription: Sendable {
        var observer: SharedObserver?
        weak var worker: ProcessRequests?
        var target: (element: AXUIElement, owner: ProcessInstance?, timeout: Duration?)?
        var finish: (@Sendable (AccessibilityError?) -> Void)?
        var unsubscribe: [@Sendable () -> Void] = []
        var ending: Result<Void, AccessibilityError>?
    }

    private static let thread = DedicatedRunLoopThread(name: "Accessibility observation")
    private static let pool = Mutex<[ObserverKey: PoolEntry]>([:])
    private let subscription: Mutex<Subscription>
    let detached = Deferred<Void, Never>()
    private let id = UUID()

    package init(
        process: ProcessInstance, runLoop: CFRunLoop? = nil, mode: CFRunLoopMode = .commonModes, handler: @escaping @Sendable (ElementNotification<AXElementHandle>) -> Void
    ) throws(AccessibilityError) {
        try process.requireLiving()
        let observer = try Self.observer(for: process, runLoop: runLoop ?? Self.thread.runLoop, mode: mode)
        try process.requireLiving()
        subscription = Mutex(Subscription(observer: observer))
        observer.subscribe(id, handler: handler)
    }

    deinit { invalidate() }

    var ending: Result<Void, AccessibilityError>? { subscription.withLock(\.ending) }

    // --- [OBSERVER_POOL]

    private static func observer(for process: ProcessInstance, runLoop: CFRunLoop, mode: CFRunLoopMode) throws(AccessibilityError) -> SharedObserver {
        let source = ObserverKey(process: process, loop: ObjectIdentifier(runLoop), mode: mode.rawValue as String)
        let starting = Deferred<SharedObserver, AccessibilityError>()
        let resident = pool.withLock { pool in
            let resident = (pool[source]?.observer, pool[source]?.starting)
            switch resident {
            case (nil, nil):
                pool = pool.filter { $0.value.starting != nil || $0.value.observer != nil }
                pool[source] = PoolEntry(starting: starting)
            default: break
            }
            return resident
        }
        switch resident {
        case (let observer?, _): return observer
        case (nil, let pending?): return try pending.wait().get()
        case (nil, nil):
            let created = Result { () throws(AccessibilityError) in try SharedObserver(process: process, runLoop: runLoop, mode: mode) }
            pool.withLock { pool in
                pool[source] =
                    switch created {
                    case .success(let observer): PoolEntry(observer: observer)
                    case .failure: nil
                    }
            }
            starting.resolve(with: created)
            return try created.get()
        }
    }

    // --- [REGISTRATION]

    @discardableResult package func addNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) -> AXError {
        let observer: SharedObserver? = subscription.withLock { current in
            switch current.target {
            case nil: current.observer
            case .some: nil
            }
        }
        return observer?.register(Target(element: element, name: notification), for: id) ?? .invalidUIElementObserver
    }

    @concurrent package func changeNotifications(
        adding additions: [NSAccessibility.Notification] = [], removing removals: [NSAccessibility.Notification] = []
    ) async -> [NSAccessibility.Notification: AXError] {
        let names = OrderedSet(removals).union(additions)
        let (observer, worker, target) = subscription.withLock { ($0.observer, $0.worker, $0.target) }
        switch (names.isEmpty, observer, worker, target) {
        case (true, _, _, _): return [:]
        case (false, let observer?, let worker?, let target?):
            do throws(AccessibilityError) {
                return try await worker.perform(
                    call: .action, timeout: target.timeout, executor: observer.queue, object: ObjectIdentifier(target.element), owner: target.owner, preservingPartialReplies: true, mapping: { $0 },
                    observing: { $0 }, operation: { [id] () throws(AccessibilityError) in observer.change(names, adding: Set(additions), on: target.element, for: id) })
            } catch {
                let status = SharedObserver.status(for: error)
                return Dictionary(uniqueKeysWithValues: names.map { ($0, status) })
            }
        default: return Dictionary(uniqueKeysWithValues: names.map { ($0, .invalidUIElementObserver) })
        }
    }

    // --- [LIFETIME]

    fileprivate func observeLifetime(
        of worker: ProcessRequests, on target: AXUIElement, owner: ProcessRequests?, timeout: Duration?, ending: @escaping @Sendable (AccessibilityError?) -> Void
    ) throws(AccessibilityError) {
        subscription.withLock { ($0.worker, $0.target, $0.finish) = (worker, (target, owner?.identity, timeout), ending) }
        func follow(_ process: ProcessRequests) throws(AccessibilityError) {
            let unsubscribe = try process.onClose(joining: detached) { [weak self] reason in self?.invalidate(throwing: reason) }
            let retired = subscription.withLock { current in
                switch current.ending {
                case nil: current.unsubscribe.append(unsubscribe)
                case .some: break
                }
                return current.ending
            }
            switch retired {
            case let result?:
                unsubscribe()
                try result.get()
            case nil: ()
            }
        }
        try follow(worker)
        switch owner {
        case let owner? where owner !== worker: try follow(owner)
        default: ()
        }
    }

    @discardableResult package func invalidate(throwing failure: AccessibilityError? = nil) -> Bool {
        let closed = subscription.withLock { current in
            let ending = current.ending ?? failure.map(Result.failure) ?? .success(())
            return exchange(&current, with: Subscription(ending: ending))
        }
        let timeout = closed.worker?.policy.cleanupTimeout(for: closed.target?.timeout)
        closed.observer?.release(id, timeout: timeout) { [detached, unsubscribe = closed.unsubscribe] in
            detached.resolve()
            unsubscribe.forEach { $0() }
        }
        closed.finish?(failure)
        return closed.observer != nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessRequests {
    package func observe(
        on element: AXUIElement? = nil, owner: ProcessRequests? = nil, timeout: Duration? = nil, runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)? = nil,
        ending: @escaping @Sendable (AccessibilityError?) -> Void = { _ in }, handler: @escaping @Sendable (ElementNotification<AXElementHandle>) -> Void
    ) async throws(AccessibilityError) -> AXObserverSession {
        let process: ProcessInstance =
            switch identity {
            case let process?: process
            case nil: throw .unsupported
            }
        let observer = try await perform(timeout: timeout) { () throws(AccessibilityError) in
            try AXObserverSession(process: process, runLoop: runLoop?.loop, mode: runLoop?.mode ?? .commonModes, handler: handler)
        }
        try observer.observeLifetime(of: self, on: element ?? application, owner: owner, timeout: timeout, ending: ending)
        return observer
    }
}
