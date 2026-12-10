import AppKit
import AsyncAlgorithms
import CoreGraphics
import Foundation
import Host
import KeyLayout

// --- [MODELS] --------------------------------------------------------------------------

package struct LoginSession: Codable, Equatable, Sendable {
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

    package init(onConsole: Bool, locked: Bool, asleep: Bool, secureInput: Bool) {
        (self.onConsole, self.locked, self.asleep, self.secureInput) = (onConsole, locked, asleep, secureInput)
    }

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
    // --- [CONSTANTS]

    private static let screenIsLockedKey = "CGSSessionScreenIsLocked"
    private static let lockNotifications = [
        "com.apple.screenIsLocked",
        "com.apple.screenIsUnlocked",
    ]

    // --- [QUERIES]

    package static func current() -> Self {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return Self(
            onConsole: session?[kCGSessionOnConsoleKey] as? Bool == true,
            locked: session?[Self.screenIsLockedKey] as? Bool == true,
            asleep: CGDisplayIsAsleep(CGMainDisplayID()) != 0,
            secureInput: isSecureInputEnabled(),
        )
    }

    package static func changes() -> some AsyncSequence<Self, Never> & Sendable {
        changes(extraTriggers: [Void]().async)
    }

    package static func changes<S: AsyncSequence<Void, Never> & Sendable>(
        extraTriggers: S,
        read: @escaping @Sendable () -> Self = { Self.current() },
    ) -> some AsyncSequence<Self, Never> & Sendable {
        let (activations, activation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let workspace: NotificationCenter = NSWorkspace.shared.notificationCenter
        let tokens: [NotificationCenter.ObservationToken] = [
            workspace.addObserver(for: NSWorkspace.SessionDidBecomeActiveMessage.self) { _ in activation.yield() },
            workspace.addObserver(for: NSWorkspace.SessionDidResignActiveMessage.self) { _ in activation.yield() },
        ]
        activation.onTermination = { _ in
            for token in tokens { workspace.removeObserver(token) }
        }
        let screens = merge(
            workspace.messages(for: NSWorkspace.ScreensDidSleepMessage.self).map { _ in () },
            workspace.messages(for: NSWorkspace.ScreensDidWakeMessage.self).map { _ in () },
            activations,
        )
        let triggers = merge(screens, DistributedNotification.stream(names: Self.lockNotifications), extraTriggers)
        return chain([()].async, triggers)
            .map { _ in read() }
            .removeDuplicates()
    }
}
