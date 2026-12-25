internal import AppKit
internal import AsyncAlgorithms
internal import CoreGraphics
public import Foundation
internal import Host
internal import IOKit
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

    @MemberwiseInit(.public) public struct SecureInput: Codable, Equatable, Sendable { @Init(default: nil) public let frontmostWhenEnabled: pid_t? }

    private static let screenSaverStarted = Notification.Name("com.apple.screensaver.didstart")

    public let onConsole: Bool
    public let locked: Bool
    public let asleep: Bool
    @Init(default: nil) public let secureInput: SecureInput?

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
        let displays: [Display.ID] =
            switch Result(catching: { () throws(DesktopError) in try Display.ids(.online) }) {
            case .success(let online): online
            case .failure: [.main]
            }
        return Self(
            onConsole: session?[kCGSessionOnConsoleKey] as? Bool == true, locked: session?["CGSSessionScreenIsLocked"] as? Bool == true, asleep: !displays.isEmpty && displays.allSatisfy(\.isAsleep),
            secureInput: CGEventSource.isSecureInputEnabled ? .current() : nil)
    }

    public static func changes(read: @escaping @Sendable () -> Self = current) throws(DesktopError) -> some AsyncSequence<Self, Never> & Sendable { changes(on: try systemEvents(), read: read) }

    public static func changes(on triggers: some AsyncSequence<Void, Never> & Sendable, read: @escaping @Sendable () -> Self = current) -> some AsyncSequence<Self, Never> & Sendable {
        chain([()].async, triggers).map { _ in read() }.removeDuplicates()
    }

    public static func screenSaverChanges() -> some AsyncSequence<Bool, Never> & Sendable {
        let names: Set<Notification.Name> = [screenSaverStarted, .init("com.apple.screensaver.didstop"), .init("com.apple.screenIsUnlocked")]
        return screenSaverChanges(on: DistributedNotificationCenter.notifications(named: names, bufferingPolicy: .unbounded, \.name))
    }

    public static func screenSaverChanges(on names: some AsyncSequence<Notification.Name, Never> & Sendable) -> some AsyncSequence<Bool, Never> & Sendable {
        names.map { name in name == screenSaverStarted }.removeDuplicates()
    }

    public static func systemEvents() throws(DesktopError) -> some AsyncSequence<Void, Never> & Sendable {
        let workspace = NSWorkspace.shared.notificationCenter
        let console = merge(workspace.signals(of: NSWorkspace.self, for: .sessionDidBecomeActive), workspace.signals(of: NSWorkspace.self, for: .sessionDidResignActive))
        let screens = merge(workspace.signals(of: NSWorkspace.self, for: .screensDidSleep), workspace.signals(of: NSWorkspace.self, for: .screensDidWake))
        let locks = DistributedNotificationCenter.notifications(named: [.init("com.apple.screenIsLocked"), .init("com.apple.screenIsUnlocked")]) { _ in () }
        return merge(console, screens, merge(try Display.reconfigurations(), locks))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LoginSession.SecureInput {
    package init(consoleUsers: [[String: Any]], userID: uid_t) {
        let session = consoleUsers.first { user in (user[kCGSessionUserIDKey] as? NSNumber)?.uint32Value == userID }
        self.init(frontmostWhenEnabled: (session?["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value)
    }

    fileprivate static func current() -> Self {
        let resources = IORegistryEntryCopyFromPath(kIOMainPortDefault, "IOService:/IOResources" as CFString)
        defer { _ = IOObjectRelease(resources) }
        let users = unsafe IORegistryEntryCreateCFProperty(resources, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [[String: Any]]
        return Self(consoleUsers: users ?? [], userID: getuid())
    }
}
