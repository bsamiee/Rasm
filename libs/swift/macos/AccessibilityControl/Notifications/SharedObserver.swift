internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
internal import DequeModule
internal import Dispatch
internal import Encoding
internal import Foundation
internal import MemberwiseInit
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

protocol NativeObserver: Sendable {
    func add(_ name: CFString, on element: AXUIElement, context: UnsafeMutableRawPointer?) -> AXError
    func remove(_ name: CFString, on element: AXUIElement) -> AXError
    func detach()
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

        fileprivate func attach(_ process: ProcessInstance, on runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)?, to observer: SharedObserver) {
            let mode: CFRunLoopMode = runLoop?.mode ?? .commonModes
            let attach: @Sendable () -> Void = { [create, requested = create == nil ? nil : runLoop, weak observer] in
                let result = Result<any NativeObserver, AccessibilityError> { () throws(AccessibilityError) in
                    try AccessibilityError.require(observer?.ready.isResolved == false, .cancelled)
                    return switch create {
                    case let create?: try create(process, requested)
                    case nil: try RunLoopObserver(process: process, runLoop: (CFRunLoopGetCurrent(), mode))
                    }
                }
                let owner = observer
                owner?.state.withLock { $0.native = result.success }
                switch (owner, owner?.ready.resolve(with: result.map { _ in () }), result) {
                case (nil, _, .success(let native)): native.detach()
                case (let owner?, let attached, .success) where attached != true: owner.state.withLock { $0.native.take() }?.detach()
                default: break
                }
            }
            switch runLoop {
            case _ where create != nil: attach()
            case let loop?: loop.loop.perform(in: loop.mode, attach)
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
                case let current? where current.observer === observer && current.members == 1: return held.removeValue(forKey: observer.key) != nil
                case let current? where current.observer === observer: held[observer.key]?.members -= 1
                default: break
                }
                return false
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

    @MemberwiseInit(.internal) final class Change: Identifiable, Sendable {
        let target: Target
        let start: ContinuousClock.Instant
        let end: ContinuousClock.Instant?
        let now: @Sendable () -> ContinuousClock.Instant
        @Init(default: nil) let generation: Change?
        private let reply = Mutex<Result<AXError, AccessibilityError>?>(nil)

        var result: Result<AXError, AccessibilityError>? { reply.withLock(\.self) }
        var expired: Bool { end.map { now() >= $0 } == true }

        @discardableResult func resolve(_ answer: Result<AXError, AccessibilityError>) -> Bool {
            reply.withLock { held in
                let first = held == nil
                held = held ?? answer
                return first
            }
        }

        @discardableResult func interrupt(_ cause: AccessibilityError, submitted: Bool) -> Bool { resolve(.failure(submitted ? .unansweredMayHaveRun : expired ? .system(.timedOut) : cause)) }

        @discardableResult func settle(_ answer: Result<AXError, AccessibilityError>) -> Bool {
            let isTimely = !expired
            return resolve(isTimely ? answer : .failure(.unansweredMayHaveRun)) && isTimely
        }
    }

    private struct Registration: Sendable {
        enum Phase: Equatable, Sendable {
            case preparing
            case adding
            case confirmed
            case uncertain
            case removing(Change.ID)
        }

        let generation: Change
        let callback: CallbackRegistry<@Sendable (AXUIElement, CFString, CFDictionary) -> Void>.Registration
        var phase = Phase.preparing
        var isDestroyed = false
        var tickets: OrderedDictionary<UUID, Change> = [:]
        var owedBy: UUID?
        var retirement: Change?
    }

    private struct State: Sendable {
        var native: (any NativeObserver)?
        var members:
            [UUID: (
                member: Member, handler: @Sendable (ElementNotification<AXElementHandle>, Change) -> Void, arrivals: Deque<(notice: ElementNotification<AXElementHandle>, ticket: Change)>,
                targets: OrderedSet<Target>
            )] = [:]
        var targets: [Target: Registration] = [:]
        var deliveries = SerialQueue<@Sendable (SharedObserver) -> Void>()

        @discardableResult mutating func claim(_ change: Change, as id: UUID) -> Change? {
            let target = change.target
            let registration = targets[target]
            let acquired = registration?.tickets[id] != nil
            switch (change.result, registration?.phase) {
            case (.some, _): return nil
            case _ where members[id] == nil: change.resolve(.failure(.cancelled))
            case _ where change.expired: change.resolve(.failure(.system(.timedOut)))
            case _ where registration?.isDestroyed == true: change.resolve(.failure(.notOpen))
            case _ where registration?.tickets.isEmpty != false: return registration?.generation
            case (_, .confirmed?) where acquired: change.resolve(.success(.notificationAlreadyRegistered))
            case (_, .confirmed?):
                acquire(change, as: id)
                change.resolve(.success(.success))
            case (_, .uncertain?): change.resolve(.success(.cannotComplete))
            case (_, .adding?): acquire(change, as: id)
            default: return registration?.generation
            }
            return nil
        }

        mutating func remove(_ change: Change, as id: UUID) throws(AccessibilityError) -> Registration? {
            try AccessibilityError.require(members[id] != nil && change.result == nil, .cancelled)
            try AccessibilityError.require(!change.expired, .system(.timedOut))
            let acquired = targets[change.target]?.tickets[id] != nil
            let last = relinquish(change.target, as: id) { _ in change }
            switch last?.retirement {
            case nil: change.resolve(.success(acquired ? .success : .notificationNotRegistered))
            case .some: break
            }
            return last
        }

        mutating func acquire(_ change: Change, as id: UUID) {
            members[id]?.targets.append(change.target)
            targets[change.target]?.tickets[id] = change
        }

        mutating func submit(_ change: Change, as id: UUID) throws(AccessibilityError) {
            let registration = targets[change.target]
            try AccessibilityError.require(registration?.isDestroyed == false, .notOpen)
            try AccessibilityError.require(members[id] != nil && registration?.tickets[id] === change, .cancelled)
            try AccessibilityError.require(!change.expired, .system(.timedOut))
            targets[change.target]?.phase = .adding
        }

        mutating func answer(_ target: Target, _ status: AXError) -> (@Sendable (SharedObserver) -> Void)? {
            let retirement = targets[target]?.retirement
            retirement.flatMap { $0.expired ? $0 : nil }?.resolve(.failure(.unansweredMayHaveRun))
            let answer: Result<AXError, AccessibilityError> = status == .notificationAlreadyRegistered ? .failure(.accessibility(AccessibilityStatus(status))) : .success(status)
            let pending = targets[target]?.tickets ?? [:]
            let accepted = pending.filter { $0.value.settle(answer) }
            let owner = accepted.isEmpty ? pending.keys.first : nil
            let owed = owner ?? targets[target]?.owedBy
            pending.keys.filter { accepted[$0] == nil && $0 != owner }.forEach { members[$0]?.targets.remove(target) }
            targets[target]?.tickets = accepted
            targets[target]?.owedBy = owed
            targets[target]?.phase = status == .success ? .confirmed : .uncertain
            switch status {
            case .success, .cannotComplete: break
            default: discard(target)
            }
            return resume(pending.keys)
        }

        mutating func discard(_ target: Target) {
            let removed = targets.removeValue(forKey: target)
            removed?.tickets.keys.forEach { members[$0]?.targets.remove(target) }
            switch removed?.owedBy {
            case let owner?: members[owner]?.targets.remove(target)
            case nil: break
            }
        }

        private mutating func relinquish(_ target: Target, as id: UUID, removing: (Change) -> Change? = { _ in nil }) -> Registration? {
            let held = targets[target]?.tickets.removeValue(forKey: id) != nil || targets[target]?.owedBy == id
            let last = targets[target].flatMap { held && $0.tickets.isEmpty ? $0 : nil }
            switch last {
            case var registration? where !registration.isDestroyed && registration.phase != .preparing:
                registration.owedBy = id
                registration.retirement = removing(registration.generation)
                targets[target] = registration
                return registration
            case var registration?:
                members[id]?.targets.remove(target)
                registration.retirement = nil
                discard(target)
                return registration
            default:
                members[id]?.targets.remove(target)
                return nil
            }
        }

        mutating func interrupt(_ change: Change, as id: UUID, cause: AccessibilityError) -> Registration? {
            let registration = targets[change.target]
            let waiting = registration?.tickets[id] === change
            let isSubmitted = waiting && registration?.phase == .adding || registration?.phase == .removing(change.id)
            return change.interrupt(cause, submitted: isSubmitted) && waiting ? relinquish(change.target, as: id) : nil
        }

        mutating func withdraw(_ member: Member, cause: AccessibilityError, start: ContinuousClock.Instant, end: ContinuousClock.Instant) -> [Registration] {
            let id = member.id
            let held = members.removeValue(forKey: id)?.targets ?? []
            return held.compactMap { target in
                targets[target]?.tickets[id]?.interrupt(cause, submitted: targets[target]?.phase == .adding)
                return relinquish(target, as: id) { generation in Change(target: target, start: start, end: end, now: member.sender.worker.currentInstant, generation: generation) }
            }
        }

        func installation(for change: Change) -> AXElementHandle? {
            targets[change.target].flatMap { registration in
                let matches = change.generation == nil || change.generation === registration.generation
                return matches && !registration.isDestroyed && registration.tickets.isEmpty && change.result == nil ? registration.generation.target.element : nil
            }
        }

        mutating func dismiss(_ change: Change) throws(AccessibilityError) {
            try AccessibilityError.require(installation(for: change) != nil, .notOpen)
            try AccessibilityError.require(!change.expired, .system(.timedOut))
            targets[change.target]?.phase = .removing(change.id)
        }

        mutating func dismissed(_ change: Change, _ status: AXError) {
            change.settle(.success(status))
            targets[change.target]?.retirement.take()?.settle(.success(status))
            targets[change.target]?.phase = .uncertain
            switch targets[change.target] {
            case let registration? where status.confirmsNotificationRemoval || registration.isDestroyed: discard(change.target)
            default: break
            }
        }

        func expiry(of change: Change) -> AccessibilityError {
            let current = targets[change.target]
            return switch current?.phase {
            case _ where current?.generation !== change.generation: .notOpen
            case .adding?, .removing?: .unansweredMayHaveRun
            case _ where current?.isDestroyed == true: .notOpen
            default: .system(.timedOut)
            }
        }

        mutating func receive(destroying element: AXElementHandle?, on generation: Change) -> (Int, OrderedDictionary<UUID, Change>, (@Sendable () -> Void)?)? {
            switch targets[generation.target] {
            case let registration?
            where registration.generation === generation && !registration.isDestroyed && !registration.tickets.isEmpty && (registration.phase == .adding || registration.phase == .confirmed):
                let destroy = element.map { element in
                    targets.keys.filter { $0.element == element }.forEach { targets[$0]?.isDestroyed = true }
                    let workers = members.values.map(\.member.sender.worker)
                    return { @Sendable in ProcessRequests.destroy(element, forgottenBy: workers) }
                }
                return (deliveries.reserve(), registration.tickets, destroy)
            default: return nil
            }
        }

        func delivers(_ ticket: Change, to id: UUID) -> Bool {
            let registration = targets[ticket.target]
            return registration?.phase == .confirmed && registration?.tickets[id] === ticket && (registration?.isDestroyed == false || ticket.target.name == .uiElementDestroyed)
        }

        mutating func resume(_ ids: some Sequence<UUID>) -> (@Sendable (SharedObserver) -> Void)? {
            let pending = ids.filter { members[$0]?.arrivals.first?.ticket.result != nil }
            return pending.isEmpty ? nil : enqueue { observer in pending.forEach { observer.deliver(to: $0) } }
        }

        mutating func enqueue(at position: Int? = nil, _ work: @escaping @Sendable (SharedObserver) -> Void) -> (@Sendable (SharedObserver) -> Void)? {
            var owns = false
            let slot = position ?? deliveries.reserve()
            return deliveries.next(&owns, completing: (slot, work))
        }

        mutating func next(for id: UUID) -> (@Sendable () -> Void)? {
            while let arrival = members[id]?.arrivals.first, arrival.ticket.result != nil {
                members[id]?.arrivals.removeFirst()
                switch members[id] {
                case let subscriber? where delivers(arrival.ticket, to: id):
                    var notice = arrival.notice
                    notice.target = subscriber.member.element
                    subscriber.member.active.enter()
                    return { [notice, ticket = arrival.ticket, active = subscriber.member.active, receive = subscriber.handler] in
                        defer { active.leave() }
                        receive(notice, ticket)
                    }
                default: continue
                }
            }
            return nil
        }
    }

    static let callbacks = CallbackRegistry<@Sendable (AXUIElement, CFString, CFDictionary) -> Void>()

    fileprivate let key: Pool.Key
    let ready = Deferred<Void, AccessibilityError>()
    private let pool: Pool
    private let queue: DispatchSerialQueue
    private let state = Mutex(State())
    private let turns = AsyncLock(keyedBy: AXElementHandle.self)
    private let withdrawals = DispatchGroup()

    private init(key: Pool.Key, runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)?, pool: Pool, local: Bool) {
        (self.key, self.pool) = (key, pool)
        queue = DispatchSerialQueue(label: String(reflecting: Self.self), qos: .userInitiated, target: local ? .main : nil)
        queue.async { [self] in pool.attach(key.process, on: runLoop, to: self) }
    }

    // --- [MEMBERSHIP]

    func admit(_ member: Member, receiving handler: @escaping @Sendable (ElementNotification<AXElementHandle>, Change) -> Void) { state.withLock { $0.members[member.id] = (member, handler, [], []) } }

    func receives(_ name: NSAccessibility.Notification, for member: Member) -> Bool {
        let registration = state.withLock { $0.targets[Target(element: member.element, name: name)] }
        return registration?.phase == .confirmed && registration?.isDestroyed == false && registration?.tickets[member.id] != nil
    }

    func delivers(_ ticket: Change, to member: Member) -> Bool { state.withLock { $0.delivers(ticket, to: member.id) } }

    func interrupt(_ changes: [Change], for member: Member, cause: AccessibilityError) {
        let (released, pending) = state.withLock { held in
            let released = changes.compactMap { held.interrupt($0, as: member.id, cause: cause) }
            return (released, held.resume([member.id]))
        }
        released.forEach { $0.callback.cancel() }
        drain(pending)
    }

    func withdraw(_ member: Member, throwing cause: AccessibilityError) -> @Sendable () async -> [(name: NSAccessibility.Notification, result: Result<AXError, AccessibilityError>)] {
        let worker = member.sender.worker
        let (start, timeout) = (worker.currentInstant(), worker.policy.cleanupTimeout(for: member.sender.timeout))
        let end = start.advanced(by: timeout)
        withdrawals.enter()
        let (registrations, released) = state.withLock { held in
            let released = held.members[member.id]
            return (held.withdraw(member, cause: cause, start: start, end: end), released)
        }
        extendLifetime(released)
        let last = pool.leave(self)
        let attachment = last ? ready : nil
        attachment?.resolve(with: .failure(.cancelled))
        let removals = registrations.compactMap(\.retirement)
        let done = Deferred<Void, Never>()
        return { [self] in
            await registrations.concurrentForEach { await $0.callback.retire() }
            @Sendable func complete() {
                withdrawals.leave()
                switch attachment?.result {
                case .success?:
                    withdrawals.notify(queue: .global()) { [self] in
                        state.withLock { $0.native.take() }?.detach()
                        done.resolve()
                    }
                default: done.resolve()
                }
            }
            switch removals.first {
            case nil: complete()
            case let first?:
                Task { [self] in
                    defer { complete() }
                    do throws(CancellationError) { try await turns.withLock(for: first.target.element) { await clean(removals, with: worker, timeout: timeout) } } catch {
                        removals.forEach { $0.interrupt(.cancelled, submitted: false) }
                    }
                }
            }
            _ = await worker.waitUntil(end) { await done.outcome() != nil }
            return removals.compactMap(removalResult)
        }
    }

    private func removalResult(_ change: Change) -> (name: NSAccessibility.Notification, result: Result<AXError, AccessibilityError>)? {
        state.withLock { held in _ = change.resolve(.failure(held.expiry(of: change))) }
        return switch change.result {
        case nil, .failure(.noSuchProcess)?, .failure(.notOpen)?: nil
        case let result?: (change.target.name, result)
        }
    }

    // --- [REGISTRATION]

    func apply(_ change: Change, adding isAddition: Bool, for member: Member) async throws(AccessibilityError) {
        try member.sender.worker.check(member.sender.owner)
        try AccessibilityError.require(!change.expired, .system(.timedOut))
        func perform() async throws(AccessibilityError) {
            let prior = isAddition ? state.withLock { $0.claim(change, as: member.id) } : nil
            switch change.result {
            case .some: return
            case nil where isAddition: try await install(change, replacing: prior, for: member)
            case nil:
                let last = try state.withLock { held throws(AccessibilityError) in try held.remove(change, as: member.id) }
                await last?.callback.retire()
                switch last?.retirement {
                case let removal?: await clear([removal], through: member.sender)
                case nil: break
                }
            }
        }
        let answer =
            isAddition
            ? state.withLock { held in
                held.claim(change, as: member.id)
                return change.result
            } : nil
        switch answer {
        case nil: do throws(AccessibilityError) { try await turns.withLock(for: member.element, perform) } catch { change.resolve(.failure(error)) }
        case .some: break
        }
    }

    private func install(_ change: Change, replacing prior: Change?, for member: Member) async throws(AccessibilityError) {
        let target = change.target
        switch prior {
        case let prior?:
            let removal = Change(target: target, start: change.start, end: change.end, now: change.now, generation: prior)
            await clear([removal], through: member.sender)
            let status = try removal.result.required(or: .missing).get()
            try AccessibilityError.require(status.confirmsNotificationRemoval, AccessibilityError(status, process: key.process, call: .action))
        case nil: break
        }
        let callback = Self.callbacks.register { [weak self] element, name, info in self?.receive(element, name: name, info: info, on: change) }
        try state.withLock { held throws(AccessibilityError) in
            try AccessibilityError.require(held.members[member.id] != nil && change.result == nil, .cancelled)
            held.targets[target] = Registration(generation: change, callback: callback)
            held.acquire(change, as: member.id)
        }
        do throws(AccessibilityError) {
            try await submit(on: member.element, through: member.sender, startingAt: change.start) { [self] native throws(AccessibilityError) in
                _ = try ProcessRequests.send(member.element.element, call: .action, until: change.end) { () throws(AccessibilityError) in
                    try state.withLock { held throws(AccessibilityError) in try held.submit(change, as: member.id) }
                    let answer = unsafe native.add(target.name.rawValue as CFString, on: member.element.element, context: callback.context)
                    drain(state.withLock { $0.answer(target, answer) })
                    return answer
                }
            }
        } catch {
            state.withLock { held in
                switch held.targets[target]?.phase {
                case .preparing?: held.discard(target)
                default: break
                }
            }
            throw error
        }
        let (retiring, unclaimed) = state.withLock { held in
            let registration = held.targets[target]
            let sender = registration?.owedBy.flatMap { held.members[$0]?.member.sender }
            return (registration?.tickets.isEmpty == false ? nil : callback, sender)
        }
        await retiring?.retire()
        switch unclaimed {
        case let sender?:
            let worker = sender.worker
            let timeout = worker.policy.cleanupTimeout(for: sender.timeout)
            let start = worker.currentInstant()
            let removal = Change(target: target, start: start, end: start.advanced(by: timeout), now: worker.currentInstant, generation: change)
            await Task.detached { [self] in await clean([removal], with: worker, timeout: timeout) }.value
        case nil: break
        }
    }

    private func clean(_ removals: [Change], with worker: ProcessRequests, timeout: Duration) async {
        let retiring = worker.makeRetirement()
        defer { retiring.shutdown() }
        await clear(removals, through: Sender(worker: retiring, timeout: timeout, isRetiring: true))
    }

    private func clear(_ changes: [Change], through sender: Sender) async {
        let installed = state.withLock { held in changes.map { (change: $0, element: held.installation(for: $0)) } }
        await Dictionary(grouping: installed) { $0.element.map { ObjectIdentifier($0.element) } }.values.concurrentForEach { [self] group in
            do throws(AccessibilityError) {
                let element = try group[0].element.required(or: .notOpen)
                try await submit(on: element, through: sender, startingAt: group[0].change.start) { [self] native in
                    group.forEach { change, _ in do throws(AccessibilityError) { try dismiss(change, on: element, from: native) } catch { change.resolve(.failure(error)) } }
                }
            } catch { group.forEach { change, _ in change.resolve(.failure(error)) } }
        }
    }

    private func dismiss(_ change: Change, on element: AXElementHandle, from native: any NativeObserver) throws(AccessibilityError) {
        _ = try ProcessRequests.send(element.element, call: .action, until: change.end) { () throws(AccessibilityError) in
            try state.withLock { held throws(AccessibilityError) in try held.dismiss(change) }
            let answer = native.remove(change.target.name.rawValue as CFString, on: element.element)
            state.withLock { $0.dismissed(change, answer) }
            return answer
        }
    }

    private func submit(
        on element: AXElementHandle, through sender: Sender, startingAt start: ContinuousClock.Instant, _ operation: @escaping @Sendable (any NativeObserver) throws(AccessibilityError) -> Void
    ) async throws(AccessibilityError) {
        let native = try state.withLock(\.native).required(or: .notOpen)
        let options = RequestOptions(ignoresCircuit: sender.isRetiring, call: .action, timeout: sender.timeout, start: start, registrar: queue, target: element, owner: sender.owner)
        try await sender.worker.perform(options) { () throws(AccessibilityError) in try operation(native) }
    }

    // --- [DELIVERY]

    private func receive(_ element: AXUIElement, name: CFString, info: CFDictionary, on generation: Change) {
        let destroyed = NSAccessibility.Notification(rawValue: name as String) == .uiElementDestroyed ? AXElementHandle(element) : nil
        switch state.withLock({ $0.receive(destroying: destroyed, on: generation) }) {
        case (let position, let recipients, let destroy)?:
            destroy?()
            let decode: @Sendable (SharedObserver) -> Void = { observer in
                let notice = ElementNotification(element, name: name, info: info, target: generation.target.element.element)
                recipients.forEach { id, ticket in
                    observer.state.withLock { $0.members[id]?.arrivals.append((notice, ticket)) }
                    observer.deliver(to: id)
                }
            }
            drain(state.withLock { $0.enqueue(at: position, decode) })
        case nil: break
        }
    }

    private func drain(_ first: (@Sendable (SharedObserver) -> Void)?) {
        switch first {
        case let work?:
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                var owns = true
                work(self)
                while let next = state.withLock({ $0.deliveries.next(&owns) }) { next(self) }
            }
        case nil: break
        }
    }

    private func deliver(to id: UUID) { while let receive = state.withLock({ $0.next(for: id) }) { receive() } }
}

private final class RunLoopObserver: NativeObserver {
    private static let callback: AXObserverCallbackWithInfo = { _, element, name, info, context in
        autoreleasepool { _ = unsafe SharedObserver.callbacks.withHandler(for: context) { receive in receive(element, name, info) } }
    }

    private let observer: AXObserver
    private let source: Mutex<RunLoopSource?>

    init(process: ProcessInstance, runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)) throws(AccessibilityError) {
        let (status, created): (AXError, AXObserver?) = written(nil) { observer in unsafe AXObserverCreateWithInfoCallback(process.pid, Self.callback, &observer) }
        try AccessibilityError.require(status == .success, AccessibilityError(status, process: process))
        observer = try created.required()
        source = Mutex(RunLoopSource(source: AXObserverGetRunLoopSource(observer), runLoop: runLoop.loop, mode: runLoop.mode))
    }

    func add(_ name: CFString, on element: AXUIElement, context: UnsafeMutableRawPointer?) -> AXError { unsafe AXObserverAddNotification(observer, element, name, context) }
    func remove(_ name: CFString, on element: AXUIElement) -> AXError { AXObserverRemoveNotification(observer, element, name) }

    func detach() { _ = source.withLock { $0.take() } }
}
