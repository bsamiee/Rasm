package import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import Concurrency
@unsafe @preconcurrency package import CoreFoundation
internal import Dispatch
internal import Encoding
internal import OrderedCollections
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

struct ObservationOptions: Sendable {
    let worker: ProcessRequests
    var element: AXUIElement?
    var owner: ProcessRequests?
    var timeout: Duration?
    var runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)?
    let start: ContinuousClock.Instant
}

package final class AXObserverSession: Sendable {
    private struct State: Sendable {
        var observer: SharedObserver?
        var failure: AccessibilityError?
        var hooks: [@Sendable () -> Void] = []

        var ending: Result<Void, AccessibilityError>? { observer == nil ? failure.map(Result.failure) ?? .success(()) : nil }
    }

    private let member: SharedObserver.Member
    private let finish: @Sendable (AccessibilityError?) -> Void
    private let state: Mutex<State>
    private let turns = AsyncLock<Never>()
    private let retired = Deferred<[(name: NSAccessibility.Notification, result: Result<AXError, AccessibilityError>)], Never>()
    let ended = Deferred<Void, Never>()

    init(
        _ options: ObservationOptions, ending finish: @escaping @Sendable (AccessibilityError?) -> Void,
        receiving receive: @escaping @Sendable (ElementNotification<AXElementHandle>, SharedObserver.Change) -> Void
    ) async throws(AccessibilityError) {
        let (worker, owner) = (options.worker, options.owner)
        let process = try worker.identity.required(or: .unsupported)
        let interval = options.timeout ?? worker.policy.messagingTimeout
        let end = ProcessRequests.deadline(after: interval, startingAt: options.start)
        try worker.check(owner?.identity)
        try AccessibilityError.require(interval >= .zero, .init(.illegalArgument))
        try AccessibilityError.require(end.map { worker.currentInstant() < $0 } ?? true, .system(.timedOut))
        let observer = worker.calls.observers.join(process, on: options.runLoop, for: worker)
        state = Mutex(State(observer: observer))
        member = SharedObserver.Member(element: AXElementHandle(options.element ?? worker.application), sender: .init(worker: worker, owner: owner?.identity, timeout: options.timeout))
        self.finish = finish
        member.active.enter()
        observer.admit(member, receiving: receive)
        do throws(AccessibilityError) {
            defer { member.active.leave() }
            try [worker, owner === worker ? nil : owner].compactMap(\.self).forEach { process throws(AccessibilityError) in try follow(process) }
            try await interruption(of: observer.ready, until: end)?.raise()
            try worker.check(owner?.identity)
        } catch {
            invalidate(throwing: error)
            await retirement()
            throw error
        }
    }

    deinit { invalidate() }

    package var ending: Result<Void, AccessibilityError>? { state.withLock(\.ending) }

    private func interruption<Value>(of pending: Deferred<Value, AccessibilityError>, until end: ContinuousClock.Instant?) async -> AccessibilityError? {
        let ready: @Sendable () async -> Bool = { [ended] in await Task.race({ await pending.outcome() != nil }, against: { await ended.outcome().map { _ in .success(false) } }) }
        let isReady: Bool? =
            switch end {
            case let end? where member.sender.worker.currentInstant() >= end: nil
            case _ where pending.isResolved: true
            case let end?: await member.sender.worker.waitUntil(end, ready)
            case nil: await ready()
            }
        return switch (isReady, ending) {
        case (_, .failure(let reason)?): reason
        case (true?, nil): pending.result?.failure
        case (nil, nil): .system(.timedOut)
        default: .cancelled
        }
    }

    // --- [REGISTRATION]

    @concurrent package func changeNotifications(
        adding additions: [NSAccessibility.Notification] = [], removing removals: [NSAccessibility.Notification] = [], startingAt start: ContinuousClock.Instant? = nil
    ) async -> [NSAccessibility.Notification: Result<AXError, AccessibilityError>] {
        let worker = member.sender.worker
        let start = start ?? worker.currentInstant()
        let end = ProcessRequests.deadline(after: member.sender.timeout ?? worker.policy.messagingTimeout, startingAt: start)
        let names = OrderedSet(removals).union(additions)
        let changes = names.map { SharedObserver.Change(target: .init(element: member.element, name: $0), start: start, end: end, now: worker.currentInstant) }
        let admission = state.withLock { held in
            held.observer.map { observer in
                member.active.enter()
                return (observer: observer, active: member.active)
            }
        }
        defer { admission?.active.leave() }
        return if let observer = admission?.observer, !Task.isCancelled, !changes.isEmpty {
            await withTaskCancellationHandler {
                let done = Deferred<Void, AccessibilityError>()
                let job = Task { [turns, member, added = Set(additions)] in
                    do throws(CancellationError) {
                        try await turns.withLock {
                            do throws(AccessibilityError) {
                                for change in changes { try await observer.apply(change, adding: added.contains(change.target.name), for: member) }
                                done.resolve()
                            } catch { done.resolve(with: .failure(error)) }
                        }
                    } catch { done.resolve(with: .failure(.cancelled)) }
                }
                switch await interruption(of: done, until: end) {
                case let cause?:
                    observer.interrupt(changes, for: member, cause: cause)
                    job.cancel()
                case nil: break
                }
                let failure = ending?.failure ?? .cancelled
                return Dictionary(uniqueKeysWithValues: changes.map { ($0.target.name, $0.result?.mapError { $0 == .cancelled ? failure : $0 } ?? .failure(.missing)) })
            } onCancel: {
                observer.interrupt(changes, for: member, cause: .cancelled)
            }
        } else { Dictionary(uniqueKeysWithValues: names.map { [failure = ending?.failure ?? .cancelled] in ($0, .failure(failure)) }) }
    }

    package func receives(_ name: NSAccessibility.Notification) -> Bool { state.withLock(\.observer)?.receives(name, for: member) == true }

    func delivers(_ ticket: SharedObserver.Change) -> Bool { state.withLock(\.observer)?.delivers(ticket, to: member) == true }

    // --- [LIFETIME]

    private func follow(_ process: ProcessRequests) throws(AccessibilityError) {
        let release = try process.onClose(joining: { [retired] in _ = await retired.wait() }, { [weak self] reason in self?.invalidate(throwing: reason) })
        do throws(AccessibilityError) {
            try state.withLock { held throws(AccessibilityError) in
                try AccessibilityError.require(held.observer != nil, held.failure ?? .cancelled)
                held.hooks.append(release)
            }
        } catch {
            release()
            throw error
        }
    }

    @discardableResult package func invalidate(throwing failure: AccessibilityError? = nil) -> Bool {
        let leaving = state.withLock { held in
            held.observer.take().map { observer in
                held.failure = failure
                return (observer, exchange(&held.hooks, with: []))
            }
        }
        switch leaving {
        case nil: return false
        case (let observer, let hooks)?:
            let retire = observer.withdraw(member, throwing: failure ?? .cancelled)
            ended.resolve()
            finish(failure)
            Task.detached { [active = member.active, retired] in
                let removals = await retire()
                active.notify(queue: .global()) {
                    retired.resolve(removals)
                    hooks.forEach { $0() }
                }
            }
            return true
        }
    }

    @discardableResult package func retirement() async -> [(name: NSAccessibility.Notification, result: Result<AXError, AccessibilityError>)] { await retired.wait().get() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessRequests {
    package func observe(
        on element: AXUIElement? = nil, owner: ProcessRequests? = nil, timeout: Duration? = nil, runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)? = nil,
        startingAt start: ContinuousClock.Instant? = nil, ending: @escaping @Sendable (AccessibilityError?) -> Void = { _ in },
        handler: @escaping @Sendable (ElementNotification<AXElementHandle>) -> Void
    ) async throws(AccessibilityError) -> AXObserverSession {
        try await AXObserverSession(
            .init(worker: self, element: element, owner: owner, timeout: timeout, runLoop: runLoop, start: start ?? currentInstant()), ending: ending, receiving: { notice, _ in handler(notice) })
    }
}
