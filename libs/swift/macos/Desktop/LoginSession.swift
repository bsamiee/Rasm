internal import AppKit
internal import AsyncAlgorithms
internal import CoreGraphics
internal import Foundation
internal import Host
internal import Keyboard

// --- [MODELS] --------------------------------------------------------------------------

public struct LoginSession: Codable, Equatable, Sendable {
    // --- [STATE]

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

    public init(onConsole: Bool, locked: Bool, asleep: Bool, secureInput: Bool) { (self.onConsole, self.locked, self.asleep, self.secureInput) = (onConsole, locked, asleep, secureInput) }

    public var availability: Availability {
        switch (onConsole, locked, asleep) {
        case (false, _, _): .notOnConsole
        case (true, true, _): .screenLocked
        case (true, false, true): .displayAsleep
        case (true, false, false): .available
        }
    }

    // --- [OBSERVATION]

    public static func current() -> Self {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let displays: [CGDirectDisplayID] =
            switch Result(catching: { () throws(DesktopError) in try Display.ids(.online) }) {
            case .success(let ids): ids
            case .failure: [CGMainDisplayID()]
            }
        return Self(
            onConsole: session?[kCGSessionOnConsoleKey] as? Bool == true, locked: session?["CGSSessionScreenIsLocked"] as? Bool == true,
            asleep: !displays.isEmpty && displays.allSatisfy { display in CGDisplayIsAsleep(display) != 0 }, secureInput: isSecureInputEnabled())
    }

    public static func changes(on triggers: some AsyncSequence<Void, Never> & Sendable = systemEvents(), read: @escaping @Sendable () -> Self = current) -> some AsyncSequence<Self, Never> & Sendable {
        chain([()].async, triggers).map { _ in read() }.removeDuplicates()
    }

    public static func systemEvents() -> some AsyncSequence<Void, Never> & Sendable {
        let workspace = NSWorkspace.shared.notificationCenter
        let (activity, active) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let tokens = [
            workspace.addObserver(for: NSWorkspace.SessionDidBecomeActiveMessage.self) { _ in active.yield() },
            workspace.addObserver(for: NSWorkspace.SessionDidResignActiveMessage.self) { _ in active.yield() }
        ]
        active.onTermination = { _ in tokens.forEach { token in workspace.removeObserver(token) } }
        let screens = merge(workspace.messages(for: NSWorkspace.ScreensDidSleepMessage.self).map { _ in () }, workspace.messages(for: NSWorkspace.ScreensDidWakeMessage.self).map { _ in () }, activity)
        let locks = DistributedNotification.stream(names: ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"])
        let displays: AsyncStream<Void> =
            switch Result(catching: { () throws(DesktopError) in try Display.changes() }) {
            case .success(let stream): stream
            case .failure: AsyncStream(unfolding: { nil })
            }
        return merge(screens, displays, locks)
    }
}
