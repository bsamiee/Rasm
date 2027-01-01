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
    struct EventReceipt: Sendable {
        let userData: Int64
        let stateID: Int64

        static func decode(_ fields: [NSAccessibility.NotificationUserInfoKey: AttributeValue<AXElementHandle>], from process: pid_t) -> Self? {
            switch (
                fields[.eventSourceProcessID]?.integer.flatMap(pid_t.init(exactly:)), fields[.eventSourceUserData]?.integer.flatMap(Int64.init(exactly:)),
                fields[.eventSourceStateID]?.integer.flatMap(Int64.init(exactly:))
            ) {
            case (.some(process), let userData?, let stateID?): Self(userData: userData, stateID: stateID)
            case (.some, _, _), (nil, _, _): nil
            }
        }

        static func supported(_ answer: AttributeObservation<AXElementHandle>) throws(AccessibilityError) -> Bool {
            switch answer {
            case .refused(.attributeUnsupported), .refused(.noValue): false
            default: try answer.requiredValue().flag.required()
            }
        }
    }

    struct NotificationSummary: Sendable {
        let names: Set<NSAccessibility.Notification>
        let since: ContinuousClock.Instant
        var menu: (name: NSAccessibility.Notification, at: ContinuousClock.Instant)?

        var createsSurface: Bool { includes(anyOf: passiveSessionNotifications) }
        var changesFocus: Bool { names.contains(.focusedUIElementChanged) || includes(anyOf: windowSelectionNotifications) }
        var changesContent: Bool { names.contains(.valueChanged) || names.contains(.selectedTextChanged) }

        func includes(anyOf asked: Set<NSAccessibility.Notification>) -> Bool { !names.isDisjoint(with: asked) }

        func followed(by later: Self) -> Self {
            let visibility =
                switch (menu, later.menu) {
                case (let held?, let next?) where held.at > next.at: menu
                default: later.menu ?? menu
                }
            return Self(names: names.union(later.names), since: max(since, later.since), menu: visibility)
        }
    }

    struct NotificationBuffer: Sendable {
        var marks: OrderedDictionary<AXElementHandle, NotificationSummary> = [:]
        var announcements: [InstanceEvent.Change] = []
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
        let eventReceipts = Broadcast<EventReceipt>()
        let dragNotices = Broadcast<DragNotice>()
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

        func notices(of name: NSAccessibility.Notification) -> AsyncStream<Void> {
            let stream = notifications.withLock { active -> AsyncStream<Void>? in
                let source = active != nil && sessionNotifications.contains(name) ? active?.sources[name] ?? Broadcast<Void>() : nil
                active?.sources[name] = source
                return source?.stream(bufferingPolicy: .bufferingNewest(1))
            }
            return stream ?? AsyncStream { $0.finish() }
        }

        func receive(_ notification: ElementNotification<AXElementHandle>, at instant: ContinuousClock.Instant) {
            let (name, fields) = (notification.name, notification.fields)
            switch (name, DragNotice.notifications[name]) {
            case (.eventProcessed, _):
                switch EventReceipt.decode(fields, from: getpid()) {
                case let receipt?: notifications.withLock { $0 == nil ? nil : eventReceipts.enqueue([receipt]) }?()
                case nil: ()
                }
            case (_, let notice?): notifications.withLock { $0 == nil ? nil : dragNotices.enqueue([notice]) }?()
            case (_, nil):
                let named: [AXElementHandle] = [NSAccessibility.NotificationUserInfoKey.uiElements, .remoteApplicationElements].flatMap(notification.elements)
                let targets = name == .uiElementDestroyed || named.isEmpty ? [notification.element] + named : named
                let message = name == .announcementRequested ? fields[.announcement]?.string : nil
                let spoken = message.flatMap { text in text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text }
                let announced = spoken.map { text in InstanceEvent.Change.announced(text: text, priority: fields[.priority]?.integer.flatMap(InstanceEvent.Change.Priority.level)) }
                let mark: NotificationSummary =
                    switch name {
                    case .menuOpened, .menuClosed: NotificationSummary(names: [], since: instant, menu: (name, instant))
                    default: NotificationSummary(names: [name], since: instant)
                    }
                let deliver = notifications.withLock { active in
                    active?.buffer.marks.merge(targets.lazy.map { ($0, mark) }) { held, later in held.followed(by: later) }
                    switch announced {
                    case let change?: active?.buffer.announcements.append(change)
                    case nil: break
                    }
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
            eventReceipts.finish()
            dragNotices.finish()
            absorbing.finish()
            return finished?.buffer.announcements ?? []
        }
    }
}
