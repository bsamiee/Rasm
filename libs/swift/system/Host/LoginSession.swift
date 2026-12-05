import AppKit
import AsyncAlgorithms
import Carbon.HIToolbox
import Foundation
import SPI.SkyLight

// --- [MODELS] --------------------------------------------------------------------------

package struct LoginSession: Encodable, Equatable, Sendable {
    package enum Availability: Equatable, Sendable {
        case available
        case notOnConsole
        case screenLocked
        case displayAsleep
    }

    package let onConsole: Bool
    package let locked: Bool
    package let asleep: Bool
    package let secureInput: Bool

    package var availability: Availability {
        switch (onConsole, locked, asleep) {
            case (false, _, _): .notOnConsole
            case (true, true, _): .screenLocked
            case (true, false, true): .displayAsleep
            case (true, false, false): .available
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LoginSession {
    package static func current() -> Self {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return Self(
            onConsole: session?[kCGSessionOnConsoleKey] as? Bool == true,
            locked: session?[kCGSessionScreenIsLockedKey] as? Bool == true,
            asleep: CGDisplayIsAsleep(CGMainDisplayID()) != 0,
            secureInput: IsSecureEventInputEnabled(),
        )
    }

    package static func changes() -> some AsyncSequence<Self, Never> & Sendable {
        changes(extraTriggers: AsyncStream<Void> { continuation in continuation.finish() })
    }

    package static func changes<S: AsyncSequence<Void, Never> & Sendable>(extraTriggers: S) -> some AsyncSequence<Self, Never> & Sendable {
        let (activations, activation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let workspace: NotificationCenter = NSWorkspace.shared.notificationCenter
        let distributed: DistributedNotificationCenter = .default()
        let tokens: [NotificationCenter.ObservationToken] = [
            workspace.addObserver(for: NSWorkspace.SessionDidBecomeActiveMessage.self) { _ in activation.yield() },
            workspace.addObserver(for: NSWorkspace.SessionDidResignActiveMessage.self) { _ in activation.yield() },
        ]
        nonisolated(unsafe) let locks: [any NSObjectProtocol] = [kScreenIsLockedNotification, kScreenIsUnlockedNotification].map { name in
            distributed.addObserver(forName: Notification.Name(name), object: nil, queue: nil) { _ in activation.yield() }
        }
        activation.onTermination = { _ in
            for token in tokens { workspace.removeObserver(token) }
            for observer in unsafe locks { distributed.removeObserver(observer) }
        }
        let screens = merge(
            workspace.messages(for: NSWorkspace.ScreensDidSleepMessage.self).map { _ in () },
            workspace.messages(for: NSWorkspace.ScreensDidWakeMessage.self).map { _ in () },
            activations,
        )
        return chain([()].async, merge(screens, extraTriggers))
            .map { _ in current() }
            .removeDuplicates()
    }
}
