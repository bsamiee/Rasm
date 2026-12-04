import AppKit
import AsyncAlgorithms
import Carbon.HIToolbox
import SPI.SkyLight

// --- [MODELS] --------------------------------------------------------------------------

package struct LoginSession: Encodable, Equatable, Sendable {
    let onConsole: Bool
    let locked: Bool
    let asleep: Bool
    let secureInput: Bool
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LoginSession {
    private static var console: (onConsole: Bool, locked: Bool, asleep: Bool) {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return (session?[kCGSessionOnConsoleKey] as? Bool == true, session?[kCGSessionScreenIsLockedKey] as? Bool == true, CGDisplayIsAsleep(CGMainDisplayID()) != 0)
    }

    static func current() -> Self {
        let (onConsole, locked, asleep) = console
        return Self(onConsole: onConsole, locked: locked, asleep: asleep, secureInput: IsSecureEventInputEnabled())
    }

    package static func changes(from sessions: SessionRegistry) -> some AsyncSequence<Result<Self, ApplicationFailure>, Never> & Sendable {
        let (activations, activation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let workspace: NotificationCenter = NSWorkspace.shared.notificationCenter
        let distributed: DistributedNotificationCenter = .default()
        let tokens: [NotificationCenter.ObservationToken] = [
            workspace.addObserver(for: NSWorkspace.SessionDidBecomeActiveMessage.self) { _ in activation.yield() },
            workspace.addObserver(for: NSWorkspace.SessionDidResignActiveMessage.self) { _ in activation.yield() },
        ]
        nonisolated(unsafe) let locks: [any NSObjectProtocol] = [kScreenIsLockedNotification, kScreenIsUnlockedNotification].map { (name: String) -> any NSObjectProtocol in
            distributed.addObserver(forName: Notification.Name(name), object: nil, queue: nil) { _ in activation.yield() }
        }
        activation.onTermination = { _ in
            for token in tokens { workspace.removeObserver(token) }
            for observer in unsafe locks { distributed.removeObserver(observer) }
        }
        let screens = merge(
            workspace.messages(for: NSWorkspace.ScreensDidSleepMessage.self).map { (_: NSWorkspace.ScreensDidSleepMessage) -> Void in () },
            workspace.messages(for: NSWorkspace.ScreensDidWakeMessage.self).map { (_: NSWorkspace.ScreensDidWakeMessage) -> Void in () },
            activations,
        )
        let secureNotices: Set<WindowNotification> = [WindowNotification.secureInputEnabled, WindowNotification.secureInputDisabled]
        let secureInput: AsyncStream<Result<WindowServerConnection.Notice, ApplicationFailure>> = sessions.notices(of: secureNotices)
        let secureChanges = secureInput.map { (delivered: Result<WindowServerConnection.Notice, ApplicationFailure>) -> Result<Void, ApplicationFailure> in
            delivered.map { (_: WindowServerConnection.Notice) -> Void in () }
        }
        let sessionChanges = screens.map { (_: Void) -> Result<Void, ApplicationFailure> in .success(()) }
        let changed = chain([Result<Void, ApplicationFailure>.success(())].async, merge(sessionChanges, secureChanges))
        let readings = changed.map { (change: Result<Void, ApplicationFailure>) -> Result<Self, ApplicationFailure> in change.map { (_: Void) -> Self in current() } }
        return readings.removeDuplicates()
    }

    package static func require(_ subject: String) throws(ApplicationFailure) {
        let reason: ApplicationFailure.Reason? =
            switch console {
                case (false, _, _): .notOnConsole
                case (true, true, _): .screenLocked
                case (true, false, true): .displayAsleep
                case (true, false, false): nil
            }
        if let reason { throw ApplicationFailure(subject: subject, reason: reason) }
    }
}
