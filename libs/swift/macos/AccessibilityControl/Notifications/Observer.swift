public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
package import Concurrency
@unsafe @preconcurrency public import CoreFoundation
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
        let admitted = state.withLock { held in
            switch held.observer {
            case let observer? where !Task.isCancelled && !changes.isEmpty:
                member.active.enter()
                return Optional(observer)
            case .some, nil: return nil
            }
        }
        switch admitted {
        case nil: return Dictionary(uniqueKeysWithValues: names.map { [failure = ending?.failure ?? .cancelled] in ($0, .failure(failure)) })
        case let observer?:
            defer { member.active.leave() }
            return await withTaskCancellationHandler {
                let done = Deferred<Void, AccessibilityError>()
                let job = Task { [turns, member, added = Set(additions)] in
                    do throws(CancellationError) {
                        try await turns.withLock {
                            do throws(AccessibilityError) {
                                for change in changes { try await observer.apply(change, operation: added.contains(change.target.name) ? .add : .remove, for: member) }
                                done.resolve()
                            } catch { done.resolve(with: .failure(error)) }
                        }
                    } catch { done.resolve(with: .failure(.cancelled)) }
                }
                defer { job.cancel() }
                let reason = await interruption(of: done, until: end)
                observer.interrupt(changes, for: member, cause: reason)
                let failure = ending?.failure ?? .cancelled
                return Dictionary(uniqueKeysWithValues: changes.map { ($0.target.name, $0.result?.mapError { $0 == .cancelled ? failure : $0 } ?? .failure(.missing)) })
            } onCancel: {
                observer.interrupt(changes, for: member, cause: .cancelled)
            }
        }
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
                await active.wait()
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

// --- [STREAM] --------------------------------------------------------------------------

public final class NotificationStream<Reference: Hashable & Sendable>: AsyncSequence, Sendable {
    fileprivate struct Entry: Sendable {
        let index: Int
        let ticket: SharedObserver.Change
        var notice: ElementNotification<AXElementHandle>
    }

    fileprivate final class Feed: Sendable {
        private let broadcast = Broadcast<Entry>()
        private let policy: AsyncStream<Entry>.Continuation.BufferingPolicy
        private let state: Mutex<(opening: AsyncStream<Entry>?, count: Int)>

        init(_ limit: AsyncStream<ElementNotification<Reference>>.Continuation.BufferingPolicy) {
            policy =
                switch limit {
                case .bufferingOldest(let limit): .bufferingOldest(limit)
                case .bufferingNewest(let limit): .bufferingNewest(limit)
                case .unbounded: .unbounded
                @unknown default: .unbounded
                }
            state = Mutex((broadcast.stream(bufferingPolicy: policy), 0))
        }

        var count: Int { state.withLock(\.count) }

        func publish(_ notice: ElementNotification<AXElementHandle>, ticket: SharedObserver.Change) {
            state.withLock { held in
                let drain = broadcast.enqueue(element: Entry(index: held.count, ticket: ticket, notice: notice))
                held.count += drain == nil ? 0 : 1
                return drain
            }?()
        }

        func subscribe() -> (events: AsyncStream<Entry>, next: Int) { state.withLock { held in held.opening.take().map { ($0, 0) } ?? (broadcast.stream(bufferingPolicy: policy), held.count) } }

        func close() {
            extendLifetime(state.withLock { $0.opening.take() })
            broadcast.finish()
        }
    }

    public struct AsyncIterator: AsyncIteratorProtocol, ~Sendable {
        private let stream: NotificationStream
        private var events: AsyncStream<Entry>.Iterator?
        private var expected: Int
        public private(set) var missed = 0

        fileprivate init(_ stream: NotificationStream) {
            let (events, next) = stream.feed.subscribe()
            (self.stream, self.events, expected) = (stream, events.makeAsyncIterator(), next)
        }

        public mutating func next(isolation actor: isolated (any Actor)?) async throws(AccessibilityError) -> ElementNotification<Reference>? {
            var reader = events.take()
            let previous = missed
            while !Task.isCancelled, let entry = await reader?.next(isolation: actor), !Task.isCancelled {
                missed += entry.index - expected
                expected = entry.index + 1
                switch stream.current(entry, missing: missed - previous) {
                case let notice?:
                    let value = try notice.get()
                    events = reader
                    return value
                case nil: continue
                }
            }
            switch reader {
            case nil: return nil
            case .some:
                try AccessibilityError.checkCancellation()
                missed += stream.feed.count - expected
                try stream.session.ending?.get()
                return nil
            }
        }
    }

    private let feed: Feed
    private let session: AXObserverSession
    private let bind: @Sendable (ElementNotification<AXElementHandle>) throws(AccessibilityError) -> ElementNotification<Reference>
    public let registrations: [NSAccessibility.Notification: Result<AXError, AccessibilityError>]

    init(
        _ names: [NSAccessibility.Notification], through options: ObservationOptions, requiringAll: Bool, bufferingPolicy: AsyncStream<ElementNotification<Reference>>.Continuation.BufferingPolicy,
        binding bind: @escaping @Sendable (ElementNotification<AXElementHandle>) throws(AccessibilityError) -> ElementNotification<Reference>
    ) async throws(AccessibilityError) {
        let feed = Feed(bufferingPolicy)
        let session = try await AXObserverSession(options, ending: { _ in feed.close() }, receiving: { notice, ticket in feed.publish(notice, ticket: ticket) })
        let registrations = await withTaskCancellationHandler {
            await session.changeNotifications(adding: names, startingAt: options.start)
        } onCancel: {
            session.invalidate(throwing: .cancelled)
        }
        (self.feed, self.session, self.bind, self.registrations) = (feed, session, bind, registrations)
        let refusals = names.lazy.compactMap { name -> AccessibilityError? in
            switch registrations[name] {
            case .success(let status)?: status.isRegistrationAccepted ? nil : AccessibilityError(status, call: .action)
            case .failure(let error)?: error
            case nil: .missing
            }
        }
        let admission: Result<Void, AccessibilityError> =
            switch (requiringAll, names.first, refusals.first) {
            case (true, nil, _): .failure(.init(.illegalArgument))
            case (true, .some, let refusal?): .failure(refusal)
            case (true, .some, nil), (false, _, _): .success(())
            }
        do throws(AccessibilityError) {
            try session.ending?.get()
            try AccessibilityError.checkCancellation()
            try admission.get()
        } catch {
            await close(throwing: error)
            throw error
        }
    }

    public var ending: Result<Void, AccessibilityError>? { session.ending }

    package var ended: Concurrency.Deferred<Void, Never> { session.ended }

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(self) }

    private func current(_ entry: Entry, missing missed: Int) -> Result<ElementNotification<Reference>, AccessibilityError>? {
        var notice = entry.notice
        notice.missed = missed
        let bound = Result { () throws(AccessibilityError) in try bind(notice) }
        return !Task.isCancelled && session.delivers(entry.ticket) ? bound : nil
    }

    // --- [REGISTRATION]

    public func receives(_ name: NSAccessibility.Notification) -> Bool { session.receives(name) }

    public func changeNotifications(
        adding additions: [NSAccessibility.Notification] = [], removing removals: [NSAccessibility.Notification] = []
    ) async -> [NSAccessibility.Notification: Result<AXError, AccessibilityError>] { await session.changeNotifications(adding: additions, removing: removals) }

    package func finish(throwing failure: AccessibilityError? = nil) { session.invalidate(throwing: failure) }

    @discardableResult public func close(throwing failure: AccessibilityError? = nil) async -> [(name: NSAccessibility.Notification, result: Result<AXError, AccessibilityError>)] {
        finish(throwing: failure)
        return await session.retirement()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessRequests {
    package func notifications(
        for names: [NSAccessibility.Notification], on element: AXUIElement? = nil, startingAt start: ContinuousClock.Instant
    ) async throws(AccessibilityError) -> NotificationStream<AXElementHandle> {
        try await NotificationStream(names, through: .init(worker: self, element: element, start: start), requiringAll: true, bufferingPolicy: .unbounded) { $0 }
    }
}

extension Element {
    public func notifications(
        _ names: [NSAccessibility.Notification] = [], requiringAll: Bool = false, bufferingPolicy: AsyncStream<ElementNotification<Element>>.Continuation.BufferingPolicy = .unbounded,
        runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)? = nil
    ) async throws(AccessibilityError) -> NotificationStream<Element> {
        let start = client.currentInstant()
        let worker = try client.worker(for: receiver())
        let owner = try self.owner.map { process throws(AccessibilityError) in try client.worker(for: process) }
        let options = ObservationOptions(worker: worker, element: element, owner: owner, timeout: requestTimeout(), runLoop: runLoop, start: start)
        return try await NotificationStream(names, through: options, requiringAll: requiringAll, bufferingPolicy: bufferingPolicy) { notice throws(AccessibilityError) in
            try client.requireOpen()
            return try notice.delivered(to: self)
        }
    }

    public func withNotifications<Value>(
        _ names: [NSAccessibility.Notification], requiringAll: Bool = false, bufferingPolicy: AsyncStream<ElementNotification<Element>>.Continuation.BufferingPolicy = .unbounded,
        runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)? = nil, isolation: isolated (any Actor)? = #isolation, _ body: (NotificationStream<Element>) async throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value {
        try await withNotifications(names, requiringAll: requiringAll, bufferingPolicy: bufferingPolicy, runLoop: runLoop, mapping: { $0 }, isolation: isolation, body)
    }

    public func withNotifications<Value, Failure: Error>(
        _ names: [NSAccessibility.Notification], requiringAll: Bool = false, bufferingPolicy: AsyncStream<ElementNotification<Element>>.Continuation.BufferingPolicy = .unbounded,
        runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)? = nil, mapping: (AccessibilityError) -> Failure, isolation _: isolated (any Actor)? = #isolation,
        _ body: (NotificationStream<Element>) async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let stream = try await Result { () async throws(AccessibilityError) in try await notifications(names, requiringAll: requiringAll, bufferingPolicy: bufferingPolicy, runLoop: runLoop) }
            .mapError(mapping).get()
        defer { await stream.close() }
        func requireActive() throws(Failure) {
            try stream.ending?.mapError(mapping).get()
            try Result(catching: client.requireOpen).mapError(mapping).get()
        }
        return try await withTaskCancellationHandler { () async throws(Failure) in
            try requireActive()
            let value = try await body(stream)
            try requireActive()
            return value
        } onCancel: {
            stream.finish(throwing: .cancelled)
        }
    }
}
