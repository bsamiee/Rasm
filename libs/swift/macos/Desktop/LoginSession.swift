internal import AppKit
internal import AsyncAlgorithms
internal import CoreGraphics
internal import Foundation
internal import Host
internal import Keyboard

// --- [MODELS] --------------------------------------------------------------------------

package struct LoginSession: Codable, Equatable, Sendable {
    // --- [STATE]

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
        let blocking: [(blocks: Bool, availability: Availability)] = [(!onConsole, .notOnConsole), (locked, .screenLocked), (asleep, .displayAsleep)]
        return blocking.first(where: \.blocks)?.availability ?? .available
    }

    // --- [OBSERVATION]

    package static func current() -> Self {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let displays: [CGDirectDisplayID] =
            switch Result(catching: { () throws(DesktopError) in try Display.ids(.online) }) {
            case .success(let ids): ids
            case .failure: [CGMainDisplayID()]
            }
        return Self(
            onConsole: session?[kCGSessionOnConsoleKey] as? Bool == true,
            locked: session?["CGSSessionScreenIsLocked"] as? Bool == true,
            asleep: !displays.isEmpty && displays.allSatisfy { display in CGDisplayIsAsleep(display) != 0 },
            secureInput: isSecureInputEnabled()
        )
    }

    package static func changes(
        extraTriggers: some AsyncSequence<Void, Never> & Sendable = AsyncStream<Void>(unfolding: { nil }),
        read: @escaping @Sendable () -> Self = current
    ) -> some AsyncSequence<Self, Never> & Sendable {
        let workspace = NSWorkspace.shared.notificationCenter
        let (activity, active) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let tokens = [
            workspace.addObserver(for: NSWorkspace.SessionDidBecomeActiveMessage.self) { _ in active.yield() },
            workspace.addObserver(for: NSWorkspace.SessionDidResignActiveMessage.self) { _ in active.yield() },
        ]
        active.onTermination = { _ in tokens.forEach { token in workspace.removeObserver(token) } }
        let screens = merge(
            workspace.messages(for: NSWorkspace.ScreensDidSleepMessage.self).map { _ in () },
            workspace.messages(for: NSWorkspace.ScreensDidWakeMessage.self).map { _ in () },
            activity
        )
        let locks = DistributedNotification.stream(names: ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"])
        let displays: AsyncStream<Void> =
            switch Result(catching: { () throws(DesktopError) in try Display.changes() }) {
            case .success(let stream): stream
            case .failure: AsyncStream(unfolding: { nil })
            }
        return chain([()].async, merge(merge(screens, displays), locks, extraTriggers)).map { _ in read() }.removeDuplicates()
    }
}
