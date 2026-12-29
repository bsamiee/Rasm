public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
public import Combine
package import Concurrency
@unsafe @preconcurrency public import CoreFoundation
import Processes
import os

// --- [TYPES] ---------------------------------------------------------------------------

package final class NotificationStream: AsyncSequence, Sendable {
    package struct AsyncIterator: AsyncIteratorProtocol, ~Sendable {
        var events: AsyncStream<ElementNotification<AXElementHandle>>.Iterator?
        let stream: NotificationStream

        package mutating func next(isolation actor: isolated (any Actor)?) async throws(AccessibilityError) -> ElementNotification<AXElementHandle>? {
            switch events.take() {
            case nil: return nil
            case var iterator?:
                let incoming = await iterator.next(isolation: actor)
                switch (Task.isCancelled, incoming) {
                case (true, _): stream.finish(throwing: .cancelled)
                case (false, let notice?) where stream.session.ending == nil:
                    events = iterator
                    return notice
                default: ()
                }
                try stream.session.ending?.get()
                return nil
            }
        }
    }

    let session: AXObserverSession
    let cleanupTimeout: Duration
    let registrations: [NSAccessibility.Notification: AXError]
    let events: AsyncStream<ElementNotification<AXElementHandle>>

    init(
        _ names: [NSAccessibility.Notification], from worker: ProcessRequests, on element: AXUIElement?, owner: ProcessRequests? = nil, timeout: Duration? = nil,
        runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)? = nil, bufferingPolicy: AsyncStream<ElementNotification<AXElementHandle>>.Continuation.BufferingPolicy = .unbounded,
        acceptingRefusals: Bool = false
    ) async throws(AccessibilityError) {
        let (events, delivery) = AsyncStream<ElementNotification<AXElementHandle>>.makeStream(bufferingPolicy: bufferingPolicy)
        cleanupTimeout = worker.policy.cleanupTimeout(for: timeout)
        let session = try await worker.observe(on: element, owner: owner, timeout: timeout, runLoop: runLoop, ending: { _ in delivery.finish() }, handler: { delivery.yield($0) })
        delivery.onTermination = { [weak session] termination in
            switch termination {
            case .cancelled: session?.invalidate(throwing: .cancelled)
            default: ()
            }
        }
        let registrations = await withTaskCancellationHandler {
            await session.changeNotifications(adding: names)
        } onCancel: {
            session.invalidate(throwing: .cancelled)
        }
        (self.events, self.session, self.registrations) = (events, session, registrations)
        do throws(AccessibilityError) {
            try session.ending?.get()
            try AccessibilityError.checkCancellation()
            try worker.identity?.requireLiving()
            try owner?.identity?.requireLiving()
            switch (acceptingRefusals, names.isEmpty) {
            case (true, _): break
            case (false, true): throw .init(.illegalArgument, process: worker.pid)
            case (false, false):
                let replies = names.map { registrations[$0] ?? AXError.failure }
                try replies.first { !$0.isRegistrationAccepted }?.check(process: worker.pid, call: .action)
            }
        } catch {
            await close(throwing: error)
            throw error
        }
    }

    package var detached: Concurrency.Deferred<Void, Never> { session.detached }

    package func makeAsyncIterator() -> AsyncIterator { AsyncIterator(events: events.makeAsyncIterator(), stream: self) }

    package func close(throwing failure: AccessibilityError? = nil) async {
        finish(throwing: failure)
        switch detached.isResolved {
        case true: return
        case false: await withTaskCancellationShield { [detached, cleanupTimeout] in _ = await Task.withDeadline(in: cleanupTimeout, clock: ContinuousClock()) { _ = await detached.outcome() } }
        }
    }

    package func finish(throwing failure: AccessibilityError? = nil) { session.invalidate(throwing: failure) }
}

public struct ElementObservation: AsyncSequence, Sendable {
    public struct AsyncIterator: AsyncIteratorProtocol, ~Sendable {
        fileprivate var events: NotificationStream.AsyncIterator?
        fileprivate let observation: ElementObservation

        public mutating func next() async throws(AccessibilityError) -> ElementNotification<AccessibilityControl.Element>? { try await next(isolation: #isolation) }

        public mutating func next(isolation actor: isolated (any Actor)?) async throws(AccessibilityError) -> ElementNotification<AccessibilityControl.Element>? {
            do throws(AccessibilityError) {
                let incoming = try await events?.next(isolation: actor)
                return try incoming.flatMap { notice throws(AccessibilityError) in
                    let event = try notice.delivered(to: observation.target)
                    switch try observation.stream.session.ending?.get() {
                    case nil:
                        try observation.target.client.requireOpen()
                        return event
                    case .some: return nil
                    }
                }
            } catch {
                events = nil
                observation.stream.finish(throwing: error)
                try observation.stream.session.ending?.mapError { $0.located(file: observation.file, line: observation.line) }.get()
                return nil
            }
        }
    }

    fileprivate let stream: NotificationStream
    private let target: AccessibilityControl.Element
    private let file: StaticString
    private let line: UInt

    fileprivate init(
        _ names: [NSAccessibility.Notification], of target: AccessibilityControl.Element, runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)?, file: StaticString, line: UInt,
        bufferingPolicy: AsyncStream<ElementNotification<AccessibilityControl.Element>>.Continuation.BufferingPolicy = .unbounded, acceptingRefusals: Bool = false
    ) async throws(AccessibilityError) {
        let policy: AsyncStream<ElementNotification<AXElementHandle>>.Continuation.BufferingPolicy =
            switch bufferingPolicy {
            case .unbounded: .unbounded
            case .bufferingOldest(let limit): .bufferingOldest(limit)
            case .bufferingNewest(let limit): .bufferingNewest(limit)
            @unknown default: .unbounded
            }
        let worker = try target.client.worker(for: target.receiver())
        let owner = try target.owner.map { process throws(AccessibilityError) in try target.client.worker(for: process) }
        stream = try await NotificationStream(
            names, from: worker, on: target.element, owner: owner, timeout: target.messagingTimeout, runLoop: runLoop, bufferingPolicy: policy, acceptingRefusals: acceptingRefusals)
        (self.target, self.file, self.line) = (target, file, line)
    }

    public var registrations: [NSAccessibility.Notification: AXError] { stream.registrations }

    // --- [REGISTRATION]

    public func add(_ notifications: [NSAccessibility.Notification]) async -> [NSAccessibility.Notification: AXError] { await stream.session.changeNotifications(adding: notifications) }

    public func remove(_ notifications: [NSAccessibility.Notification]) async -> [NSAccessibility.Notification: AXError] { await stream.session.changeNotifications(removing: notifications) }

    // --- [DELIVERY]

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(events: stream.makeAsyncIterator(), observation: self) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Element {
    public func withNotifications<Value>(
        _ names: [NSAccessibility.Notification], bufferingPolicy: AsyncStream<ElementNotification<Element>>.Continuation.BufferingPolicy = .unbounded,
        runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)? = nil, file: StaticString = #fileID, line: UInt = #line, isolation: isolated (any Actor)? = #isolation,
        _ body: (ElementObservation) async throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value {
        try await withNotifications(names, bufferingPolicy: bufferingPolicy, runLoop: runLoop, file: file, line: line, mapping: { $0 }, isolation: isolation, body)
    }

    public func withNotifications<Value, Failure: Error>(
        _ names: [NSAccessibility.Notification], bufferingPolicy: AsyncStream<ElementNotification<Element>>.Continuation.BufferingPolicy = .unbounded,
        runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)? = nil, file: StaticString = #fileID, line: UInt = #line, mapping: (AccessibilityError) -> Failure,
        isolation _: isolated (any Actor)? = #isolation, _ body: (ElementObservation) async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        func located(_ error: AccessibilityError) -> Failure { mapping(error.located(file: file, line: line)) }
        let observing = try await Result { () async throws(AccessibilityError) in
            try await ElementObservation(names, of: self, runLoop: runLoop, file: file, line: line, bufferingPolicy: bufferingPolicy, acceptingRefusals: true)
        }.mapError(located).get()
        defer { await observing.stream.close() }
        func active() throws(Failure) {
            try observing.stream.session.ending?.mapError(located).get()
            try Result(catching: client.requireOpen).mapError(located).get()
        }
        return try await withTaskCancellationHandler { () async throws(Failure) in
            try active()
            let value = try await body(observing)
            try active()
            return value
        } onCancel: {
            observing.stream.finish(throwing: .cancelled)
        }
    }

    public func observe(
        _ first: NSAccessibility.Notification, _ additional: NSAccessibility.Notification..., runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)? = nil, file: StaticString = #fileID, line: UInt = #line,
        completion: @escaping @Sendable (Result<Void, AccessibilityError>) -> Void = { _ in }, receiving receive: @escaping @Sendable (ElementNotification<Element>) -> Void
    ) async throws(AccessibilityError) -> AnyCancellable {
        do throws(AccessibilityError) {
            let observing = try await ElementObservation([first] + additional, of: self, runLoop: runLoop, file: file, line: line)
            let callback = OSAllocatedUnfairLock(initialState: Optional(receive))
            @Sendable func releaseCallback() { _ = callback.withLock { $0.take() } }
            let task = Task {
                let outcome = await Result { () async throws(AccessibilityError) in try await observing.forEach { notice in callback.withLock { $0 }?(notice) } }
                releaseCallback()
                await observing.stream.close()
                completion(outcome)
            }
            return AnyCancellable { [weak stream = observing.stream] in
                releaseCallback()
                stream?.finish(throwing: .cancelled)
                task.cancel()
            }
        } catch { throw error.located(file: file, line: line) }
    }
}

extension ProcessRequests {
    package func notifications(for names: [NSAccessibility.Notification], on element: AXUIElement? = nil) async throws(AccessibilityError) -> NotificationStream {
        try await NotificationStream(names, from: self, on: element)
    }
}
