internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
internal import DequeModule
internal import Dispatch
internal import Encoding
internal import Foundation
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

protocol NativeObserver: Sendable {
    func add(_ name: CFString, on element: AXUIElement, context: UnsafeMutableRawPointer?) -> AXError
    func remove(_ name: CFString, on element: AXUIElement) -> AXError
    func detach() async
}

final class SharedObserver: Sendable {
    final class Pool: Sendable {
        fileprivate struct Key: Hashable, Sendable {
            let process: ProcessInstance
            let loop: ObjectIdentifier?
            let mode: String
        }

        static let shared = Pool()
        private static let thread = DedicatedRunLoopThread.Startup(name: "Accessibility observation")

        private let create: (@Sendable (ProcessInstance, (loop: CFRunLoop, mode: CFRunLoopMode)?) throws(AccessibilityError) -> any NativeObserver)?
        private let observers = Mutex<[Key: (observer: SharedObserver, members: Int)]>([:])

        init(create: (@Sendable (ProcessInstance, (loop: CFRunLoop, mode: CFRunLoopMode)?) throws(AccessibilityError) -> any NativeObserver)? = nil) { self.create = create }

        fileprivate func attach(_ process: ProcessInstance, on runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)?, ready: Deferred<any NativeObserver, AccessibilityError>) {
            let mode: CFRunLoopMode = runLoop?.mode ?? .commonModes
            let attach: @Sendable () -> Void = { [create, requested = create == nil ? nil : runLoop, weak ready] in
                let result = Result<any NativeObserver, AccessibilityError> { () throws(AccessibilityError) in
                    try AccessibilityError.require(ready?.isResolved == false, .cancelled)
                    return switch create {
                    case let create?: try create(process, requested)
                    case nil: try RunLoopObserver(process: process, runLoop: (CFRunLoopGetCurrent(), mode))
                    }
                }
                switch (ready?.resolve(with: result), result) {
                case (let attached, .success(let abandoned)) where attached != true: Task.detached { await abandoned.detach() }
                default: break
                }
            }
            switch runLoop {
            case _ where create != nil: attach()
            case let loop?:
                CFRunLoopPerformBlock(loop.loop, loop.mode.rawValue, attach)
                CFRunLoopWakeUp(loop.loop)
            case nil: Self.thread.perform(attach)
            }
        }

        func join(_ process: ProcessInstance, on runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)?, for worker: ProcessRequests) -> SharedObserver {
            let key = Key(process: process, loop: runLoop.map { ObjectIdentifier($0.loop) }, mode: (runLoop?.mode ?? .commonModes).rawValue as String)
            return observers.withLock { held in
                let existing = held[key].flatMap { $0.observer.ready.result?.failure == nil ? $0 : nil }
                let (observer, members) = existing ?? (SharedObserver(key: key, runLoop: runLoop, pool: self, local: process.pid == worker.calls.localPID), 0)
                held[key] = (observer, members + 1)
                return observer
            }
        }

        fileprivate func leave(_ observer: SharedObserver) -> Bool {
            observers.withLock { held in
                switch held[observer.key] {
                case let current? where current.observer === observer:
                    held[observer.key] = current.members == 1 ? nil : (observer, current.members - 1)
                    return current.members == 1
                default: return false
                }
            }
        }
    }

    struct Sender: Sendable {
        let worker: ProcessRequests
        var owner: ProcessInstance?
        let timeout: Duration?
        var isRetiring = false
    }

    struct Member: Sendable {
        let id = UUID()
        let active = DispatchGroup()
        let element: AXElementHandle
        let sender: Sender
    }

    struct Target: Hashable, Sendable {
        let element: AXElementHandle
        let name: NSAccessibility.Notification
    }

    struct Change: Identifiable, Sendable {
        let target: Target
        let start: ContinuousClock.Instant
        let end: ContinuousClock.Instant?
        let now: @Sendable () -> ContinuousClock.Instant
        var generation: UUID?
        let reply = Deferred<AXError, AccessibilityError>()

        var id: ObjectIdentifier { ObjectIdentifier(reply) }

        var expired: Bool { end.map { now() >= $0 } == true }

        func interrupt(_ cause: AccessibilityError, submitted: Bool) {
            reply.resolve(with: .failure(submitted ? .unansweredMayHaveRun : expired ? .system(.timedOut) : cause))
        }

        @discardableResult func settle(_ answer: Result<AXError, AccessibilityError>) -> Bool {
            let isTimely = !expired
            return reply.resolve(with: isTimely ? answer : .failure(.unansweredMayHaveRun)) && isTimely
        }
    }

    private struct Arrival: Sendable {
        let notice: Deferred<ElementNotification<AXElementHandle>, Never>
        let target: Target
        let ticket: Int
    }

    private struct Registration: Sendable {
        enum Phase: Equatable, Sendable {
            case preparing
            case adding
            case confirmed
            case uncertain
            case removing(Change.ID)
        }

        struct Ticket: Sendable {
            let number: Int
            let change: Change?
        }

        let element: AXElementHandle
        let generation: UUID
        let callback: CallbackRegistry<@Sendable (AXUIElement, CFString, CFDictionary) -> Void>.Registration
        var phase = Phase.preparing
        var isDestroyed = false
        var tickets: [UUID: Ticket] = [:]
        var owedBy: UUID?
        var retirement: Change?

        mutating func release(_ id: UUID) -> Bool {
            let last = tickets.removeValue(forKey: id) != nil && tickets.isEmpty
            owedBy = last ? id : owedBy
            return owedBy == id && !isDestroyed && phase != .preparing
        }
    }

    private struct State: Sendable {
        var members: [UUID: (member: Member, handler: @Sendable (ElementNotification<AXElementHandle>, Int) -> Void, arrivals: Deque<Arrival>, targets: OrderedSet<Target>)] = [:]
        var targets: [Target: Registration] = [:]
        private var issued = 0

        mutating func apply(_ change: Change, as id: UUID, adding: Bool) throws(AccessibilityError) -> AXError? {
            let target = change.target
            let registration = targets[target]
            let acquired = registration?.tickets[id] != nil
            switch (change.reply.result, registration?.phase) {
            case (let settled?, _): return try settled.get()
            case _ where members[id] == nil: throw .cancelled
            case _ where change.expired: throw .system(.timedOut)
            case _ where !adding: return relinquish(target, as: id) ? nil : acquired ? .success : .notificationNotRegistered
            case _ where registration?.isDestroyed == true: throw .notOpen
            case _ where registration?.tickets.values.contains(where: { $0.change?.expired != true }) != true: return nil
            case (nil, .confirmed?) where acquired: return .notificationAlreadyRegistered
            case (nil, .uncertain?): return .cannotComplete
            default: return acquire(change, as: id)
            }
        }

        @discardableResult mutating func acquire(_ change: Change, as id: UUID) -> AXError? {
            issued += 1
            let confirmed = targets[change.target]?.phase == .confirmed
            members[id]?.targets.append(change.target)
            targets[change.target]?.tickets[id] = Registration.Ticket(number: issued, change: confirmed ? nil : change)
            (confirmed ? change.reply : nil)?.resolve(.success)
            return confirmed ? .success : nil
        }

        mutating func submit(_ change: Change, as id: UUID) throws(AccessibilityError) {
            let registration = targets[change.target]
            try AccessibilityError.require(registration?.isDestroyed == false, .notOpen)
            try AccessibilityError.require(members[id] != nil && registration?.tickets[id]?.change?.id == change.id, .cancelled)
            try AccessibilityError.require(!change.expired, .system(.timedOut))
            targets[change.target]?.phase = .adding
        }

        mutating func answer(_ target: Target, _ status: AXError) {
            let retirement = targets[target]?.retirement
            retirement.flatMap { $0.expired ? $0 : nil }?.reply.resolve(with: .failure(.unansweredMayHaveRun))
            let answer: Result<AXError, AccessibilityError> = status == .notificationAlreadyRegistered ? .failure(.accessibility(AccessibilityStatus(status))) : .success(status)
            let pending = targets[target]?.tickets ?? [:]
            let accepted: [UUID: Registration.Ticket] = pending.compactMapValues { ticket in ticket.change?.settle(answer) == true ? Registration.Ticket(number: ticket.number, change: nil) : nil }
            let owner = accepted.isEmpty ? pending.min { left, right in left.value.number < right.value.number }?.key : nil
            let previous = targets[target]?.owedBy
            targets[target]?.owedBy = owner ?? previous
            pending.keys.filter { accepted[$0] == nil && $0 != owner }.forEach { members[$0]?.targets.remove(target) }
            targets[target]?.tickets = accepted
            targets[target]?.phase = status == .success ? .confirmed : .uncertain
            switch status {
            case .success, .cannotComplete: targets[target].flatMap { $0.tickets.isEmpty ? $0.callback : nil }?.cancel()
            default: discard(target)
            }
        }

        mutating func discard(_ target: Target) {
            let removed = targets.removeValue(forKey: target)
            removed?.tickets.keys.forEach { members[$0]?.targets.remove(target) }
            switch removed?.owedBy {
            case let owner?: members[owner]?.targets.remove(target)
            case nil: break
            }
        }

        private mutating func relinquish(_ target: Target, as id: UUID) -> Bool {
            let owed = targets[target]?.release(id) == true
            let empty = targets[target].flatMap { $0.tickets.isEmpty ? $0 : nil }
            empty?.callback.cancel()
            switch empty {
            case let registration? where registration.isDestroyed: discard(target)
            default: break
            }
            _ = owed ? nil : members[id]?.targets.remove(target)
            return owed
        }

        mutating func interrupt(_ change: Change, as id: UUID, cause: AccessibilityError) {
            let registration = targets[change.target]
            let waiting = registration?.tickets[id].flatMap { $0.change?.id == change.id ? $0 : nil }
            let isSubmitted = waiting != nil && registration?.phase == .adding || registration?.phase == .removing(change.id)
            switch waiting {
            case .some: _ = relinquish(change.target, as: id)
            case nil: break
            }
            change.interrupt(cause, submitted: isSubmitted)
        }

        mutating func withdraw(_ member: Member, cause: AccessibilityError, start: ContinuousClock.Instant, end: ContinuousClock.Instant) -> [Change] {
            let id = member.id
            let held = members.removeValue(forKey: id)?.targets ?? []
            return held.compactMap { target in
                targets[target]?.tickets[id]?.change?.interrupt(cause, submitted: targets[target]?.phase == .adding)
                return (relinquish(target, as: id) ? targets[target]?.generation : nil).map { generation in
                    let change = Change(target: target, start: start, end: end, now: member.sender.worker.currentInstant, generation: generation)
                    targets[target]?.retirement = change
                    return change
                }
            }
        }

        func installation(for change: Change) -> AXElementHandle? {
            targets[change.target].flatMap { registration in
                let matches = change.generation.map { $0 == registration.generation } ?? true
                return matches && !registration.isDestroyed && registration.tickets.isEmpty && !change.reply.isResolved ? registration.element : nil
            }
        }

        mutating func dismiss(_ change: Change) throws(AccessibilityError) {
            try AccessibilityError.require(installation(for: change) != nil, .notOpen)
            try AccessibilityError.require(!change.expired, .system(.timedOut))
            targets[change.target]?.phase = .removing(change.id)
        }

        mutating func dismissed(_ change: Change, _ status: AXError) {
            change.settle(.success(status))
            targets[change.target]?.retirement?.settle(.success(status))
            targets[change.target]?.phase = .uncertain
            switch targets[change.target] {
            case let registration? where status.confirmsNotificationRemoval || registration.isDestroyed: discard(change.target)
            default: break
            }
        }

        func expire(_ change: Change) {
            let current = targets[change.target]
            let reason: AccessibilityError =
                switch current?.phase {
                case _ where current?.generation != change.generation || current?.isDestroyed == true: .notOpen
                case .adding?, .removing?: .unansweredMayHaveRun
                default: .system(.timedOut)
                }
            change.reply.resolve(with: .failure(reason))
        }

        mutating func receive(_ notice: Deferred<ElementNotification<AXElementHandle>, Never>, destroying element: AXElementHandle?, on target: Target, generation: UUID) -> [UUID]? {
            switch targets[target] {
            case let registration?
            where registration.generation == generation && !registration.isDestroyed && !registration.tickets.isEmpty && (registration.phase == .adding || registration.phase == .confirmed):
                let held = registration.tickets
                held.forEach { id, ticket in members[id]?.arrivals.append(Arrival(notice: notice, target: target, ticket: ticket.number)) }
                switch element {
                case let element?:
                    targets.keys.filter { $0.element == element }.forEach { targets[$0]?.isDestroyed = true }
                    ProcessRequests.destroy(element, forgottenBy: members.values.map(\.member.sender.worker))
                case nil: break
                }
                return Array(held.keys)
            default: return nil
            }
        }

        mutating func settled(for id: UUID) -> [Arrival] {
            let settled = Array(
                (members[id]?.arrivals ?? []).prefix { arrival in
                    let ticket = targets[arrival.target]?.tickets[id]
                    return arrival.notice.isResolved && (ticket?.number != arrival.ticket || ticket?.change == nil)
                })
            members[id]?.arrivals.removeFirst(settled.count)
            return settled
        }

        func delivers(_ ticket: Int, on target: Target, to id: UUID) -> Bool {
            let registration = targets[target]
            let held = registration?.tickets[id]
            return registration?.phase == .confirmed && held?.number == ticket && (registration?.isDestroyed == false || target.name == .uiElementDestroyed)
        }

        func acquire(_ arrival: Arrival, for id: UUID) -> (@Sendable () -> Void)? {
            switch (members[id], arrival.notice.result) {
            case (let subscriber?, .success(var notice)?) where delivers(arrival.ticket, on: arrival.target, to: id):
                notice.target = subscriber.member.element
                subscriber.member.active.enter()
                return { [notice, active = subscriber.member.active, receive = subscriber.handler] in
                    defer { active.leave() }
                    receive(notice, arrival.ticket)
                }
            default: return nil
            }
        }
    }

    static let callbacks = CallbackRegistry<@Sendable (AXUIElement, CFString, CFDictionary) -> Void>()

    fileprivate let key: Pool.Key
    let ready = Deferred<any NativeObserver, AccessibilityError>()
    private let pool: Pool
    private let queue: DispatchSerialQueue
    private let delivery = DispatchSerialQueue(label: String(reflecting: Arrival.self), qos: .userInitiated)
    private let state = Mutex(State())
    private let turns = AsyncLock(keyedBy: AXElementHandle.self)
    private let withdrawals = DispatchGroup()

    private init(key: Pool.Key, runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)?, pool: Pool, local: Bool) {
        (self.key, self.pool) = (key, pool)
        queue = DispatchSerialQueue(label: String(reflecting: Self.self), qos: .userInitiated, target: local ? .main : nil)
        queue.async { [ready] in pool.attach(key.process, on: runLoop, ready: ready) }
    }

    // --- [MEMBERSHIP]

    func admit(_ member: Member, receiving handler: @escaping @Sendable (ElementNotification<AXElementHandle>, Int) -> Void) { state.withLock { $0.members[member.id] = (member, handler, [], []) } }

    func receives(_ name: NSAccessibility.Notification, for member: Member) -> Bool {
        let registration = state.withLock { $0.targets[Target(element: member.element, name: name)] }
        return registration?.phase == .confirmed && registration?.isDestroyed == false && registration?.tickets[member.id] != nil
    }

    func delivers(_ ticket: Int, of name: NSAccessibility.Notification, to member: Member) -> Bool {
        state.withLock { $0.delivers(ticket, on: Target(element: member.element, name: name), to: member.id) }
    }

    func interrupt(_ changes: [Change], for member: Member, cause: AccessibilityError) {
        state.withLock { held in changes.forEach { held.interrupt($0, as: member.id, cause: cause) } }
        flush()
    }

    func withdraw(_ member: Member, throwing cause: AccessibilityError) -> @Sendable () async -> [(name: NSAccessibility.Notification, result: Result<AXError, AccessibilityError>)] {
        let worker = member.sender.worker
        let (start, timeout) = (worker.currentInstant(), worker.policy.cleanupTimeout(for: member.sender.timeout))
        let end = start.advanced(by: timeout)
        withdrawals.enter()
        let (removals, released) = state.withLock { held in
            let released = held.members[member.id]
            return (held.withdraw(member, cause: cause, start: start, end: end), released)
        }
        extendLifetime(released)
        let detach = pool.leave(self) ? ready : nil
        detach?.resolve(with: .failure(.cancelled))
        let done = Deferred<Void, Never>()
        Task.detached { [self] in
            switch removals.first {
            case let first?: _ = try? await turns.withLock(for: first.target.element) { await clean(removals, with: worker, timeout: timeout) }
            case nil: break
            }
            withdrawals.leave()
            switch detach?.result {
            case .success(let native)?:
                withdrawals.notify(queue: .global()) {
                    Task {
                        await native.detach()
                        done.resolve()
                    }
                }
            default: done.resolve()
            }
        }
        return { [self] in
            _ = await worker.waitUntil(end) { await done.outcome() != nil }
            return removals.compactMap { change in
                state.withLock { $0.expire(change) }
                return switch change.reply.result {
                case nil, .failure(.noSuchProcess)?, .failure(.notOpen)?: nil
                case let result?: (change.target.name, result)
                }
            }
        }
    }

    // --- [REGISTRATION]

    func apply(_ change: Change, adding isAddition: Bool, for member: Member) async {
        func claim() throws(AccessibilityError) -> AXError? { try state.withLock { held throws(AccessibilityError) in try held.apply(change, as: member.id, adding: isAddition) } }
        let outcome = await Result { () async throws(AccessibilityError) -> AXError in
            try member.sender.worker.check(member.sender.owner)
            try AccessibilityError.require(!change.expired, .system(.timedOut))
            let shared = isAddition ? try claim() : nil
            return switch shared {
            case let settled?: settled
            case nil:
                try await turns.withLock(for: member.element) { () async throws(AccessibilityError) in
                    switch try claim() {
                    case let settled?: return settled
                    case nil where isAddition: return try await install(change, for: member)
                    case nil:
                        await clear([change], through: member.sender)
                        return try change.reply.result.required(or: .missing).get()
                    }
                }
            }
        }
        change.reply.resolve(with: outcome)
    }

    private func install(_ change: Change, for member: Member) async throws(AccessibilityError) -> AXError {
        let (generation, target) = (UUID(), change.target)
        switch state.withLock({ $0.targets[target]?.generation }) {
        case let prior?:
            let removal = Change(target: target, start: change.start, end: change.end, now: change.now, generation: prior)
            await clear([removal], through: member.sender)
            let status = try removal.reply.result.required(or: .missing).get()
            try AccessibilityError.require(status.confirmsNotificationRemoval, AccessibilityError(status, process: key.process, call: .action))
        case nil: break
        }
        let callback = Self.callbacks.register { [weak self] element, name, info in self?.receive(element, name: name, info: info, on: target, generation: generation) }
        try state.withLock { held throws(AccessibilityError) in
            try AccessibilityError.require(held.members[member.id] != nil && !change.reply.isResolved, .cancelled)
            held.targets[target] = Registration(element: member.element, generation: generation, callback: callback)
            held.acquire(change, as: member.id)
        }
        defer {
            state.withLock { held in
                switch held.targets[target]?.phase {
                case .preparing?: held.discard(target)
                default: break
                }
            }
            flush()
        }
        let answer = try await submit(on: member.element, through: member.sender, startingAt: change.start) { [self] native throws(AccessibilityError) in
            try ProcessRequests.send(member.element.element, call: .action, until: change.end) { () throws(AccessibilityError) in
                try state.withLock { held throws(AccessibilityError) in try held.submit(change, as: member.id) }
                let answer = unsafe native.add(target.name.rawValue as CFString, on: member.element.element, context: callback.context)
                state.withLock { $0.answer(target, answer) }
                return answer
            }
        }
        let unclaimed = state.withLock { held in held.targets[target]?.owedBy.flatMap { held.members[$0]?.member.sender } }
        switch unclaimed {
        case let sender?:
            let worker = sender.worker
            let timeout = worker.policy.cleanupTimeout(for: sender.timeout)
            let start = worker.currentInstant()
            let removal = Change(target: target, start: start, end: start.advanced(by: timeout), now: worker.currentInstant, generation: generation)
            await Task.detached { [self] in await clean([removal], with: worker, timeout: timeout) }.value
        case nil: break
        }
        return answer
    }

    private func clean(_ removals: [Change], with worker: ProcessRequests, timeout: Duration) async {
        let retiring = worker.makeRetirement()
        defer { retiring.shutdown() }
        await clear(removals, through: Sender(worker: retiring, timeout: timeout, isRetiring: true))
    }

    private func clear(_ changes: [Change], through sender: Sender) async {
        let installed = state.withLock { held in changes.map { (change: $0, element: held.installation(for: $0)) } }
        await Dictionary(grouping: installed) { $0.element.map { ObjectIdentifier($0.element) } }.values.concurrentForEach { [self] group in
            let outcome = await Result { () async throws(AccessibilityError) in
                let element = try group[0].element.required(or: .notOpen)
                try await submit(on: element, through: sender, startingAt: group[0].change.start) { [self] native in
                    group.forEach { change, _ in change.reply.resolve(with: Result { () throws(AccessibilityError) in try dismiss(change, on: element, from: native) }) }
                }
            }
            group.forEach { change, _ in change.reply.resolve(with: outcome.flatMap { _ in .failure(.missing) }) }
        }
    }

    private func dismiss(_ change: Change, on element: AXElementHandle, from native: any NativeObserver) throws(AccessibilityError) -> AXError {
        try ProcessRequests.send(element.element, call: .action, until: change.end) { () throws(AccessibilityError) in
            try state.withLock { held throws(AccessibilityError) in try held.dismiss(change) }
            let answer = native.remove(change.target.name.rawValue as CFString, on: element.element)
            state.withLock { $0.dismissed(change, answer) }
            return answer
        }
    }

    private func submit<Value: Sendable>(
        on element: AXElementHandle, through sender: Sender, startingAt start: ContinuousClock.Instant, _ operation: @escaping @Sendable (any NativeObserver) throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value {
        let native = try ready.result.required(or: .notOpen).get()
        let options = RequestOptions(ignoresCircuit: sender.isRetiring, call: .action, timeout: sender.timeout, start: start, registrar: queue, target: element, owner: sender.owner)
        return try await sender.worker.perform(options) { () throws(AccessibilityError) in try operation(native) }
    }

    // --- [DELIVERY]

    private func receive(_ element: AXUIElement, name: CFString, info: CFDictionary, on target: Target, generation: UUID) {
        let notice = Deferred<ElementNotification<AXElementHandle>, Never>()
        let destroyed = NSAccessibility.Notification(rawValue: name as String) == .uiElementDestroyed ? AXElementHandle(element) : nil
        switch state.withLock({ $0.receive(notice, destroying: destroyed, on: target, generation: generation) }) {
        case let recipients?:
            delivery.async { [self] in
                notice.resolve(ElementNotification(element, name: name, info: info, target: target.element.element))
                deliver(to: recipients)
            }
        case nil: ()
        }
    }

    private func flush() { delivery.async { [self] in deliver(to: state.withLock { Array($0.members.keys) }) } }

    private func deliver(to ids: [UUID]) { ids.forEach { id in state.withLock { $0.settled(for: id) }.forEach { arrival in state.withLock { $0.acquire(arrival, for: id) }?() } } }
}

private final class RunLoopObserver: NativeObserver {
    private static let callback: AXObserverCallbackWithInfo = { _, element, name, info, context in autoreleasepool { () -> Void in unsafe SharedObserver.callbacks[context]?(element, name, info) } }

    private let observer: AXObserver
    private let source: Mutex<RunLoopSource?>
    private let runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)

    init(process: ProcessInstance, runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)) throws(AccessibilityError) {
        let (status, created): (AXError, AXObserver?) = written(nil) { observer in unsafe AXObserverCreateWithInfoCallback(process.pid, Self.callback, &observer) }
        try AccessibilityError.require(status == .success, AccessibilityError(status, process: process))
        (observer, self.runLoop) = (try created.required(), runLoop)
        source = Mutex(RunLoopSource(source: AXObserverGetRunLoopSource(observer), runLoop: runLoop.loop, mode: runLoop.mode))
    }

    func add(_ name: CFString, on element: AXUIElement, context: UnsafeMutableRawPointer?) -> AXError { unsafe AXObserverAddNotification(observer, element, name, context) }
    func remove(_ name: CFString, on element: AXUIElement) -> AXError { AXObserverRemoveNotification(observer, element, name) }

    func detach() async {
        await withCheckedContinuation { completion in
            CFRunLoopPerformBlock(runLoop.loop, runLoop.mode.rawValue) { [self] in
                _ = source.withLock { $0.take() }
                completion.resume()
            }
            CFRunLoopWakeUp(runLoop.loop)
        }
    }
}
