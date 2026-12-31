package import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
internal import Concurrency
@unsafe @preconcurrency package import CoreFoundation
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
    private let handler: Revocable<@Sendable (ElementNotification<AXElementHandle>, Int) -> Void>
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
        let handler = Revocable(receive)
        observer = worker.calls.observers.join(process, on: options.runLoop, for: worker)
        member = SharedObserver.Member(
            id: UUID(), element: AXElementHandle(options.element ?? worker.application), sender: .init(worker: worker, owner: owner?.identity, timeout: options.timeout),
            receive: { notice, ticket in handler.use { receive in receive(notice, ticket) } })
        (self.handler, self.finish) = (handler, finish)
        observer.admit(member)
        do throws(AccessibilityError) {
            try ([worker] + [owner].compactMap(\.self).filter { $0 !== worker }).forEach { process throws(AccessibilityError) in try follow(process) }
            try await interruption(of: observer.ready, until: deadline(startingAt: options.start))?.raise()
            _ = try observer.ready.result.required(or: .missing).get()
            try worker.check(owner?.identity)
        } catch {
            invalidate(throwing: error)
            await retirement()
            throw error
        }
    }

    deinit { invalidate() }

    var ending: Result<Void, AccessibilityError>? { state.withLock(\.ending) }

    private func deadline(startingAt start: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        let sender = member.sender
        return sender.worker.deadline(after: sender.timeout ?? sender.worker.policy.messagingTimeout, startingAt: start)
    }

    private func interruption<Value, Failure>(of pending: Deferred<Value, Failure>, until end: ContinuousClock.Instant?) async -> AccessibilityError? {
        let ready: @Sendable () async -> Bool = { [ended] in await Task.race({ await pending.outcome() != nil }, against: { await ended.outcome().map { _ in .success(false) } }) }
        let isReady: Bool? =
            switch end {
            case let end?: await member.sender.worker.waitUntil(end, ready)
            case nil: await ready()
            }
        return switch (isReady, ending) {
        case (true?, _): nil
        case (_, .failure(let reason)?): reason
        case (nil, nil): .system(.timedOut)
        default: .cancelled
        }
    }

    // --- [REGISTRATION]

    @concurrent package func changeNotifications(
        adding additions: [NSAccessibility.Notification] = [], removing removals: [NSAccessibility.Notification] = [], startingAt start: ContinuousClock.Instant? = nil
    ) async -> [NSAccessibility.Notification: Result<AXError, AccessibilityError>] {
        let start = start ?? member.sender.worker.currentInstant()
        let end = deadline(startingAt: start)
        let added = Set(additions)
        let changes = OrderedSet(removals).union(additions).map { SharedObserver.Change(target: .init(element: member.element, name: $0), start: start, end: end) }
        let done = Deferred<Void, Never>()
        let job = Task { [turns, observer, member] in
            _ = try? await turns.withLock { await changes.concurrentForEach(maxConcurrent: 1) { await observer.apply($0, adding: added.contains($0.target.name), for: member) } }
            done.resolve()
        }
        let interrupted = await interruption(of: done, until: end)
        let cause = ending?.failure ?? interrupted ?? .cancelled
        observer.interrupt(changes, for: member, cause: cause)
        job.cancel()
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
            handler.revoke()
            ended.resolve()
            finish(failure)
            Task.detached { [handler, retired] in
                let removals = await retire()
                _ = await handler.drained.wait()
                retired.resolve(removals)
                hooks.forEach { $0() }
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
