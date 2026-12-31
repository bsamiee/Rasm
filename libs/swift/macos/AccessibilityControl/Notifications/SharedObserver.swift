internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
internal import DequeModule
internal import Dispatch
internal import Encoding
internal import Foundation
internal import Processes
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

protocol NativeObserver: Sendable {
    func add(_ name: CFString, on element: AXUIElement, context: UnsafeMutableRawPointer?) -> AXError
    func remove(_ name: CFString, on element: AXUIElement) -> AXError
    func detach()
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

    func detach() {
        CFRunLoopPerformBlock(runLoop.loop, runLoop.mode.rawValue) { [self] in _ = source.withLock { $0.take() } }
        CFRunLoopWakeUp(runLoop.loop)
    }
}

final class SharedObserver: Sendable {
    final class Pool: Sendable {
        fileprivate struct Key: Hashable, Sendable {
            let process: ProcessInstance
            let loop: ObjectIdentifier?
            let mode: String
        }

        static let shared = Pool { process, runLoop throws(AccessibilityError) in try RunLoopObserver(process: process, runLoop: runLoop ?? (Pool.thread.runLoop, .commonModes)) }
        private static let thread = DedicatedRunLoopThread(name: "Accessibility observation")

        fileprivate let create: @Sendable (ProcessInstance, (loop: CFRunLoop, mode: CFRunLoopMode)?) throws(AccessibilityError) -> any NativeObserver
        private let observers = Mutex<[Key: (observer: SharedObserver, members: Int)]>([:])

        init(create: @escaping @Sendable (ProcessInstance, (loop: CFRunLoop, mode: CFRunLoopMode)?) throws(AccessibilityError) -> any NativeObserver) { self.create = create }

        func join(_ process: ProcessInstance, on runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)?, for worker: ProcessRequests) -> SharedObserver {
            let key = Key(process: process, loop: runLoop.map { ObjectIdentifier($0.loop) }, mode: (runLoop?.mode ?? .commonModes).rawValue as String)
            return observers.withLock { held in
                let (observer, members) = held[key] ?? (SharedObserver(key: key, runLoop: runLoop, pool: self, retirement: worker.makeRetirement()), 0)
                held[key] = (observer, members + 1)
                return observer
            }
        }

        fileprivate func leave(_ observer: SharedObserver) {
            let last = observers.withLock { held in
                let members = held[observer.key]?.members ?? 1
                held[observer.key] = members > 1 ? (observer, members - 1) : nil
                return members > 1 ? nil : observer
            }
            last?.detach()
        }
    }

    struct Sender: Sendable {
        let worker: ProcessRequests
        var owner: ProcessInstance?
        let timeout: Duration?
    }

    struct Member: Sendable {
        let id: UUID
        let element: AXElementHandle
        let sender: Sender
        let receive: @Sendable (ElementNotification<AXElementHandle>, _ ticket: Int) -> Void
    }

    struct Target: Hashable, Sendable {
        let element: AXElementHandle
        let name: NSAccessibility.Notification
    }

    struct Change: Identifiable, Sendable {
        let target: Target
        let start: ContinuousClock.Instant
        let end: ContinuousClock.Instant?
        let reply = Deferred<AXError, AccessibilityError>()

        var id: ObjectIdentifier { ObjectIdentifier(reply) }

        @discardableResult func settle(_ answer: Result<AXError, AccessibilityError>, at now: ContinuousClock.Instant) -> Bool {
            let isTimely = end.map { now < $0 } ?? true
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
            var change: Change?
            var isLive = false

            var isHeld: Bool { isLive || change != nil }
            var lapsed: Self { Self(number: number) }
        }

        let element: AXElementHandle
        let generation: UUID
        let callback: CallbackRegistry<@Sendable (AXUIElement, CFString, CFDictionary) -> Void>.Registration
        var phase = Phase.preparing
        var isDestroyed = false
        var tickets: [UUID: Ticket] = [:]

        var isHeld: Bool { tickets.values.contains(where: \.isHeld) }

        mutating func release(_ id: UUID) -> Bool {
            let isShared = tickets.contains { $0.key != id && $0.value.isHeld }
            tickets[id] = isShared ? nil : tickets[id]?.lapsed
            return tickets[id] != nil
        }
    }

    private struct State: Sendable {
        var members: [UUID: (member: Member, arrivals: Deque<Arrival>)] = [:]
        var targets: [Target: Registration] = [:]
        private var issued = 0

        // --- [ACQUISITION]

        mutating func join(_ change: Change, as id: UUID) throws(AccessibilityError) -> AXError? {
            let registration = targets[change.target]
            issued += 1
            switch (change.reply.result, registration?.phase) {
            case (let settled?, _): return try settled.get()
            case _ where members[id] == nil: throw .cancelled
            case _ where registration?.isDestroyed == true: throw .notOpen
            case (nil, .confirmed?):
                let ticket = registration?.tickets[id].flatMap { $0.isLive ? $0 : nil }
                targets[change.target]?.tickets[id] = ticket ?? Registration.Ticket(number: issued, isLive: true)
                return ticket == nil ? .success : .notificationAlreadyRegistered
            case (nil, .uncertain?) where registration?.isHeld == true: return .cannotComplete
            case (nil, .preparing?), (nil, .adding?):
                targets[change.target]?.tickets[id] = Registration.Ticket(number: issued, change: change)
                return nil
            default: return nil
            }
        }

        mutating func prepare(_ registration: Registration, for change: Change, as id: UUID) {
            issued += 1
            targets[change.target] = registration
            targets[change.target]?.tickets[id] = Registration.Ticket(number: issued, change: change)
        }

        mutating func submit(_ change: Change, as id: UUID) throws(AccessibilityError) {
            let registration = targets[change.target]
            try AccessibilityError.require(registration?.isDestroyed == false, .notOpen)
            try AccessibilityError.require(members[id] != nil && registration?.tickets[id]?.change?.id == change.id, .cancelled)
            targets[change.target]?.phase = .adding
        }

        mutating func answer(_ target: Target, _ status: AXError, at now: ContinuousClock.Instant) {
            let answer: Result<AXError, AccessibilityError> = status == .notificationAlreadyRegistered ? .failure(.accessibility(AccessibilityStatus(status))) : .success(status)
            let tickets = targets[target]?.tickets.mapValues { Registration.Ticket(number: $0.number, isLive: $0.change?.settle(answer, at: now) == true) }
            targets[target]?.tickets = tickets ?? [:]
            targets[target]?.phase = status == .success ? .confirmed : .uncertain
            targets[target] = status == .success || status == .cannotComplete ? targets[target] : nil
        }

        mutating func discard(_ target: Target) { targets[target] = targets[target].flatMap { $0.phase == .preparing ? nil : $0 } }

        // --- [REMOVAL]

        mutating func interrupt(_ change: Change, as id: UUID, cause: AccessibilityError) {
            let registration = targets[change.target]
            let waiting = registration?.tickets[id].flatMap { $0.change?.id == change.id ? $0 : nil }
            let isSubmitted = waiting != nil && registration?.phase == .adding || registration?.phase == .removing(change.id)
            targets[change.target]?.tickets[id] = waiting == nil ? registration?.tickets[id] : isSubmitted ? waiting?.lapsed : nil
            change.reply.resolve(with: .failure(isSubmitted ? .unansweredMayHaveRun : cause))
        }

        mutating func withdraw(_ id: UUID, cause: AccessibilityError) -> [Target] {
            members[id] = nil
            let held = targets.compactMap { target, registration in registration.tickets[id].map { (target: target, ticket: $0) } }
            held.compactMap(\.ticket.change).forEach { interrupt($0, as: id, cause: cause) }
            return held.sorted { left, right in left.ticket.number < right.ticket.number }.map(\.target).filter { targets[$0]?.release(id) == true }
        }

        mutating func release(_ change: Change, as id: UUID) throws(AccessibilityError) -> AXError? {
            let isAcquired = targets[change.target]?.tickets[id] != nil
            switch change.reply.result {
            case let settled?: return try settled.get()
            case nil:
                let isOwed = targets[change.target]?.release(id) == true
                return isOwed ? nil : isAcquired ? .success : .notificationNotRegistered
            }
        }

        mutating func installation(of target: Target) -> AXElementHandle? {
            targets[target] = targets[target].flatMap { $0.isDestroyed && !$0.isHeld ? nil : $0 }
            return targets[target].flatMap { $0.isDestroyed ? nil : $0.element }
        }

        mutating func dismiss(_ change: Change) throws(AccessibilityError) -> Registration? {
            let registration = targets[change.target]
            try AccessibilityError.require(!change.reply.isResolved, .cancelled)
            try AccessibilityError.require(registration?.isDestroyed == false, .notOpen)
            targets[change.target]?.phase = registration?.isHeld == true ? .confirmed : .removing(change.id)
            return registration.flatMap { $0.isHeld ? nil : $0 }
        }

        mutating func dismissed(_ change: Change, _ status: AXError, at now: ContinuousClock.Instant) {
            change.settle(.success(status), at: now)
            targets[change.target]?.phase = .uncertain
            targets[change.target] = status.confirmsNotificationRemoval || targets[change.target]?.isDestroyed == true ? nil : targets[change.target]
        }

        func expire(_ change: Change) {
            let reason: AccessibilityError =
                switch targets[change.target]?.phase {
                case .adding?, .removing?: .unansweredMayHaveRun
                default: .system(.timedOut)
                }
            change.reply.resolve(with: .failure(reason))
        }

        // --- [DELIVERY]

        mutating func receive(
            _ notice: Deferred<ElementNotification<AXElementHandle>, Never>, destroying element: AXElementHandle?, on target: Target, generation: UUID
        ) -> (recipients: [UUID]?, workers: [ProcessRequests])? {
            switch targets[target] {
            case let registration? where registration.generation == generation:
                let held = registration.tickets.filter(\.value.isHeld)
                held.forEach { id, ticket in members[id]?.arrivals.append(Arrival(notice: notice, target: target, ticket: ticket.number)) }
                let retired = element.map { element in targets.keys.filter { $0.element == element } } ?? []
                retired.forEach { targets[$0]?.isDestroyed = true }
                return (held.isEmpty ? nil : Array(held.keys), element == nil ? [] : members.values.map(\.member.sender.worker))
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
            return registration?.phase == .confirmed && held?.isLive == true && held?.number == ticket && (registration?.isDestroyed == false || target.name == .uiElementDestroyed)
        }
    }

    static let callbacks = CallbackRegistry<@Sendable (AXUIElement, CFString, CFDictionary) -> Void>()

    fileprivate let key: Pool.Key
    let ready = Deferred<any NativeObserver, AccessibilityError>()
    private let pool: Pool
    private let queue: DispatchSerialQueue
    private let delivery = DispatchSerialQueue(label: String(reflecting: Arrival.self), qos: .userInitiated)
    private let retirement: ProcessRequests
    private let state = Mutex(State())
    private let turns = AsyncLock(keyedBy: AXElementHandle.self)

    private init(key: Pool.Key, runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)?, pool: Pool, retirement: ProcessRequests) {
        (self.key, self.pool, self.retirement) = (key, pool, retirement)
        queue = DispatchSerialQueue(label: String(reflecting: Self.self), qos: .userInitiated, target: key.process.pid == retirement.calls.localPID ? .main : nil)
        queue.async { [ready] in ready.resolve(with: Result { () throws(AccessibilityError) in try pool.create(key.process, runLoop) }) }
    }

    private func detach() { queue.async { [ready] in ready.result?[case: \.success]?.detach() } }

    // --- [MEMBERSHIP]

    func admit(_ member: Member) { state.withLock { $0.members[member.id] = (member, []) } }

    func receives(_ name: NSAccessibility.Notification, for member: Member) -> Bool {
        let registration = state.withLock { $0.targets[Target(element: member.element, name: name)] }
        return registration?.phase == .confirmed && registration?.isDestroyed == false && registration?.tickets[member.id]?.isLive == true
    }

    func delivers(_ ticket: Int, of name: NSAccessibility.Notification, to member: Member) -> Bool {
        state.withLock { $0.delivers(ticket, on: Target(element: member.element, name: name), to: member.id) }
    }

    func interrupt(_ changes: [Change], for member: Member, cause: AccessibilityError) {
        state.withLock { held in changes.forEach { held.interrupt($0, as: member.id, cause: cause) } }
        flush()
    }

    func withdraw(_ member: Member, throwing cause: AccessibilityError) -> @Sendable () async -> [(name: NSAccessibility.Notification, result: Result<AXError, AccessibilityError>)] {
        let (start, timeout) = (retirement.currentInstant(), member.sender.worker.policy.cleanupTimeout(for: member.sender.timeout))
        let removals = state.withLock { $0.withdraw(member.id, cause: cause) }.map { Change(target: $0, start: start, end: start.advanced(by: timeout)) }
        return { [self] in await retire(removals, within: timeout, until: start.advanced(by: timeout)) }
    }

    private func retire(_ removals: [Change], within timeout: Duration, until end: ContinuousClock.Instant) async -> [(name: NSAccessibility.Notification, result: Result<AXError, AccessibilityError>)]
    {
        let done = Deferred<Void, Never>()
        Task { [self] in
            await Dictionary(grouping: removals, by: \.target.element).concurrentForEach { [self] group in
                _ = try? await turns.withLock(for: group.key) { await clear(group.value, through: Sender(worker: retirement, timeout: timeout)) }
            }
            done.resolve()
            pool.leave(self)
        }
        _ = await retirement.waitUntil(end) { await done.outcome() != nil }
        return removals.compactMap { change in
            state.withLock { $0.expire(change) }
            return switch change.reply.result {
            case nil, .failure(.noSuchProcess)?, .failure(.notOpen)?: nil
            case let result?: (change.target.name, result)
            }
        }
    }

    // --- [REGISTRATION]

    func apply(_ change: Change, adding isAddition: Bool, for member: Member) async {
        let outcome = await Result { () async throws(AccessibilityError) in try await isAddition ? add(change, for: member) : remove(change, for: member) }
        change.reply.resolve(with: outcome)
    }

    private func join(_ change: Change, for member: Member) throws(AccessibilityError) -> AXError? { try state.withLock { held throws(AccessibilityError) in try held.join(change, as: member.id) } }

    private func add(_ change: Change, for member: Member) async throws(AccessibilityError) -> AXError {
        switch try join(change, for: member) {
        case let settled?: return settled
        case nil:
            return try await turns.withLock(for: member.element) { () async throws(AccessibilityError) in
                switch try join(change, for: member) {
                case let settled?: return settled
                case nil:
                    try await reconcile(change, for: member)
                    return try await install(change, for: member)
                }
            }
        }
    }

    private func reconcile(_ change: Change, for member: Member) async throws(AccessibilityError) {
        let removal = Change(target: change.target, start: change.start, end: change.end)
        await clear([removal], through: member.sender)
        let owed = removal.reply.result.flatMap { $0 == .failure(.notOpen) ? nil : $0 }
        let status = try owed?.get() ?? .success
        try AccessibilityError.require(status.confirmsNotificationRemoval, .accessibility(AccessibilityStatus(status)))
    }

    private func install(_ change: Change, for member: Member) async throws(AccessibilityError) -> AXError {
        let (generation, target) = (UUID(), change.target)
        let callback = Self.callbacks.register { [weak self] element, name, info in self?.receive(element, name: name, info: info, on: target, generation: generation) }
        state.withLock { $0.prepare(Registration(element: member.element, generation: generation, callback: callback), for: change, as: member.id) }
        defer { state.withLock { $0.discard(target) } }
        return try await submit(on: member.element, through: member.sender, startingAt: change.start) { [self] native throws(AccessibilityError) in
            try ProcessRequests.send(member.element.element, call: .action, until: change.end) { () throws(AccessibilityError) in
                try state.withLock { held throws(AccessibilityError) in try held.submit(change, as: member.id) }
                let answer = unsafe native.add(target.name.rawValue as CFString, on: member.element.element, context: callback.context)
                state.withLock { $0.answer(target, answer, at: member.sender.worker.currentInstant()) }
                flush()
                return answer
            }
        }
    }

    private func remove(_ change: Change, for member: Member) async throws(AccessibilityError) -> AXError {
        try await turns.withLock(for: member.element) { () async throws(AccessibilityError) in
            switch try state.withLock({ held throws(AccessibilityError) in try held.release(change, as: member.id) }) {
            case let settled?: return settled
            case nil:
                await clear([change], through: member.sender)
                return try change.reply.result.required(or: .missing).get()
            }
        }
    }

    private func clear(_ changes: [Change], through sender: Sender) async {
        let installed = state.withLock { held in changes.map { (change: $0, element: held.installation(of: $0.target)) } }
        await Dictionary(grouping: installed) { $0.element.map { ObjectIdentifier($0.element) } }.values.concurrentForEach { [self] group in
            let outcome = await Result { () async throws(AccessibilityError) in
                let element = try group[0].element.required(or: .notOpen)
                try await submit(on: element, through: sender, startingAt: group[0].change.start) { [self] native in
                    group.forEach { change, _ in
                        change.reply.resolve(with: Result { () throws(AccessibilityError) in try dismiss(change, on: element, from: native, at: sender.worker.currentInstant) })
                    }
                }
            }
            group.forEach { change, _ in change.reply.resolve(with: outcome.flatMap { _ in .failure(.missing) }) }
        }
    }

    private func dismiss(_ change: Change, on element: AXElementHandle, from native: any NativeObserver, at now: () -> ContinuousClock.Instant) throws(AccessibilityError) -> AXError {
        try ProcessRequests.send(element.element, call: .action, until: change.end) { () throws(AccessibilityError) in
            switch try state.withLock({ held throws(AccessibilityError) in try held.dismiss(change) }) {
            case nil: return .success
            case let registration?:
                registration.callback.cancel()
                let answer = native.remove(change.target.name.rawValue as CFString, on: element.element)
                state.withLock { $0.dismissed(change, answer, at: now()) }
                return answer
            }
        }
    }

    private func submit<Value: Sendable>(
        on element: AXElementHandle, through sender: Sender, startingAt start: ContinuousClock.Instant, _ operation: @escaping @Sendable (any NativeObserver) throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value {
        let native = try ready.result.required(or: .notOpen).get()
        let options = RequestOptions(ignoresCircuit: sender.worker === retirement, call: .action, timeout: sender.timeout, start: start, registrar: queue, target: element, owner: sender.owner)
        return try await sender.worker.perform(options) { () throws(AccessibilityError) in try operation(native) }
    }

    // --- [DELIVERY]

    private func receive(_ element: AXUIElement, name: CFString, info: CFDictionary, on target: Target, generation: UUID) {
        let notice = Deferred<ElementNotification<AXElementHandle>, Never>()
        let destroyed = NSAccessibility.Notification(rawValue: name as String) == .uiElementDestroyed ? AXElementHandle(element) : nil
        let reception = state.withLock { $0.receive(notice, destroying: destroyed, on: target, generation: generation) }
        switch (destroyed, reception) {
        case (let sender?, let reception?): ProcessRequests.destroy(sender, forgottenBy: reception.workers)
        default: ()
        }
        switch reception?.recipients {
        case let recipients?:
            delivery.async { [self] in
                notice.resolve(ElementNotification(element, name: name, info: info, target: target.element.element))
                deliver(to: recipients)
            }
        case nil: ()
        }
    }

    private func flush() { delivery.async { [self] in deliver(to: state.withLock { Array($0.members.keys) }) } }

    private func deliver(to ids: [UUID]) {
        ids.forEach { id in
            state.withLock { $0.settled(for: id) }.forEach { arrival in
                let recipient = state.withLock { held in held.delivers(arrival.ticket, on: arrival.target, to: id) ? held.members[id]?.member : nil }
                switch (recipient, arrival.notice.result) {
                case (let member?, .success(let notice)?): member.receive(notice, arrival.ticket)
                default: ()
                }
            }
        }
    }
}
