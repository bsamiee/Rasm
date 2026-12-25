internal import Algorithms
internal import AsyncAlgorithms
internal import Carbon.HIToolbox
internal import Concurrency
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor public final class GlobalHotKey {
    public enum Trigger: Hashable, Sendable {
        case chord(KeyChord)
        case shortcut(SystemShortcut)

        @MainActor fileprivate var shortcut: SystemShortcut? {
            switch self {
            case .shortcut(let shortcut): shortcut
            case .chord(let chord):
                switch Result(catching: { () throws(KeyboardError) in try chord.shortcut(on: KeyboardLayout.layouts()) }) {
                case .success(let shortcut): shortcut
                case .failure: nil
                }
            }
        }

        fileprivate var followsLayout: Bool {
            switch self {
            case .chord(let chord): chord.key.followsLayout
            case .shortcut: false
            }
        }
    }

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
        case unmapped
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
        public let trigger: Trigger
        public let phase: Phase
    }

    @MainActor public final class Suspension {
        public init() { HotKeyDispatcher.shared.suspensions += 1 }

        isolated deinit { HotKeyDispatcher.shared.suspensions -= 1 }
    }

    @MainActor final class EventQueue {
        private var waiting: [Event] = []

        func add(_ event: Event) {
            let last = waiting.last { other in other.trigger == event.trigger }
            waiting += [event].filter { event in event != last }
        }

        func drain() -> [Event] { exchange(&waiting, with: []) }
    }

    private enum Placement {
        case listening(HotKeyDispatcher.Listener)
        case refused(Int32)
        case unmapped
        case cancelled
    }

    public let trigger: Trigger
    private let sharing: Sharing
    private let listener: (SystemShortcut) -> HotKeyDispatcher.Listener
    private var placement = Placement.unmapped
    private var layoutChanges: Task<Void, Never>?

    public init(
        _ trigger: Trigger, sharing: Sharing = .shared, menu: MenuPolicy = .menusTakePrecedence, repeats: RepeatPolicy = .oncePerPress, handler: @escaping @MainActor @Sendable (Phase) -> Void
    ) throws(KeyboardError) {
        (self.trigger, self.sharing) = (trigger, sharing)
        listener = { shortcut in HotKeyDispatcher.Listener(shortcut: shortcut, menu: menu, repeats: repeats, handler: handler) }
        placement =
            switch trigger.shortcut {
            case let shortcut?: .listening(try listen(to: shortcut))
            case nil: .unmapped
            }
        layoutChanges = trigger.followsLayout ? Task { [weak self] in await KeyboardLayout.inputSourceChanges().forEach { _ in self?.follow(tell: handler) } } : nil
    }

    isolated deinit { cancel() }

    public static var isSuspended: Bool { HotKeyDispatcher.shared.suspensions > 0 }

    public nonisolated static var acceptsInput: Bool { HotKeyDispatcher.acceptsInput.withLock(\.self) }

    public var shortcut: SystemShortcut? {
        switch placement {
        case .listening(let listener): listener.shortcut
        case .refused, .unmapped, .cancelled: nil
        }
    }

    public var availability: Availability {
        switch placement {
        case .listening(let listener): listener.availability
        case .refused(let status): .unavailable(status)
        case .unmapped: .unmapped
        case .cancelled: .cancelled
        }
    }

    public static func events(
        for triggers: some Sequence<Trigger>, sharing: Sharing = .shared, menu: MenuPolicy = .menusTakePrecedence, repeats: RepeatPolicy = .oncePerPress
    ) throws(KeyboardError) -> some AsyncSequence<Event, Never> & Sendable {
        let (arrivals, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let queue = EventQueue()
        let hotKeys = try triggers.uniqued().map { trigger throws(KeyboardError) in
            try GlobalHotKey(trigger, sharing: sharing, menu: menu, repeats: repeats) { phase in
                queue.add(Event(trigger: trigger, phase: phase))
                continuation.yield()
            }
        }
        let isServed = !hotKeys.isEmpty
        continuation.onTermination = { _ in withExtendedLifetime(hotKeys) {} }
        continuation.yield()
        return arrivals.prefix { _ in isServed }.flatMap { _ in await queue.drain().async }
    }

    public static func retryUnavailable() { HotKeyDispatcher.shared.update() }

    public func cancel() {
        layoutChanges?.cancel()
        leave(for: .cancelled)
    }

    private func listen(to shortcut: SystemShortcut, keepingRefused keepsRefused: Bool = false) throws(KeyboardError) -> HotKeyDispatcher.Listener {
        let added = listener(shortcut)
        try HotKeyDispatcher.shared.add(added, sharing: sharing, keepingRefused: keepsRefused)
        return added
    }

    private func leave(for next: Placement) {
        switch exchange(&placement, with: next) {
        case .listening(let listener): HotKeyDispatcher.shared.remove(listener)
        case .refused, .unmapped, .cancelled: ()
        }
    }

    private func follow(tell handler: @MainActor @Sendable (Phase) -> Void) {
        let (next, former) = (trigger.shortcut, availability)
        switch (next, former) {
        case (_, .cancelled), (nil, .unmapped),
            (.some, _) where next == shortcut:
            ()
        case (.some, _), (nil, _):
            leave(for: .unmapped)
            placement =
                switch next.map({ shortcut in Result { () throws(KeyboardError) in try listen(to: shortcut, keepingRefused: true) } }) {
                case .success(let listener)?: .listening(listener)
                case .failure(.eventHandler(let status))?: .refused(status)
                case .failure?: .refused(Int32(eventHotKeyExistsErr))
                case nil: .unmapped
                }
            [availability].filter { current in current != former }.forEach { current in handler(.availability(current)) }
        }
    }
}
