public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
@unsafe @preconcurrency public import CoreFoundation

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
    fileprivate let target: AccessibilityControl.Element
    fileprivate let file: StaticString
    fileprivate let line: UInt

    public var registrations: [NSAccessibility.Notification: Result<AXError, AccessibilityError>] { located(stream.registrations) }

    public var ending: Result<Void, AccessibilityError>? { stream.session.ending?.mapError { $0.located(file: file, line: line) } }

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(self) }

    public func receives(_ name: NSAccessibility.Notification) -> Bool { stream.session.receives(name) }

    public func changeNotifications(
        adding additions: [NSAccessibility.Notification] = [], removing removals: [NSAccessibility.Notification] = []
    ) async -> [NSAccessibility.Notification: Result<AXError, AccessibilityError>] { located(await stream.session.changeNotifications(adding: additions, removing: removals)) }

    @discardableResult public func close() async -> [(name: NSAccessibility.Notification, result: Result<AXError, AccessibilityError>)] {
        stream.finish()
        return await stream.session.retirement().map { name, result in (name, result.mapError { $0.located(file: file, line: line) }) }
    }

    private func located(_ replies: [NSAccessibility.Notification: Result<AXError, AccessibilityError>]) -> [NSAccessibility.Notification: Result<AXError, AccessibilityError>] {
        replies.mapValues { reply in reply.mapError { $0.located(file: file, line: line) } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Element {
    public func notifications(
        _ names: [NSAccessibility.Notification] = [], requiringAll: Bool = false, bufferingPolicy: AsyncStream<ElementNotification<Element>>.Continuation.BufferingPolicy = .unbounded,
        runLoop: (loop: CFRunLoop, mode: CFRunLoopMode)? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> ElementObservation {
        do throws(AccessibilityError) {
            let start = client.currentInstant()
            let worker = try client.worker(for: receiver())
            let owner = try self.owner.map { process throws(AccessibilityError) in try client.worker(for: process) }
            let options = ObservationOptions(worker: worker, element: element, owner: owner, timeout: messagingTimeout, runLoop: runLoop, start: start)
            let stream = try await NotificationStream(names, through: options, requiringAll: requiringAll, bufferingPolicy: bufferingPolicy)
            return ElementObservation(stream: stream, target: self, file: file, line: line)
        } catch { throw error.located(file: file, line: line) }
    }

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
        let observing = try await Result { () async throws(AccessibilityError) in
            try await notifications(names, requiringAll: requiringAll, bufferingPolicy: bufferingPolicy, runLoop: runLoop, file: file, line: line)
        }.mapError(mapping).get()
        defer { await observing.stream.close() }
        func requireActive() throws(Failure) {
            try observing.ending?.mapError(mapping).get()
            try Result(catching: client.requireOpen).mapError { mapping($0.located(file: file, line: line)) }.get()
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
