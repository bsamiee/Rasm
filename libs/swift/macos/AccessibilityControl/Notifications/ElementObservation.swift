public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
internal import Concurrency
@unsafe @preconcurrency public import CoreFoundation
internal import Processes

// --- [TYPES] ---------------------------------------------------------------------------

public struct ElementObservation: AsyncSequence, Sendable {
    public struct AsyncIterator: AsyncIteratorProtocol, ~Sendable {
        private var events: NotificationStream.AsyncIterator
        private let observation: ElementObservation

        fileprivate init(_ observation: ElementObservation) { (self.observation, events) = (observation, observation.stream.makeAsyncIterator()) }

        public var missed: Int { events.missed }

        public mutating func next(isolation actor: isolated (any Actor)?) async throws(AccessibilityError) -> ElementNotification<AccessibilityControl.Element>? {
            do throws(AccessibilityError) {
                return try await events.next(isolation: actor) { [observation] notice throws(AccessibilityError) in
                    try observation.target.client.requireOpen()
                    return try notice.delivered(to: observation.target)
                }
            } catch { throw error.located(file: observation.file, line: observation.line) }
        }
    }

    fileprivate let stream: NotificationStream
    private let target: AccessibilityControl.Element
    private let file: StaticString
    private let line: UInt

    fileprivate init(
        _ names: [NSAccessibility.Notification], of target: AccessibilityControl.Element, requiringAll: Bool,
        bufferingPolicy: AsyncStream<ElementNotification<AccessibilityControl.Element>>.Continuation.BufferingPolicy, runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)?, file: StaticString, line: UInt
    ) async throws(AccessibilityError) {
        let start = target.client.currentInstant()
        let worker = try target.client.worker(for: target.receiver())
        let owner = try target.owner.map { process throws(AccessibilityError) in try target.client.worker(for: process) }
        stream = try await NotificationStream(
            names, through: .init(worker: worker, element: target.element, owner: owner, timeout: target.messagingTimeout, runLoop: runLoop, start: start), requiringAll: requiringAll,
            bufferingPolicy: bufferingPolicy)
        (self.target, self.file, self.line) = (target, file, line)
    }

    // --- [REGISTRATION]

    public var registrations: [NSAccessibility.Notification: Result<AXError, AccessibilityError>] { located(stream.registrations) }

    public func add(_ notifications: [NSAccessibility.Notification]) async -> [NSAccessibility.Notification: Result<AXError, AccessibilityError>] {
        located(await stream.session.changeNotifications(adding: notifications))
    }

    public func remove(_ notifications: [NSAccessibility.Notification]) async -> [NSAccessibility.Notification: Result<AXError, AccessibilityError>] {
        located(await stream.session.changeNotifications(removing: notifications))
    }

    private func located(_ replies: [NSAccessibility.Notification: Result<AXError, AccessibilityError>]) -> [NSAccessibility.Notification: Result<AXError, AccessibilityError>] {
        replies.mapValues { reply in reply.mapError { $0.located(file: file, line: line) } }
    }

    // --- [DELIVERY]

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(self) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Element {
    public func withNotifications<Value>(
        _ names: [NSAccessibility.Notification], requiringAll: Bool = false, bufferingPolicy: AsyncStream<ElementNotification<Element>>.Continuation.BufferingPolicy = .unbounded,
        runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)? = nil, file: StaticString = #fileID, line: UInt = #line, isolation: isolated (any Actor)? = #isolation,
        _ body: (ElementObservation) async throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value {
        try await withNotifications(names, requiringAll: requiringAll, bufferingPolicy: bufferingPolicy, runLoop: runLoop, file: file, line: line, mapping: { $0 }, isolation: isolation, body)
    }

    public func withNotifications<Value, Failure: Error>(
        _ names: [NSAccessibility.Notification], requiringAll: Bool = false, bufferingPolicy: AsyncStream<ElementNotification<Element>>.Continuation.BufferingPolicy = .unbounded,
        runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)? = nil, file: StaticString = #fileID, line: UInt = #line, mapping: (AccessibilityError) -> Failure,
        isolation _: isolated (any Actor)? = #isolation, _ body: (ElementObservation) async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        func located(_ error: AccessibilityError) -> Failure { mapping(error.located(file: file, line: line)) }
        let observing = try await Result { () async throws(AccessibilityError) in
            try await ElementObservation(names, of: self, requiringAll: requiringAll, bufferingPolicy: bufferingPolicy, runLoop: runLoop, file: file, line: line)
        }.mapError(located).get()
        defer { await observing.stream.close() }
        func requireActive() throws(Failure) {
            try observing.stream.session.ending?.mapError(located).get()
            try Result(catching: client.requireOpen).mapError(located).get()
        }
        return try await withTaskCancellationHandler { () async throws(Failure) in
            try requireActive()
            let value = try await body(observing)
            try requireActive()
            return value
        } onCancel: {
            observing.stream.finish(throwing: .cancelled)
        }
    }
}
