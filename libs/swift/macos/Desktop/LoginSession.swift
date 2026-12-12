internal import AppKit
internal import AsyncAlgorithms
internal import CoreGraphics
internal import Foundation
internal import Host
internal import KeyLayout

// --- [MODELS] --------------------------------------------------------------------------

public struct LoginSession: Codable, Equatable, Sendable {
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LoginSession {
    public static func current() -> Self {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return Self(
            onConsole: session?[kCGSessionOnConsoleKey] as? Bool == true, locked: session?["CGSSessionScreenIsLocked"] as? Bool == true, asleep: CGDisplayIsAsleep(CGMainDisplayID()) != 0,
            secureInput: isSecureInputEnabled())
    }

    public static func changes(
        extraTriggers: some AsyncSequence<Void, Never> & Sendable = AsyncStream<Void>.makeStream().stream, read: @escaping @Sendable () -> Self = current
    ) -> some AsyncSequence<Self, Never> & Sendable {
        let workspace = NSWorkspace.shared.notificationCenter
        let (activity, active) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let tokens = [
            workspace.addObserver(for: NSWorkspace.SessionDidBecomeActiveMessage.self) { _ in active.yield() },
            workspace.addObserver(for: NSWorkspace.SessionDidResignActiveMessage.self) { _ in active.yield() },
            workspace.addObserver(for: NSWorkspace.ScreensDidSleepMessage.self) { _ in active.yield() }, workspace.addObserver(for: NSWorkspace.ScreensDidWakeMessage.self) { _ in active.yield() }
        ]
        active.onTermination = { _ in tokens.forEach { token in workspace.removeObserver(token) } }
        let locks = DistributedNotification.stream(names: ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"])
        return chain([()].async, merge(activity, locks, extraTriggers)).map { _ in read() }.removeDuplicates()
    }
}
