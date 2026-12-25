internal import Algorithms
internal import AsyncAlgorithms
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor public final class GlobalHotKey {
    public enum Sharing: Sendable {
        case shared
        case exclusive
    }

    public enum MenuPolicy: Sendable {
        case menusTakePrecedence
        case appLocalWhileTracking
    }

    public enum RepeatPolicy: Sendable {
        case oncePerPress
        case systemCadence
    }

    public enum Availability: Hashable, Sendable {
        case registered
        case appLocalWhileTracking
        case suspended
        case unavailable(Int32)
        case cancelled
    }

    public enum Phase: Hashable, Sendable {
        case pressed
        case repeated
        case released
        case cancelled
        case availability(Availability)
    }

    public struct Event: Hashable, Sendable {
        public let shortcut: SystemShortcut
        public let phase: Phase
    }

    @MainActor public final class Suspension {
        public init() { HotKeyDispatcher.shared.suspensions += 1 }

        isolated deinit { HotKeyDispatcher.shared.suspensions -= 1 }
    }

    @MainActor final class EventQueue {
        private var waiting: [Event] = []

        func add(_ event: Event) {
            let last = waiting.last { other in other.shortcut == event.shortcut }
            waiting += [event].filter { event in event != last }
        }

        func drain() -> [Event] { exchange(&waiting, with: []) }
    }

    private let listener: HotKeyDispatcher.Listener

    public init(
        _ shortcut: SystemShortcut, sharing: Sharing = .shared, menu: MenuPolicy = .menusTakePrecedence, repeats: RepeatPolicy = .oncePerPress, handler: @escaping @MainActor @Sendable (Phase) -> Void
    ) throws(KeyboardError) {
        listener = HotKeyDispatcher.Listener(shortcut: shortcut, menu: menu, repeats: repeats, handler: handler)
        try HotKeyDispatcher.shared.add(listener, sharing: sharing)
    }

    isolated deinit { cancel() }

    public static var isSuspended: Bool { HotKeyDispatcher.shared.suspensions > 0 }

    public nonisolated static var acceptsInput: Bool { HotKeyDispatcher.acceptsInput.withLock(\.self) }

    public var shortcut: SystemShortcut { listener.shortcut }

    public var availability: Availability { listener.availability }

    public static func events(
        for shortcuts: some Sequence<SystemShortcut>, sharing: Sharing = .shared, menu: MenuPolicy = .menusTakePrecedence, repeats: RepeatPolicy = .oncePerPress
    ) throws(KeyboardError) -> some AsyncSequence<Event, Never> & Sendable {
        let (arrivals, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let queue = EventQueue()
        let hotKeys = try shortcuts.uniqued().map { shortcut throws(KeyboardError) in
            try GlobalHotKey(shortcut, sharing: sharing, menu: menu, repeats: repeats) { phase in
                queue.add(Event(shortcut: shortcut, phase: phase))
                continuation.yield()
            }
        }
        switch hotKeys.isEmpty {
        case true: continuation.finish()
        case false: continuation.onTermination = { _ in withExtendedLifetime(hotKeys) {} }
        }
        return arrivals.flatMap { _ in await queue.drain().async }
    }

    public static func retryUnavailable() { HotKeyDispatcher.shared.update() }

    public func cancel() { HotKeyDispatcher.shared.remove(listener) }
}
