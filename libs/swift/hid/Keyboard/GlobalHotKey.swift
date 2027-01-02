internal import Algorithms
public import CasePaths
internal import Concurrency
private import DequeModule
private import Encoding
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

        fileprivate func shortcut(on layouts: [KeyboardLayout]) -> Result<SystemShortcut, KeyboardError> {
            switch self {
            case .chord(let chord): Result { () throws(KeyboardError) in try chord.shortcut(on: layouts) }
            case .shortcut(let shortcut) where shortcut.keyCode == Key.unmappedCode: .failure(.unmapped(shortcut.chord))
            case .shortcut(let shortcut): .success(shortcut)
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

    @CasePathable public enum Phase: Hashable, Sendable {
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

            mutating func next(isolation _: isolated (any Actor)?) async -> Event? { await queue.next() }
        }

        var keys: [GlobalHotKey] = []
        private var pending = UniqueDeque<Event>()
        private var head = 0
        private var repeats: [Trigger: Int] = [:]
        private var waiting: Deferred<Void, Never>?

        isolated deinit { cancel() }

        nonisolated func makeAsyncIterator() -> Iterator { Iterator(queue: self) }

        func cancel() {
            let released = exchange(&keys, with: [])
            released.first?.dispatcher.cancel(released.compactMap { $0.detach() })
        }

        func append(_ event: Event) {
            let position = repeats[event.trigger]
            let next: Int?
            switch (event.phase, position) {
            case (.repeated, .some): return
            case (.repeated, nil): next = head &+ pending.count
            case (.released, _), (.cancelled, _): next = nil
            case (.pressed, _), (.availability, _): next = position
            }
            repeats[event.trigger] = next
            pending.append(event)
            waiting.take()?.resolve()
        }

        private func next() async -> Event? {
            waiting = pending.isEmpty && !keys.isEmpty ? Deferred() : nil
            _ = await waiting?.outcome()
            switch pending.popFirst() {
            case _ where Task.isCancelled:
                cancel()
                return nil
            case let event?:
                defer { head &+= 1 }
                let last = repeats[event.trigger]
                repeats[event.trigger] = event.phase == .repeated && last == head ? nil : last
                return event
            case nil: return nil
            }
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
        defer { dispatcher.deliver() }
        followers = trigger.followsLayout ? dispatcher.followLayouts() : nil
        listener =
            switch trigger.shortcut(on: followers?.layouts ?? []) {
            case .success(let shortcut): try listen(to: shortcut, immediately: true)
            case .failure(.unmapped) where followers != nil: nil
            case .failure(let error): throw error
            }
        followers?.add(self)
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
        switch detach() {
        case let listener?: dispatcher.cancel([listener])
        case nil: return
        }
    }

    private func detach() -> HotKeyDispatcher.Listener? {
        followers.take()?.remove(self)
        absence = .cancelled
        return listener.take()
    }

    private func listen(to shortcut: SystemShortcut, immediately: Bool) throws(KeyboardError) -> HotKeyDispatcher.Listener {
        try dispatcher.add(.init(shortcut: shortcut, options: options, handler: handler), immediately: immediately)
    }

    // --- [LAYOUTS]

    static func move(_ keys: [GlobalHotKey], to layouts: [KeyboardLayout]) -> [(key: GlobalHotKey, former: Availability)] {
        let moves = keys.compactMap { key -> (key: GlobalHotKey, former: Availability, next: Result<SystemShortcut, KeyboardError>)? in
            let next = key.trigger.shortcut(on: layouts)
            let isPlaced = key.availability == .cancelled || key.shortcut.map { shortcut in next == .success(shortcut) } == true
            return isPlaced ? nil : (key, key.availability, next)
        }
        moves.compactMap { key, _, _ in key.listener.take().map { (key.dispatcher, $0) } }.forEach { $0.remove($1) }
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

    func report(_ state: Availability) {
        switch availability {
        case state: handler(.availability(state))
        default: return
        }
    }
}
