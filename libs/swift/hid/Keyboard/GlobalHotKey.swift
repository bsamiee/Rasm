internal import Algorithms
internal import Concurrency
internal import Encoding
internal import MemberwiseInit
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor public final class GlobalHotKey {
    public enum Trigger: Hashable, Sendable {
        case chord(KeyChord)
        case shortcut(SystemShortcut)

        fileprivate var followsLayout: Bool {
            switch self {
            case .chord(let chord): chord.key.followsLayout
            case .shortcut: false
            }
        }

        fileprivate func shortcut(on layouts: [KeyboardLayout]) throws(KeyboardError) -> SystemShortcut {
            switch self {
            case .chord(let chord): try chord.shortcut(on: layouts)
            case .shortcut(let shortcut) where shortcut.keyCode == Key.unmappedCode: throw .unmapped(shortcut.chord)
            case .shortcut(let shortcut): shortcut
            }
        }
    }

    @MemberwiseInit(.public) public struct Options: Hashable, Sendable {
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

        public var sharing: Sharing = .shared
        public var menu: MenuPolicy = .menusTakePrecedence
        public var repeats: RepeatPolicy = .oncePerPress
    }

    public enum Availability: Hashable, Sendable {
        case registered
        case appLocalWhileTracking
        case suspended
        case unavailable(Int32)
        case sharingConflict(SystemShortcut)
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

    @MainActor private final class EventQueue: AsyncSequence {
        struct Iterator: AsyncIteratorProtocol, ~Sendable {
            let queue: EventQueue
            var batch: ArraySlice<Event> = []

            mutating func next(isolation _: isolated (any Actor)?) async -> Event? {
                batch = batch.isEmpty && !Task.isCancelled ? await queue.drain()[...] : batch
                switch batch.popFirst() {
                case _ where Task.isCancelled:
                    await queue.cancel()
                    return nil
                case let event: return event
                }
            }
        }

        var keys: [GlobalHotKey] = []
        private var pending: [Event] = []
        private var repeats: Set<Trigger> = []
        private var waiting: Deferred<Void, Never>?

        isolated deinit { cancel() }

        nonisolated func makeAsyncIterator() -> Iterator { Iterator(queue: self) }

        func cancel() { exchange(&keys, with: []).forEach { $0.cancel() } }

        func append(_ event: Event) {
            func enqueue() {
                pending.append(event)
                waiting.take()?.resolve()
            }
            switch event.phase {
            case .repeated where !repeats.insert(event.trigger).inserted: break
            case .released, .cancelled:
                repeats.remove(event.trigger)
                enqueue()
            case .pressed, .repeated, .availability: enqueue()
            }
        }

        private func drain() async -> [Event] {
            waiting = pending.isEmpty && !keys.isEmpty ? Deferred() : nil
            _ = await waiting?.outcome()
            repeats.removeAll(keepingCapacity: true)
            return exchange(&pending, with: [])
        }
    }

    @MainActor public final class Suspension {
        private var dispatcher: HotKeyDispatcher?

        public convenience init() { self.init(dispatcher: .shared) }

        init(dispatcher: HotKeyDispatcher) {
            self.dispatcher = dispatcher
            dispatcher.suspensions += 1
        }

        isolated deinit { cancel() }

        public func cancel() { dispatcher.take()?.suspensions -= 1 }
    }

    public let trigger: Trigger
    public let options: Options

    private let dispatcher: HotKeyDispatcher
    private let handler: @MainActor @Sendable (Phase) -> Void
    private var followers: HotKeyDispatcher.Followers?
    private var listener: HotKeyDispatcher.Listener?
    private var absence = Availability.unmapped

    public convenience init(_ trigger: Trigger, options: Options = Options(), handler: @escaping @MainActor @Sendable (Phase) -> Void) throws(KeyboardError) {
        try self.init(trigger, options: options, dispatcher: .shared, handler: handler)
    }

    init(_ trigger: Trigger, options: Options = Options(), dispatcher: HotKeyDispatcher, handler: @escaping @MainActor @Sendable (Phase) -> Void) throws(KeyboardError) {
        (self.trigger, self.options, self.dispatcher, self.handler) = (trigger, options, dispatcher, handler)
        followers = trigger.followsLayout ? dispatcher.follow(self) : nil
        do throws(KeyboardError) { listener = try listen(to: trigger.shortcut(on: followers?.layouts ?? []), immediately: true) }
        catch .unmapped where followers != nil {}
    }

    isolated deinit { cancel() }

    public static var isSuspended: Bool { HotKeyDispatcher.shared.suspensions > 0 }
    public nonisolated static var acceptsInput: Bool { HotKeyDispatcher.acceptsInput.withLock(\.self) }

    public var shortcut: SystemShortcut? { listener?.shortcut }
    public var availability: Availability { listener?.availability ?? absence }

    // --- [REGISTRATION]

    public static func events(for triggers: some Sequence<Trigger>, options: Options = Options()) throws(KeyboardError) -> some AsyncSequence<Event, Never> & Sendable {
        try events(for: triggers, options: options, dispatcher: .shared)
    }

    static func events(for triggers: some Sequence<Trigger>, options: Options = Options(), dispatcher: HotKeyDispatcher) throws(KeyboardError) -> some AsyncSequence<Event, Never> & Sendable {
        let queue = EventQueue()
        do throws(KeyboardError) {
            try triggers.uniqued().forEach { trigger throws(KeyboardError) in
                let key = try GlobalHotKey(trigger, options: options, dispatcher: dispatcher) { [weak queue] phase in queue?.append(Event(trigger: trigger, phase: phase)) }
                queue.keys.append(key)
            }
        } catch {
            queue.cancel()
            throw error
        }
        return queue.singleReader()
    }

    public static func retryUnavailable() { HotKeyDispatcher.shared.retryUnavailable() }

    public func cancel() {
        withdraw(to: .cancelled)
        followers = nil
    }

    private func listen(to shortcut: SystemShortcut, immediately: Bool) throws(KeyboardError) -> HotKeyDispatcher.Listener {
        try dispatcher.add(.init(shortcut: shortcut, options: options, handler: handler), immediately: immediately)
    }

    private func withdraw(to next: Availability) {
        absence = next
        switch listener.take() {
        case let former?: dispatcher.remove(former, retryingFollowers: next == .cancelled)
        case nil: break
        }
    }

    // --- [LAYOUTS]

    static func move(_ keys: [GlobalHotKey], to layouts: [KeyboardLayout]) -> [(key: GlobalHotKey, former: Availability)] {
        let moves = keys.compactMap { key -> (key: GlobalHotKey, former: Availability, next: Result<SystemShortcut, KeyboardError>)? in
            let next = Result { () throws(KeyboardError) in try key.trigger.shortcut(on: layouts) }
            let isPlaced = key.availability == .cancelled || key.shortcut.map { shortcut in next == .success(shortcut) } == true
            return isPlaced ? nil : (key, key.availability, next)
        }
        moves.forEach { key, _, _ in key.withdraw(to: .unmapped) }
        return moves.map { key, former, next in
            do throws(KeyboardError) { key.listener = try key.listen(to: next.get(), immediately: false) } catch {
                key.absence =
                    switch error {
                    case .eventHandler(let status): .unavailable(status)
                    case .sharingConflict(let shortcut): .sharingConflict(shortcut)
                    default: .unmapped
                    }
            }
            return (key, former)
        }
    }

    func report(since former: Availability) {
        switch availability {
        case former, .cancelled: break
        case let current: handler(.availability(current))
        }
    }
}
