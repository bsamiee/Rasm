internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Concurrency
internal import ConcurrencyExtras
internal import Darwin
internal import Foundation
internal import Synchronization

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

        var createsSurface: Bool { includes(anyOf: passiveSessionNotifications) }
        var changesFocus: Bool { names.contains(.focusedUIElementChanged) || includes(anyOf: windowSelectionNotifications) }
        var changesContent: Bool { names.contains(.valueChanged) || names.contains(.selectedTextChanged) }

        func includes(anyOf asked: Set<NSAccessibility.Notification>) -> Bool { !names.isDisjoint(with: asked) }

        func followed(by later: Self) -> Self {
            Self(names: (later.includes(anyOf: menuVisibilityNotifications) ? names.subtracting(menuVisibilityNotifications) : names).union(later.names), since: later.since)
        }
    }

    struct NotificationBuffer: Sendable {
        var marks: [AXElementHandle: NotificationSummary] = [:]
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
            let source = notifications.withLock { active -> Broadcast<Void>? in
                switch active?.sources[name] {
                case nil where active != nil && sessionNotifications.contains(name):
                    let broadcast = Broadcast<Void>()
                    active?.sources[name] = broadcast
                    return broadcast
                case let existing: return existing
                }
            }
            return source?.stream(bufferingPolicy: .bufferingNewest(1)) ?? .finished
        }

        func receive(_ notification: ElementNotification<AXElementHandle>, at instant: ContinuousClock.Instant) {
            let (name, fields) = (notification.name, notification.fields)
            switch (name, DragNotice.notifications[name]) {
            case (.eventProcessed, _):
                switch EventReceipt.decode(fields, from: getpid()) {
                case let receipt?: eventReceipts.yield(receipt)
                case nil: ()
                }
            case (_, let notice?): dragNotices.yield(notice)
            case (_, nil):
                let named: [AXElementHandle] = [NSAccessibility.NotificationUserInfoKey.uiElements, .remoteApplicationElements].flatMap(notification.elements)
                let targets = name == .uiElementDestroyed || named.isEmpty ? [notification.element] + named : named
                let message = name == .announcementRequested ? fields[.announcement]?.string : nil
                let spoken = message.flatMap { text in text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text }
                let announced = spoken.map { text in InstanceEvent.Change.announced(text: text, priority: fields[.priority]?.integer.flatMap(InstanceEvent.Change.Priority.level)) }
                let mark = NotificationSummary(names: [name], since: instant)
                let source = notifications.withLock { active in
                    active?.buffer.marks.merge(targets.lazy.map { ($0, mark) }) { held, later in held.followed(by: later) }
                    switch announced {
                    case let change?: active?.buffer.announcements.append(change)
                    case nil: break
                    }
                    return active?.sources[name]
                }
                source?.yield(())
                wake(mark.createsSurface ? [.appearance, .interruption, .update] : [.interruption, .update])
            }
        }

        func takeNotifications() -> NotificationBuffer? {
            notifications.withLock { active in
                let pending = active?.buffer
                active?.buffer = NotificationBuffer()
                return pending
            }
        }

        func hasPendingMark(on elements: Set<AXUIElement>, since asked: ContinuousClock.Instant) -> Bool {
            notifications.withLock { active in active?.buffer.marks.contains { handle, mark in mark.since >= asked && elements.contains(handle.element) } == true }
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
