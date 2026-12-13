private import Dispatch
private import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

public final class Broadcast<Element: Sendable>: Sendable {
    // --- [STATE]

    private enum Source {
        case idle
        case starting(Set<UInt64>)
        case running(stop: (@Sendable () -> Void)?)
    }

    private struct Open {
        var nextID: UInt64 = 0
        var continuations: [UInt64: AsyncStream<Element>.Continuation] = [:]
        var source = Source.idle

        mutating func joinSource(_ id: UInt64) -> Source {
            let previous = source
            source =
                switch previous {
                case .idle: .starting([id])
                case .starting(let participants): .starting(participants.union([id]))
                case .running: previous
                }
            return previous
        }

        mutating func failedStart() -> [AsyncStream<Element>.Continuation] {
            switch exchange(&source, with: .idle) {
            case .starting(let participants): participants.compactMap { continuations.removeValue(forKey: $0) }
            case .idle, .running: preconditionFailure("A source must be starting to fail")
            }
        }

        mutating func stopWhenIdle() -> (@Sendable () -> Void)? {
            switch source {
            case .running(let stop) where continuations.isEmpty:
                source = .idle
                return stop
            case .idle, .starting, .running: return nil
            }
        }
    }

    private let state = Mutex<Open?>(Open())
    private let sourceLifecycle = DispatchQueue(label: String(reflecting: Broadcast.self))
    private let lifecycleContext = DispatchSpecificKey<Void>()

    public init() { sourceLifecycle.setSpecific(key: lifecycleContext, value: ()) }

    deinit { finish() }

    // --- [SUBSCRIPTIONS]

    package var hasSubscribers: Bool { state.withLock { $0?.continuations.isEmpty == false } }

    public func stream(initial: [Element] = [], bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded) -> AsyncStream<Element> {
        subscribe(initial: initial, bufferingPolicy: bufferingPolicy).stream
    }

    public func stream<Failure: Error>(
        initial: [Element] = [], bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded, source start: () throws(Failure) -> (@Sendable () -> Void)?
    ) throws(Failure) -> AsyncStream<Element> {
        func attach() throws(Failure) -> AsyncStream<Element> {
            let subscription = subscribe(initial: initial, bufferingPolicy: bufferingPolicy) { open, id in open.joinSource(id) }
            switch subscription.previousSource {
            case .starting, .running, nil: return subscription.stream
            case .idle:
                do throws(Failure) {
                    let stop = try start()
                    let release = state.withLock { open -> (@Sendable () -> Void)? in
                        switch open {
                        case .some:
                            open?.source = .running(stop: stop)
                            return nil
                        case nil: return stop
                        }
                    }
                    release?()
                    return subscription.stream
                } catch {
                    let failed = state.withLock { open in open?.failedStart() }
                    failed?.forEach { continuation in
                        continuation.onTermination = nil
                        continuation.finish()
                    }
                    throw error
                }
            }
        }
        switch DispatchQueue.getSpecific(key: lifecycleContext) {
        case .some: return try attach()
        case nil: return try sourceLifecycle.sync { Result(catching: attach) }.get()
        }
    }

    private func subscribe(
        initial: [Element], bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy, joinSource: ((inout Open, UInt64) -> Source)? = nil
    ) -> (stream: AsyncStream<Element>, previousSource: Source?) {
        let (stream, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        initial.forEach { _ = continuation.yield($0) }
        let previousSource = state.withLock { open -> Source? in
            switch open.take() {
            case .some(var active):
                let id = active.nextID
                active.nextID += 1
                active.continuations[id] = continuation
                continuation.onTermination = { [weak self, sourceLifecycle] _ in sourceLifecycle.async { [weak self] in self?.unsubscribe(id) } }
                let previous = joinSource?(&active, id) ?? active.source
                open = active
                return previous
            case nil: return nil
            }
        }
        let dropped: AsyncStream<Element>.Continuation? = previousSource == nil ? continuation : nil
        dropped?.finish()
        return (stream, previousSource)
    }

    private func unsubscribe(_ id: UInt64) {
        let (removed, stop) = state.withLock { open in
            let removed = open?.continuations.removeValue(forKey: id)
            return (removed, open?.stopWhenIdle())
        }
        stop?()
        withExtendedLifetime(removed) {}
    }

    // --- [DELIVERY]

    public func yield(_ value: Element) {
        let dropped = state.withLock { open in
            open?.continuations.values.compactMap { continuation -> Element? in
                switch continuation.yield(value) {
                case .dropped(let discarded): .some(discarded)
                default: nil
                }
            }
        }
        withExtendedLifetime(dropped) {}
    }

    public func finish() {
        let active = state.withLock { open in open.take() }
        active?.continuations.values.forEach { continuation in
            continuation.onTermination = nil
            continuation.finish()
        }
        let stop: (@Sendable () -> Void)? =
            switch active?.source {
            case .running(stop: let stop?): stop
            case .idle, .starting, .running(stop: nil), nil: nil
            }
        stop?()
    }
}
