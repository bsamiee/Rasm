internal import AppKit
internal import AsyncAlgorithms
internal import Carbon.HIToolbox
internal import Concurrency
internal import CoreFoundation
internal import CoreGraphics
public import Darwin
internal import Encoding
public import Foundation
internal import Host
internal import IOKit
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

    private static let unlocked = Notification.Name("com.apple.screenIsUnlocked")
    private static let screenSaverStates: [Notification.Name: Bool] = [.init("com.apple.screensaver.didstart"): true, .init("com.apple.screensaver.didstop"): false, unlocked: false]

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

    // --- [READINGS] --------------------------------------------------------------------

    public static var isOnConsole: Bool? { console.flag(kCGSessionOnConsoleKey) }

    private static var console: [String: Any] { CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:] }

    public static func currentAvailability() throws(DesktopError) -> Availability {
        switch reading(asleep: false).availability {
        case .available: try everyDisplaySleeps() ? .displayAsleep : .available
        case let decided: decided
        }
    }

    @concurrent public static func current() async throws(DesktopError) -> Self {
        let asleep = try everyDisplaySleeps()
        let secured = await MainActor.run { IsSecureEventInputEnabled() }
        return reading(asleep: asleep, secured: secured)
    }

    private static func reading(asleep: Bool, secured: Bool = false) -> Self {
        let console = console
        return Self(onConsole: console.flag(kCGSessionOnConsoleKey) == true, locked: console.flag("CGSSessionScreenIsLocked"), asleep: asleep, secureInput: secured ? .current(in: console) : nil)
    }

    private static func everyDisplaySleeps() throws(DesktopError) -> Bool {
        let displays = try Display.ids(.online)
        return !displays.isEmpty && displays.allSatisfy(\.isAsleep)
    }

    // --- [OBSERVATION] -----------------------------------------------------------------

    public static func systemEvents() throws(DesktopError) -> some AsyncSequence<Void, Never> & Sendable {
        let hardware = try DisplayObservation.system.hardwareChanges()
        let sessions = try DesktopError.catching(DarwinNotification.deliveries(of: [kCGNotifyGUIConsoleSessionChanged, kCGNotifyGUISessionUserChanged]), as: DesktopError.host)
        let workspace = NSWorkspace.shared.notificationCenter
        let console = merge(workspace.signals(of: NSWorkspace.self, for: .sessionDidBecomeActive), workspace.signals(of: NSWorkspace.self, for: .sessionDidResignActive))
        let screens = merge(workspace.signals(of: NSWorkspace.self, for: .screensDidSleep), workspace.signals(of: NSWorkspace.self, for: .screensDidWake))
        let locks = DistributedNotificationCenter.notifications(named: [.init("com.apple.screenIsLocked"), unlocked]) { _ in () }
        return merge(console, screens, merge(hardware, locks, sessions))
    }

    public static func changes(read: @escaping @Sendable () async throws(DesktopError) -> Self = current) throws(DesktopError) -> some AsyncSequence<Result<Self, DesktopError>, Never> & Sendable {
        changes(on: try systemEvents(), read: read)
    }

    public static func changes(
        on triggers: some AsyncSequence<Void, Never> & Sendable, read: @escaping @Sendable () async throws(DesktopError) -> Self = current
    ) -> some AsyncSequence<Result<Self, DesktopError>, Never> & Sendable {
        triggers.compactReadings({ await Result(catching: read) }, removingDuplicates: { previous, next in previous == next && previous.failure == nil })
    }

    public static func screenSaverChanges() -> some AsyncSequence<Bool, Never> & Sendable {
        screenSaverChanges(on: DistributedNotificationCenter.notifications(named: Set(screenSaverStates.keys), bufferingPolicy: .unbounded, \.name))
    }

    public static func screenSaverChanges(on names: some AsyncSequence<Notification.Name, Never> & Sendable) -> some AsyncSequence<Bool, Never> & Sendable {
        names.compactMap { name in screenSaverStates[name] }.removeDuplicates()
    }

    // --- [WAKE] ------------------------------------------------------------------------

    @discardableResult public static func require(waking limit: Duration = .seconds(5), clock: some Clock<Duration> = SuspendingClock()) async throws(DesktopError) -> Self {
        try await require(
            waking: limit, clock: clock, read: current, availability: currentAvailability, observe: { () throws(DesktopError) in try systemEvents() },
            activate: { () throws(DesktopError) in try DesktopError.catching(UserActivity(reason: String(reflecting: Self.self)), as: DesktopError.host) })
    }

    static func require<Events: AsyncSequence<Void, Never> & Sendable, Activity: ~Copyable & Sendable>(
        waking limit: Duration, clock: some Clock<Duration>, read: @escaping @Sendable () async throws(DesktopError) -> Self, availability: (@Sendable () throws(DesktopError) -> Availability)? = nil,
        observe: @escaping @Sendable () throws(DesktopError) -> Events, activate: @escaping @Sendable () throws(DesktopError) -> Activity
    ) async throws(DesktopError) -> Self {
        try DesktopError.checkCancellation()
        let outcome = await Result { () async throws(DesktopError) -> Self in
            let session = try await read()
            try DesktopError.checkCancellation()
            switch session.availability {
            case .displayAsleep where limit > .zero:
                let deadline = clock.now.advanced(by: limit)
                return try await Task.withDeadline(at: deadline, clock: clock, or: .displayAsleep) { () async throws(DesktopError) -> Self in
                    try DesktopError.checkCancellation()
                    let events = try observe()
                    try DesktopError.checkCancellation()
                    let opening = try await read()
                    switch opening.availability {
                    case .available, .notOnConsole, .screenLocked: return opening
                    case .displayAsleep:
                        try DesktopError.checkCancellation()
                        try DesktopError.require(clock.now < deadline, .displayAsleep)
                        let activity = try activate()
                        defer { extendLifetime(activity) }
                        let updates = changes(on: events) { () async throws(DesktopError) in
                            try DesktopError.checkCancellation()
                            return try await availability?() == .displayAsleep ? opening : read()
                        }
                        return try await updates.first { reading in reading.success?.availability != .displayAsleep }?.get() ?? opening
                    }
                }
            case .available, .notOnConsole, .screenLocked, .displayAsleep: return session
            }
        }
        try DesktopError.checkCancellation()
        let settled = try outcome.get()
        return switch settled.availability {
        case .available: settled
        case .notOnConsole: throw .notOnConsole
        case .screenLocked: throw .screenLocked
        case .displayAsleep: throw .displayAsleep
        }
    }
}

extension LoginSession.SecureInput {
    private enum Match: Comparable, Hashable, Sendable {
        case user
        case audit
        case session
        case sessionAndAudit

        init?(active: (uuid: UUID?, audit: UInt32?), candidate: (uuid: UUID?, audit: UInt32?)) {
            switch (active.uuid, candidate.uuid, active.audit, candidate.audit) {
            case (let a?, let b?, _, _) where a != b: return nil
            case (_, _, let a?, let b?) where a != b: return nil
            case (_?, _?, _?, _?): self = .sessionAndAudit
            case (_?, _?, _, _): self = .session
            case (_, _, _?, _?): self = .audit
            case (nil, _, nil, _): self = .user
            default: return nil
            }
        }
    }

    package init(consoleUsers: [[String: Any]], userID: uid_t, session: [String: Any] = [:]) {
        let identity = session[kCGSessionUserIDKey] == nil || session.userID == userID ? session.identity : nil
        let process = identity.flatMap { active -> pid_t? in
            let matches = consoleUsers.lazy.filter { $0.userID == userID }.compactMap { user in user.identity.flatMap { Match(active: active, candidate: $0) }.map { ($0, Optional(user)) } }
            let unique = Dictionary(matches) { _, _ in nil }
            let owner = unique.max { lhs, rhs in lhs.key < rhs.key }?.value
            return owner?.number("kCGSSessionSecureInputPID").flatMap(pid_t.init(exactly:))
        }
        self.init(frontmostWhenEnabled: process.flatMap { $0 > 0 ? $0 : nil })
    }

    fileprivate static func current(in session: [String: Any]) -> Self {
        let userID = getuid()
        let resources = session.userID == userID ? IORegistryEntryCopyFromPath(kIOMainPortDefault, "\(kIOServicePlane):/\(kIOResourcesClass)" as CFString) : IO_OBJECT_NULL
        switch resources {
        case IO_OBJECT_NULL: return Self()
        default:
            defer { _ = IOObjectRelease(resources) }
            let users = unsafe IORegistryEntryCreateCFProperty(resources, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [[String: Any]]
            return Self(consoleUsers: users ?? [], userID: userID, session: session)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Dictionary where Key == String, Value == Any {
    fileprivate var userID: uid_t? { number(kCGSessionUserIDKey).flatMap(uid_t.init(exactly:)) }

    fileprivate var identity: (uuid: UUID?, audit: UInt32?)? {
        let uuid = self["CGSSessionUniqueSessionUUID"]
        let audit = "kCGSSessionAuditIDKey"
        let identifier = (uuid as? String).flatMap(UUID.init(uuidString:))
        let auditID = number(audit).flatMap(UInt32.init(exactly:))
        return (uuid == nil || identifier != nil) && (self[audit] == nil || auditID != nil) ? (identifier, auditID) : nil
    }

    fileprivate func flag(_ key: String) -> Bool? { (self[key] as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil } }
    fileprivate func number(_ key: String) -> NSNumber? { (self[key] as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0 } }
}
