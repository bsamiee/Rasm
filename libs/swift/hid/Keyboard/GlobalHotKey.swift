internal import Algorithms
internal import AsyncAlgorithms
internal import Carbon.HIToolbox
internal import Concurrency
internal import Foundation
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor public final class GlobalHotKey {
    public enum Trigger: Hashable, Sendable {
        case chord(KeyChord)
        case shortcut(SystemShortcut)

        @MainActor fileprivate var shortcut: SystemShortcut? {
            switch self {
            case .shortcut(let shortcut): shortcut
            case .chord(let chord): try? chord.shortcut(on: followsLayout ? KeyboardLayout.layouts() : [])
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
        private var latest: [Trigger: Phase] = [:]

        func add(_ event: Event) {
            switch latest.updateValue(event.phase, forKey: event.trigger) {
            case .some(event.phase): ()
            default: waiting.append(event)
            }
        }

        func drain() -> [Event] {
            latest.removeAll(keepingCapacity: true)
            return exchange(&waiting, with: [])
        }
    }

    private enum Placement {
        case listening(HotKeyDispatcher.Listener)
        case refused(SystemShortcut, Int32)
        case unmapped
        case cancelled
    }

    private static let refused = NSHashTable<GlobalHotKey>.weakObjects()

    public let trigger: Trigger
    private let sharing: Sharing
    private let menu: MenuPolicy
    private let repeats: RepeatPolicy
    private let handler: @MainActor @Sendable (Phase) -> Void
    private var placement = Placement.unmapped
    private var layoutChanges: Task<Void, Never>?

    public init(
        _ trigger: Trigger, sharing: Sharing = .shared, menu: MenuPolicy = .menusTakePrecedence, repeats: RepeatPolicy = .oncePerPress, handler: @escaping @MainActor @Sendable (Phase) -> Void
    ) throws(KeyboardError) {
        (self.trigger, self.sharing, self.menu, self.repeats, self.handler) = (trigger, sharing, menu, repeats, handler)
        let changes = trigger.followsLayout ? KeyboardLayout.inputSourceNotifications : nil
        placement =
            switch trigger.shortcut {
            case let shortcut?: .listening(try listen(to: shortcut))
            case nil: .unmapped
            }
        layoutChanges = changes.map { notifications in Task { [weak self] in await notifications.forEach { _ in self?.follow(trigger.shortcut) } } }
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
        case .refused(_, let status): .unavailable(status)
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

    public static func retryUnavailable() {
        HotKeyDispatcher.shared.update()
        retryRefused()
    }

    private static func retryRefused(for released: SystemShortcut? = nil) {
        refused.allObjects.forEach { key in
            switch key.placement {
            case .refused(let shortcut, _) where released == nil || released == shortcut: key.follow(shortcut)
            default: ()
            }
        }
    }

    public func cancel() {
        layoutChanges.take()?.cancel()
        leave(for: .cancelled)
    }

    private func listen(to shortcut: SystemShortcut, keepingRefused keepsRefused: Bool = false) throws(KeyboardError) -> HotKeyDispatcher.Listener {
        let added = HotKeyDispatcher.Listener(shortcut: shortcut, menu: menu, repeats: repeats, handler: handler)
        try HotKeyDispatcher.shared.add(added, sharing: sharing, keepingRefused: keepsRefused)
        return added
    }

    private func leave(for next: Placement) {
        switch exchange(&placement, with: next) {
        case .listening(let listener):
            HotKeyDispatcher.shared.remove(listener)
            Self.retryRefused(for: listener.shortcut)
        case .refused: Self.refused.remove(self)
        case .unmapped, .cancelled: ()
        }
    }

    private func follow(_ next: SystemShortcut?) {
        let former = availability
        switch (next, former) {
        case (_, .cancelled), (nil, .unmapped),
            (.some, _) where next == shortcut:
            return
        case (.some, _), (nil, _): leave(for: .unmapped)
        }
        switch placement {
        case .unmapped: placement = next.map(rebinding) ?? .unmapped
        default: return
        }
        switch availability {
        case former, .cancelled: ()
        case let current: handler(.availability(current))
        }
    }

    private func rebinding(_ shortcut: SystemShortcut) -> Placement {
        do throws(KeyboardError) {
            let listener = try listen(to: shortcut, keepingRefused: true)
            switch placement {
            case .cancelled:
                HotKeyDispatcher.shared.remove(listener)
                return .cancelled
            default: return .listening(listener)
            }
        } catch {
            Self.refused.add(self)
            return switch error {
            case .eventHandler(let status), .hotKeyRegistration(_, let status): .refused(shortcut, status)
            default: .refused(shortcut, Int32(eventHotKeyExistsErr))
            }
        }
    }
}
