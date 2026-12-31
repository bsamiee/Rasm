internal import AppKit
internal import AsyncAlgorithms
internal import CasePaths
internal import Concurrency
internal import CoreGraphics
public import Darwin
internal import Encoding
public import Foundation
internal import Host
internal import IOKit
internal import Keyboard
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct LoginSession: Codable, Equatable, Sendable {
    public enum Availability: Equatable, Sendable {
        case available
        case notOnConsole
        case screenLocked
        case displayAsleep
    }

    @MemberwiseInit(.public) public struct SecureInput: Codable, Equatable, Sendable { @Init(default: nil) public let frontmostWhenEnabled: pid_t? }

    private enum CodingKeys: String, CodingKey {
        case onConsole
        case lockIndication = "locked"
        case asleep
        case secureInput
    }

    public let onConsole: Bool
    public let lockIndication: Bool?
    public let asleep: Bool
    public let secureInput: SecureInput?

    public init(onConsole: Bool, locked: Bool?, asleep: Bool, secureInput: SecureInput? = nil) {
        (self.onConsole, lockIndication, self.asleep, self.secureInput) = (onConsole, locked, asleep, secureInput)
    }

    public var locked: Bool { lockIndication == true }

    public var availability: Availability {
        switch (onConsole, locked, asleep) {
        case (false, _, _): .notOnConsole
        case (true, true, _): .screenLocked
        case (true, false, true): .displayAsleep
        case (true, false, false): .available
        }
    }

    // --- [READINGS]

    package static var isOnConsole: Bool? { console.isOnConsole }

    private static var console: (isOnConsole: Bool?, lockIndication: Bool?) {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return (session?[kCGSessionOnConsoleKey] as? Bool, session?["CGSSessionScreenIsLocked"] as? Bool)
    }

    private static func reading(asleep: Bool, secureInput: SecureInput? = nil) -> Self {
        let console = console
        return Self(onConsole: console.isOnConsole == true, locked: console.lockIndication, asleep: asleep, secureInput: secureInput)
    }

    private static func everyDisplaySleeps() throws(DesktopError) -> Bool {
        let displays = try Display.ids(.online)
        return !displays.isEmpty && displays.allSatisfy(\.isAsleep)
    }

    public static func currentAvailability() throws(DesktopError) -> Availability {
        switch reading(asleep: false).availability {
        case .available: try everyDisplaySleeps() ? .displayAsleep : .available
        case let decided: decided
        }
    }

    @concurrent public static func current() async throws(DesktopError) -> Self {
        let asleep = try everyDisplaySleeps()
        let isSecured = await CGEventSource.isSecureInputEnabled
        return reading(asleep: asleep, secureInput: isSecured ? .current() : nil)
    }

    // --- [OBSERVATION]

    public static func systemEvents() throws(DesktopError) -> some AsyncSequence<Void, Never> & Sendable {
        let hardware = try DisplayObservation.system.hardwareChanges()
        let workspace = NSWorkspace.shared.notificationCenter
        let console = merge(workspace.signals(of: NSWorkspace.self, for: .sessionDidBecomeActive), workspace.signals(of: NSWorkspace.self, for: .sessionDidResignActive))
        let screens = merge(workspace.signals(of: NSWorkspace.self, for: .screensDidSleep), workspace.signals(of: NSWorkspace.self, for: .screensDidWake))
        let locks = DistributedNotificationCenter.notifications(named: [.init("com.apple.screenIsLocked"), .init("com.apple.screenIsUnlocked")]) { _ in () }
        return merge(console, screens, merge(hardware, locks))
    }

    public static func changes(
        read: @escaping @Sendable () async throws(DesktopError) -> Self = current
    ) throws(DesktopError) -> some AsyncSequence<Result<Self, DesktopError>, Never> & Sendable { changes(on: try systemEvents(), read: read) }

    public static func changes(
        on triggers: some AsyncSequence<Void, Never> & Sendable, read: @escaping @Sendable () async throws(DesktopError) -> Self = current
    ) -> some AsyncSequence<Result<Self, DesktopError>, Never> & Sendable {
        triggers.compactReadings({ await Result(catching: read) }, removingDuplicates: { previous, next in previous == next && previous[case: \.failure] == nil })
    }

    private static let screenSaverStates: [Notification.Name: Bool] = [
        .init("com.apple.screensaver.didstart"): true, .init("com.apple.screensaver.didstop"): false, .init("com.apple.screenIsUnlocked"): false
    ]

    public static func screenSaverChanges() -> some AsyncSequence<Bool, Never> & Sendable {
        screenSaverChanges(on: DistributedNotificationCenter.notifications(named: Set(screenSaverStates.keys), bufferingPolicy: .unbounded, \.name))
    }

    public static func screenSaverChanges(on names: some AsyncSequence<Notification.Name, Never> & Sendable) -> some AsyncSequence<Bool, Never> & Sendable {
        names.compactMap { name in screenSaverStates[name] }.removeDuplicates()
    }

    // --- [WAKE]

    @discardableResult public static func require(waking limit: Duration = .seconds(5), clock: some Clock<Duration> = SuspendingClock()) async throws(DesktopError) -> Self {
        try await require(
            waking: limit, clock: clock, read: current, observe: { () throws(DesktopError) in try systemEvents() },
            activate: { () throws(DesktopError) in try DesktopError.catching(UserActivity(reason: String(reflecting: Self.self)), as: DesktopError.host) })
    }

    static func require<Events: AsyncSequence<Void, Never> & Sendable, Activity: ~Copyable & Sendable>(
        waking limit: Duration, clock: some Clock<Duration>, read: @escaping @Sendable () async throws(DesktopError) -> Self, observe: @escaping @Sendable () throws(DesktopError) -> Events,
        activate: @escaping @Sendable () throws(DesktopError) -> Activity
    ) async throws(DesktopError) -> Self {
        let session = try await read()
        let outcome = await Result { () async throws(DesktopError) -> Self? in
            try await Task.withDeadline(in: session.availability == .displayAsleep ? limit : .zero, clock: clock) { () async throws(DesktopError) -> Self in
                let (events, opening) = (try observe(), try await read())
                switch opening.availability {
                case .available, .notOnConsole, .screenLocked: return opening
                case .displayAsleep:
                    try DesktopError.checkCancellation()
                    let activity = try activate()
                    defer { extendLifetime(activity) }
                    return try await changes(on: events, read: read).first { reading in reading[case: \.success]?.availability != .displayAsleep }?.get() ?? opening
                }
            }
        }
        try DesktopError.checkCancellation()
        let settled = try outcome.get() ?? session
        return switch settled.availability {
        case .available: settled
        case .notOnConsole: throw .notOnConsole
        case .screenLocked: throw .screenLocked
        case .displayAsleep: throw .displayAsleep
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LoginSession.SecureInput {
    package init(consoleUsers: [[String: Any]], userID: uid_t) {
        let session = consoleUsers.first { user in user[kCGSessionUserIDKey] as? uid_t == userID }
        self.init(frontmostWhenEnabled: (session?["kCGSSessionSecureInputPID"] as? pid_t).flatMap { process in process > 0 ? process : nil })
    }

    fileprivate static func current() -> Self {
        let resources = IORegistryEntryCopyFromPath(kIOMainPortDefault, "IOService:/IOResources" as CFString)
        defer { _ = IOObjectRelease(resources) }
        let users = unsafe IORegistryEntryCreateCFProperty(resources, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [[String: Any]]
        return Self(consoleUsers: users ?? [], userID: getuid())
    }
}
