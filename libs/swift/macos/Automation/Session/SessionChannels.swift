internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import Concurrency
internal import ConcurrencyExtras
internal import Darwin
internal import Encoding
internal import Foundation
internal import Processes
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
        private let notified = Dictionary(uniqueKeysWithValues: sessionNotifications.map { name in (name, Broadcast<Void>()) })
        private let pending = Mutex<NotificationBuffer?>(NotificationBuffer())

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

        func notices(of name: NSAccessibility.Notification) -> AsyncStream<Void> { notified[name]?.stream(bufferingPolicy: .bufferingNewest(1)) ?? .finished }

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
                pending.withLock { buffer in
                    buffer?.marks.merge(targets.map { ($0, mark) }) { held, later in held.followed(by: later) }
                    buffer?.announcements += [announced].compactMap(\.self)
                }
                notified[name]?.yield(())
                wake([.interruption, .update])
            }
        }

        func takeNotifications() -> NotificationBuffer? {
            pending.withLock { buffer in
                let next = buffer.map { _ in NotificationBuffer() }
                return exchange(&buffer, with: next)
            }
        }

        func hasPendingMark(on elements: Set<AXUIElement>, since asked: ContinuousClock.Instant) -> Bool {
            pending.withLock { buffer in buffer?.marks.contains { handle, mark in mark.since >= asked && elements.contains(handle.element) } == true }
        }
        func hasPendingMark(where matches: (NotificationSummary) -> Bool = { _ in true }) -> Bool { pending.withLock { buffer -> Bool in buffer?.marks.values.contains(where: matches) ?? false } }

        func finish() -> [InstanceEvent.Change] {
            stopping.finish()
            [updates, windowUpdates].forEach { $0.continuation.finish() }
            ([demanded, windowAppeared] + notified.values).forEach { $0.finish() }
            eventReceipts.finish()
            dragNotices.finish()
            absorbing.finish()
            return pending.withLock { $0.take() }?.announcements ?? []
        }
    }
}
