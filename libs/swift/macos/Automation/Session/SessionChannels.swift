internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import Concurrency
internal import Darwin
internal import Foundation
internal import OrderedCollections
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

extension ApplicationSession {
    struct ProcessedEvent: Sendable {
        let userData: Int64
        let stateID: Int64

        init?(_ notification: ElementNotification<some Hashable & Sendable>, from process: pid_t = getpid()) {
            switch notification.eventSource {
            case (process, let userData, let stateID)?: (self.userData, self.stateID) = (userData, stateID)
            case .some, nil: return nil
            }
        }
    }

    struct NotificationSummary: Sendable {
        let names: Set<NSAccessibility.Notification>
        let since: ContinuousClock.Instant
        var menu: (name: NSAccessibility.Notification, at: ContinuousClock.Instant)?

        var createsSurface: Bool { includes(anyOf: .createsSurface) }
        var changesFocus: Bool { names.contains(.focusedUIElementChanged) || includes(anyOf: .selectsWindow) }
        var changesContent: Bool { names.contains(.valueChanged) || names.contains(.selectedTextChanged) }

        func includes(anyOf asked: Set<NSAccessibility.Notification>) -> Bool { !names.isDisjoint(with: asked) }

        func followed(by later: Self) -> Self {
            Self(names: names.union(later.names), since: max(since, later.since), menu: [later.menu, menu].compactMap(\.self).max { first, second in first.at < second.at })
        }
    }

    struct NotificationBuffer: Sendable {
        var marks: OrderedDictionary<AXElementHandle, NotificationSummary> = [:]
        var announcements: [InstanceEvent.Change] = []

        mutating func record(_ mark: NotificationSummary, on targets: [AXElementHandle], announcing announcement: InstanceEvent.Change?) {
            marks.merge(targets.lazy.map { ($0, mark) }) { held, later in held.followed(by: later) }
            announcements += [announcement].compactMap(\.self)
        }
    }

    final class Channels: Sendable {
        enum Wake: Sendable {
            case update
            case windows
            case interruption
            case appearance
        }

        let updates = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let windowUpdates = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let live = Broadcast<Message>()
        let processedEvents = Broadcast<ProcessedEvent>()
        let dragNotifications = Broadcast<DragNotification>()
        let absorbing = Broadcast<Bool>()
        let windowAppeared = Broadcast<Void>()
        let demanded = Broadcast<Void>()
        let stepped = Broadcast<Void>()
        let stopping = Broadcast<Void>()
        private let notifications = Mutex<(buffer: NotificationBuffer, sources: [NSAccessibility.Notification: Broadcast<Void>])?>((NotificationBuffer(), [:]))

        var termination: some AsyncSequence<Message, Never> & Sendable { chain(stopping.stream(), [()].async).map { _ in Message.failure(.system(.noSuchProcess)) } }

        func wake(_ wakes: [Wake]) {
            wakes.forEach { wake in
                switch wake {
                case .update: updates.continuation.yield()
                case .windows: windowUpdates.continuation.yield()
                case .interruption: absorbing.yield(false)
                case .appearance: windowAppeared.yield(())
                }
            }
        }

        func signals(of name: NSAccessibility.Notification) -> AsyncStream<Void> {
            let stream = notifications.withLock { active -> AsyncStream<Void>? in
                let source = active != nil && Set<NSAccessibility.Notification>.session.contains(name) ? active?.sources[name] ?? Broadcast<Void>() : nil
                active?.sources[name] = source
                return source?.stream(bufferingPolicy: .bufferingNewest(1))
            }
            return stream ?? AsyncStream { $0.finish() }
        }

        func receive(_ notification: ElementNotification<AXElementHandle>, at instant: ContinuousClock.Instant) {
            let name = notification.name
            switch (name, DragNotification.notifications[name]) {
            case (.eventProcessed, _): ProcessedEvent(notification).flatMap { event in notifications.withLock { $0 == nil ? nil : processedEvents.enqueue([event]) } }?()
            case (_, let drag?): notifications.withLock { $0 == nil ? nil : dragNotifications.enqueue([drag]) }?()
            case (_, nil):
                let named = notification.elements() + notification.elements(.remoteApplicationElements)
                let targets = name == .uiElementDestroyed || named.isEmpty ? [notification.element] + named : named
                let spoken = notification.announcement.flatMap { message in message.text.allSatisfy(\.isWhitespace) ? nil : message }
                let announcement = spoken.map { message in InstanceEvent.Change.announced(text: message.text, priority: message.priority.flatMap(InstanceEvent.Change.Priority.init)) }
                let changesMenu = name == .menuOpened || name == .menuClosed
                let mark = NotificationSummary(names: changesMenu ? [] : [name], since: instant, menu: changesMenu ? (name, instant) : nil)
                let deliver = notifications.withLock { active in
                    active?.buffer.record(mark, on: targets, announcing: announcement)
                    return active?.sources[name]?.enqueue([()])
                }
                deliver?()
                wake(mark.createsSurface ? [.appearance, .interruption, .update] : [.interruption, .update])
            }
        }

        func takeNotifications() -> NotificationBuffer? {
            notifications.withLock { active in
                defer { active?.buffer = NotificationBuffer() }
                return active?.buffer
            }
        }

        func hasPendingMark(on elements: Set<AXUIElement>, since asked: ContinuousClock.Instant) -> Bool {
            notifications.withLock { active in
                active?.buffer.marks.contains { handle, mark in elements.contains(handle.element) && (mark.since >= asked || mark.menu?.name == .menuClosed || mark.names.contains(.uiElementDestroyed))
                } == true
            }
        }
        func hasPendingMark(where matches: (NotificationSummary) -> Bool = { _ in true }) -> Bool { notifications.withLock { $0?.buffer.marks.values.contains(where: matches) ?? false } }

        func finish() -> [InstanceEvent.Change] {
            let finished = notifications.withLock { $0.take() }
            stopping.finish()
            [updates, windowUpdates].forEach { $0.continuation.finish() }
            demanded.finish()
            windowAppeared.finish()
            finished?.sources.values.forEach { $0.finish() }
            processedEvents.finish()
            dragNotifications.finish()
            absorbing.finish()
            return finished?.buffer.announcements ?? []
        }
    }
}
