internal import Algorithms
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

extension GlobalHotKey {
    /// One subscription owns its registrations and accepts a single iterator. Create a subscription per reader.
    public struct Events: AsyncSequence, Sendable {
        public struct AsyncIterator: AsyncIteratorProtocol, ~Sendable {
            fileprivate let lease: IteratorLease?
            fileprivate var events: AsyncStream<GlobalHotKeyEvent>.Iterator

            public mutating func next(isolation actor: isolated (any Actor)?) async throws(KeyboardError) -> GlobalHotKeyEvent? {
                let event = lease == nil || Task.isCancelled ? nil : await events.next(isolation: actor)
                return switch (lease?.owner, event) {
                case (let owner?, let event?): await owner.consume(event)
                case (let owner?, nil): try await owner.finish()
                case (nil, _): nil
                }
            }

            public mutating func next() async throws(KeyboardError) -> GlobalHotKeyEvent? { try await next(isolation: #isolation) }
        }

        fileprivate let owner: StreamOwner

        public func makeAsyncIterator() -> AsyncIterator {
            let priorClaim = owner.claimed.withLock { exchange(&$0, with: true) }
            return AsyncIterator(lease: priorClaim ? nil : IteratorLease(owner: owner), events: owner.events.makeAsyncIterator())
        }

        /// Cancels each delivered press, releases registrations, and finishes the subscription.
        @MainActor public func stop() { owner.stop() }
    }

    @MainActor fileprivate final class IteratorLease {
        nonisolated let owner: StreamOwner

        nonisolated init(owner: StreamOwner) { self.owner = owner }

        isolated deinit { owner.stop() }
    }

    @MainActor fileprivate final class StreamOwner {
        nonisolated let claimed = Mutex(false)
        nonisolated let events: AsyncStream<GlobalHotKeyEvent>
        private let continuation: AsyncStream<GlobalHotKeyEvent>.Continuation
        private let capacity: Int
        var registrations: [GlobalHotKey] = []
        private var outstanding = 0
        private var open: [SystemShortcut]? = []
        private var overflow: KeyboardError?

        init(capacity: Int) {
            self.capacity = max(2, capacity)
            (events, continuation) = AsyncStream.makeStream(of: GlobalHotKeyEvent.self, bufferingPolicy: .bufferingOldest(self.capacity))
        }

        func offer(_ event: GlobalHotKeyEvent) {
            let free = capacity - outstanding - (open?.count ?? 0)
            switch (open?.contains(event.shortcut), event.kind) {
            case (false?, .pressed) where free >= 2:
                open?.append(event.shortcut)
                enqueue(event)
            case (true?, .released), (true?, .cancelled):
                open?.removeAll { $0 == event.shortcut }
                enqueue(event)
            case (true?, .repeated) where free > 0: enqueue(event)
            case (_?, .unavailable) where free > 0: enqueue(event)
            case (false?, .pressed), (_?, .unavailable):
                overflow = KeyboardError(.bufferCapacity(capacity))
                stop()
            default: ()
            }
        }

        private func enqueue(_ event: GlobalHotKeyEvent) {
            outstanding += 1
            continuation.yield(event)
        }

        func stop() {
            switch open.take() {
            case let active?:
                active.forEach { enqueue(GlobalHotKeyEvent(shortcut: $0, kind: .cancelled)) }
                exchange(&registrations, with: []).forEach { $0.cancel() }
                continuation.finish()
            case nil: ()
            }
        }

        func consume(_ event: GlobalHotKeyEvent) -> GlobalHotKeyEvent {
            outstanding -= 1
            return event
        }

        func finish() throws(KeyboardError) -> GlobalHotKeyEvent? {
            stop()
            let failure = overflow.take()
            return switch Task.isCancelled ? nil : failure {
            case let error?: throw error
            case nil: nil
            }
        }
    }

    public static let defaultEventCapacity = 64

    /// Reserves buffer space for the terminal edge of each admitted press. Repeats may be omitted under backpressure.
    public static func events(
        for shortcuts: some Sequence<SystemShortcut>,
        sharing: Sharing = .shared,
        menu: MenuPolicy = .menusTakePrecedence,
        repeats: RepeatPolicy = .oncePerPress,
        capacity: Int = defaultEventCapacity
    ) throws(KeyboardError) -> Events {
        let owner = StreamOwner(capacity: capacity)
        owner.registrations = try shortcuts.uniqued().map { shortcut throws(KeyboardError) in
            try GlobalHotKey(shortcut: shortcut, sharing: sharing, menu: menu, repeats: repeats) { [weak owner] kind in owner?.offer(GlobalHotKeyEvent(shortcut: shortcut, kind: kind)) }
        }
        switch owner.registrations.first {
        case nil: owner.stop()
        case .some: ()
        }
        return Events(owner: owner)
    }
}
