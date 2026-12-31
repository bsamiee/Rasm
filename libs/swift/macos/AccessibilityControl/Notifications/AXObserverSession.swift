package import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import Concurrency
@unsafe @preconcurrency package import CoreFoundation
internal import Dispatch
internal import Encoding
internal import Foundation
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
        var ending: Result<Void, AccessibilityError>?
        var hooks: [@Sendable () -> Void] = []
    }

    private let member: SharedObserver.Member
    private let observer: SharedObserver
    private let finish: @Sendable (AccessibilityError?) -> Void
    private let state = Mutex(State())
    private let turns = AsyncLock<Never>()
    private let retired = Deferred<[(name: NSAccessibility.Notification, result: Result<AXError, AccessibilityError>)], Never>()
    let ended = Deferred<Void, Never>()

    init(
        _ options: ObservationOptions, ending finish: @escaping @Sendable (AccessibilityError?) -> Void, receiving receive: @escaping @Sendable (ElementNotification<AXElementHandle>, Int) -> Void
    ) async throws(AccessibilityError) {
        let (worker, owner) = (options.worker, options.owner)
        let process = try worker.identity.required(or: .unsupported)
        let interval = options.timeout ?? worker.policy.messagingTimeout
        let end = ProcessRequests.deadline(after: interval, startingAt: options.start)
        try worker.check(owner?.identity)
        try AccessibilityError.require(interval >= .zero, .init(.illegalArgument))
        try AccessibilityError.require(end.map { worker.currentInstant() < $0 } ?? true, .system(.timedOut))
        observer = worker.calls.observers.join(process, on: options.runLoop, for: worker)
        member = SharedObserver.Member(element: AXElementHandle(options.element ?? worker.application), sender: .init(worker: worker, owner: owner?.identity, timeout: options.timeout))
        self.finish = finish
        member.active.enter()
        observer.admit(member, receiving: receive)
        do throws(AccessibilityError) {
            defer { member.active.leave() }
            try [worker, owner === worker ? nil : owner].compactMap(\.self).forEach { process throws(AccessibilityError) in try follow(process) }
            try await interruption(of: observer.ready, until: end)?.raise()
            _ = try observer.ready.result.required(or: .missing).get()
            try worker.check(owner?.identity)
        } catch {
            invalidate(throwing: error)
            await retirement()
            throw error
        }
    }

    deinit { invalidate() }

    package var ending: Result<Void, AccessibilityError>? { state.withLock(\.ending) }

    private func interruption<Value, Failure>(of pending: Deferred<Value, Failure>, until end: ContinuousClock.Instant?) async -> AccessibilityError? {
        let ready: @Sendable () async -> Bool = { [ended] in await Task.race({ await pending.outcome() != nil }, against: { await ended.outcome().map { _ in .success(false) } }) }
        let isReady: Bool? =
            switch end {
            case let end?: await member.sender.worker.waitUntil(end, ready)
            case nil: await ready()
            }
        return switch (isReady, ending) {
        case (_, .failure(let reason)?): reason
        case (true?, nil): nil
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
        let added = Set(additions)
        let changes = OrderedSet(removals).union(additions).map { SharedObserver.Change(target: .init(element: member.element, name: $0), start: start, end: end, now: worker.currentInstant) }
        let refusal = state.withLock { held -> AccessibilityError? in
            let reason = held.ending.map { $0.failure ?? .cancelled } ?? (Task.isCancelled || changes.isEmpty ? .cancelled : nil)
            (reason == nil ? member.active : nil)?.enter()
            return reason
        }
        switch refusal {
        case let error?: return Dictionary(uniqueKeysWithValues: changes.map { ($0.target.name, .failure(error)) })
        case nil: break
        }
        defer { member.active.leave() }
        let done = Deferred<Void, Never>()
        let job = Task { [turns, observer, member] in
            defer { done.resolve() }
            _ = try? await turns.withLock { await changes.async.forEach { change in await observer.apply(change, adding: added.contains(change.target.name), for: member) } }
        }
        let interrupted = await interruption(of: done, until: end)
        let cause = ending?.failure ?? interrupted ?? .cancelled
        switch interrupted {
        case .some:
            observer.interrupt(changes, for: member, cause: cause)
            job.cancel()
        case nil: break
        }
        return Dictionary(uniqueKeysWithValues: changes.map { change in (change.target.name, change.reply.result.flatMap { $0 == .failure(.cancelled) ? nil : $0 } ?? .failure(cause)) })
    }

    package func receives(_ name: NSAccessibility.Notification) -> Bool { !ended.isResolved && observer.receives(name, for: member) }

    func delivers(_ ticket: Int, of name: NSAccessibility.Notification) -> Bool { !ended.isResolved && observer.delivers(ticket, of: name, to: member) }

    // --- [LIFETIME]

    private func follow(_ process: ProcessRequests) throws(AccessibilityError) {
        let release = try process.onClose(joining: { [retired] in _ = await retired.wait() }, { [weak self] reason in self?.invalidate(throwing: reason) })
        let ending = state.withLock { held in
            held.hooks.append(contentsOf: held.ending == nil ? [release] : [])
            return held.ending
        }
        (ending == nil ? nil : release)?()
        try ending?.get()
    }

    @discardableResult package func invalidate(throwing failure: AccessibilityError? = nil) -> Bool {
        let hooks = state.withLock { held in
            let isFirst = held.ending == nil
            held.ending = held.ending ?? failure.map(Result.failure) ?? .success(())
            return isFirst ? exchange(&held.hooks, with: []) : nil
        }
        switch hooks {
        case nil: return false
        case let hooks?:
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
