internal import AppKit
internal import AsyncAlgorithms
internal import CoreGraphics
internal import Foundation
internal import Host
internal import Keyboard
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LoginSession: Codable, Equatable, Sendable {
    public enum Availability: Equatable, Sendable {
        case available
        case notOnConsole
        case screenLocked
        case displayAsleep
    }

    public let onConsole: Bool
    public let locked: Bool
    public let asleep: Bool
    public let secureInput: Bool

    public var availability: Availability {
        switch (onConsole, locked, asleep) {
        case (false, _, _): .notOnConsole
        case (true, true, _): .screenLocked
        case (true, false, true): .displayAsleep
        case (true, false, false): .available
        }
    }

    public static func current() -> Self {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let displays: [Display.Configuration] =
            switch Result(catching: { () throws(DesktopError) in try Display.Configuration.list(.online) }) {
            case .success(let online): online
            case .failure: [.main]
            }
        return Self(
            onConsole: session?[kCGSessionOnConsoleKey] as? Bool == true, locked: session?["CGSSessionScreenIsLocked"] as? Bool == true, asleep: !displays.isEmpty && displays.allSatisfy(\.isAsleep),
            secureInput: CGEventSource.isSecureInputEnabled)
    }

    public static func changes(read: @escaping @Sendable () -> Self = current) throws(DesktopError) -> some AsyncSequence<Self, Never> & Sendable { changes(on: try systemEvents(), read: read) }

    public static func changes(on triggers: some AsyncSequence<Void, Never> & Sendable, read: @escaping @Sendable () -> Self = current) -> some AsyncSequence<Self, Never> & Sendable {
        chain([()].async, triggers).map { _ in read() }.removeDuplicates()
    }

    public static func systemEvents() throws(DesktopError) -> some AsyncSequence<Void, Never> & Sendable {
        let displays = try Display.reconfigurations()
        let workspace = NSWorkspace.shared.notificationCenter
        let activity = workspace.stream { center, changed in
            [
                center.addObserver(for: NSWorkspace.SessionDidBecomeActiveMessage.self) { _ in changed.yield() },
                center.addObserver(for: NSWorkspace.SessionDidResignActiveMessage.self) { _ in changed.yield() }
            ]
        }
        let screens = merge(workspace.messages(for: NSWorkspace.ScreensDidSleepMessage.self).map { _ in () }, workspace.messages(for: NSWorkspace.ScreensDidWakeMessage.self).map { _ in () }, activity)
        let locks = DistributedNotificationCenter.notifications(named: [.init("com.apple.screenIsLocked"), .init("com.apple.screenIsUnlocked")]) { _ in () }
        return merge(screens, displays, locks)
    }
}
