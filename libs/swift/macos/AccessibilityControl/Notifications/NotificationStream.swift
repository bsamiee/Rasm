package import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
package import Concurrency
internal import Encoding
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

package final class NotificationStream: AsyncSequence, Sendable {
    fileprivate struct Entry: Sendable {
        let index: Int
        let ticket: Int
        var notice: ElementNotification<AXElementHandle>
    }

    fileprivate final class Feed: Sendable {
        private struct State: Sendable {
            var opening: AsyncStream<Entry>?
            var count = 0
            var isClosed = false
        }

        private let broadcast = Broadcast<Entry>()
        private let policy: AsyncStream<Entry>.Continuation.BufferingPolicy
        private let state: Mutex<State>

        init(_ limit: AsyncStream<ElementNotification<AccessibilityControl.Element>>.Continuation.BufferingPolicy) {
            policy =
                switch limit {
                case .bufferingOldest(let limit): .bufferingOldest(limit)
                case .bufferingNewest(let limit): .bufferingNewest(limit)
                case .unbounded: .unbounded
                @unknown default: .unbounded
                }
            state = Mutex(State(opening: broadcast.stream(bufferingPolicy: policy)))
        }

        var count: Int { state.withLock(\.count) }

        func publish(_ notice: ElementNotification<AXElementHandle>, ticket: Int) {
            let drain = state.withLock { held in
                let drain = held.isClosed ? nil : broadcast.enqueue([Entry(index: held.count, ticket: ticket, notice: notice)])
                held.count += held.isClosed ? 0 : 1
                return drain
            }
            drain?()
        }

        func subscribe() -> (events: AsyncStream<Entry>, next: Int) {
            state.withLock { held in
                let opening = held.opening.take()
                return (opening ?? broadcast.stream(bufferingPolicy: policy), opening == nil ? held.count : 0)
            }
        }

        func close() {
            let unclaimed = state.withLock { held in
                held.isClosed = true
                return held.opening.take()
            }
            extendLifetime(unclaimed)
            broadcast.finish()
        }
    }

    package struct AsyncIterator: AsyncIteratorProtocol, ~Sendable {
        private let stream: NotificationStream
        private var events: AsyncStream<Entry>.Iterator?
        private var expected: Int
        package private(set) var missed = 0

        fileprivate init(_ stream: NotificationStream) {
            let (events, next) = stream.feed.subscribe()
            (self.stream, self.events, expected) = (stream, events.makeAsyncIterator(), next)
        }

        package mutating func next(isolation actor: isolated (any Actor)?) async throws(AccessibilityError) -> ElementNotification<AXElementHandle>? { try await next(isolation: actor) { $0 } }

        mutating func next<Value>(
            isolation actor: isolated (any Actor)?, binding bind: (ElementNotification<AXElementHandle>) throws(AccessibilityError) -> Value
        ) async throws(AccessibilityError) -> Value? {
            var (delivered, gap) = (Value?.none, 0)
            while delivered == nil, !Task.isCancelled, var entry = await events?.next(isolation: actor), !Task.isCancelled {
                let lost = entry.index - expected
                (gap, missed, expected) = (gap + lost, missed + lost, entry.index + 1)
                entry.notice.missed = gap
                let bound = stream.isCurrent(entry) ? Result { () throws(AccessibilityError) in try bind(entry.notice) } : nil
                let current = stream.isCurrent(entry) ? bound : nil
                events = current?.failure == nil ? events : nil
                delivered = try current?.get()
            }
            let isFinished = delivered == nil && events != nil
            missed += isFinished && !Task.isCancelled ? stream.feed.count - expected : 0
            events = delivered == nil ? nil : events
            try (isFinished && Task.isCancelled ? AccessibilityError.cancelled : nil)?.raise()
            try (isFinished ? stream.session.ending : nil)?.get()
            return delivered
        }
    }

    private let feed: Feed
    let session: AXObserverSession
    let registrations: [NSAccessibility.Notification: Result<AXError, AccessibilityError>]

    init(
        _ names: [NSAccessibility.Notification], through options: ObservationOptions, requiringAll: Bool = true,
        bufferingPolicy: AsyncStream<ElementNotification<AccessibilityControl.Element>>.Continuation.BufferingPolicy = .unbounded
    ) async throws(AccessibilityError) {
        let feed = Feed(bufferingPolicy)
        let session = try await AXObserverSession(options, ending: { _ in feed.close() }, receiving: { notice, ticket in feed.publish(notice, ticket: ticket) })
        let registrations = await withTaskCancellationHandler {
            await session.changeNotifications(adding: names, startingAt: options.start)
        } onCancel: {
            session.invalidate(throwing: .cancelled)
        }
        (self.feed, self.session, self.registrations) = (feed, session, registrations)
        let refusals = names.lazy.compactMap { name -> AccessibilityError? in
            switch registrations[name] {
            case .success(let status)?: status.isRegistrationAccepted ? nil : AccessibilityError(status, call: .action)
            case .failure(let error)?: error
            case nil: .missing
            }
        }
        do throws(AccessibilityError) {
            try session.ending?.get()
            try AccessibilityError.checkCancellation()
            try AccessibilityError.require(!requiringAll || !names.isEmpty, .accessibility(AccessibilityStatus(.illegalArgument)))
            try (requiringAll ? refusals.first : nil)?.raise()
        } catch {
            await close(throwing: error)
            throw error
        }
    }

    package var ended: Concurrency.Deferred<Void, Never> { session.ended }

    package func makeAsyncIterator() -> AsyncIterator { AsyncIterator(self) }

    package func finish(throwing failure: AccessibilityError? = nil) { session.invalidate(throwing: failure) }

    package func close(throwing failure: AccessibilityError? = nil) async {
        finish(throwing: failure)
        _ = await session.retirement()
    }

    private func isCurrent(_ entry: Entry) -> Bool { !Task.isCancelled && session.delivers(entry.ticket, of: entry.notice.name) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessRequests {
    package func notifications(
        for names: [NSAccessibility.Notification], on element: AXUIElement? = nil, startingAt start: ContinuousClock.Instant
    ) async throws(AccessibilityError) -> NotificationStream { try await NotificationStream(names, through: .init(worker: self, element: element, start: start)) }
}
