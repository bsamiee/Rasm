internal import AppKit
internal import AsyncAlgorithms
internal import Carbon.HIToolbox
internal import Concurrency
internal import CoreGraphics
public import Darwin
internal import Encoding
public import Foundation
internal import Host
internal import IOKit
internal import MacOSSPI
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct LoginSession: Codable, Equatable, Sendable {
    public enum Availability: Equatable, Sendable {
        case available
        case notOnConsole
        case screenLocked
        case displayAsleep

        fileprivate var refusal: DesktopError? {
            switch self {
            case .available: nil
            case .notOnConsole: .notOnConsole
            case .screenLocked: .screenLocked
            case .displayAsleep: .displayAsleep
            }
        }
    }

    @MemberwiseInit(.public) public struct SecureInput: Codable, Equatable, Sendable { @Init(default: nil) public let frontmostWhenEnabled: pid_t? }

    private static let screenSaverStates: [Notification.Name: Bool] = [.screenSaverDidStart: true, .screenSaverDidStop: false, .screenIsUnlocked: false]

    public let onConsole: Bool
    public let reportedScreenLock: Bool?
    public let asleep: Bool
    public let secureInput: SecureInput?

    public init(onConsole: Bool, locked: Bool?, asleep: Bool, secureInput: SecureInput? = nil) {
        (self.onConsole, reportedScreenLock, self.asleep, self.secureInput) = (onConsole, locked, asleep, secureInput)
    }

    public var locked: Bool { reportedScreenLock == true }

    public var availability: Availability {
        switch (onConsole, locked, asleep) {
        case (false, _, _): .notOnConsole
        case (true, true, _): .screenLocked
        case (true, false, true): .displayAsleep
        case (true, false, false): .available
        }
    }

    // --- [READINGS]

    public static var isOnConsole: Bool? { console.property(kCGSessionOnConsoleKey) }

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
        return Self(
            onConsole: console.property(kCGSessionOnConsoleKey) ?? false, locked: console.property(kCGSSessionScreenIsLocked), asleep: asleep, secureInput: secured ? .current(in: console) : nil)
    }

    private static func everyDisplaySleeps() throws(DesktopError) -> Bool {
        let displays = try Display.ids(.online)
        return !displays.isEmpty && displays.allSatisfy(\.isAsleep)
    }

    // --- [OBSERVATION]

    public static func systemEvents() throws(DesktopError) -> some AsyncSequence<Void, Never> & Sendable {
        let hardware = try DisplayObservation.system.hardwareChanges()
        let sessions = try DesktopError.catching(DarwinNotification.deliveries(of: [kCGNotifyGUIConsoleSessionChanged, kCGNotifyGUISessionUserChanged]), as: DesktopError.host)
        let workspace = NSWorkspace.shared.notificationCenter
        let console = merge(workspace.signals(of: NSWorkspace.self, for: .sessionDidBecomeActive), workspace.signals(of: NSWorkspace.self, for: .sessionDidResignActive))
        let screens = merge(workspace.signals(of: NSWorkspace.self, for: .screensDidSleep), workspace.signals(of: NSWorkspace.self, for: .screensDidWake))
        let locks = DistributedNotificationCenter.notifications(named: [.screenIsLocked, .screenIsUnlocked]) { _ in () }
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

    // --- [WAKE]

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
        try settled.availability.refusal?.raise()
        return settled
    }
}

extension LoginSession.SecureInput {
    private enum Match: Comparable, Hashable, Sendable {
        case user
        case audit
        case session
        case sessionAndAudit

        init?(active: (uuid: UUID?, audit: UInt32?), candidate: (uuid: UUID?, audit: UInt32?)) {
            func agreement<ID: Equatable>(_ lhs: ID?, _ rhs: ID?) -> Bool? { lhs.flatMap { lhs in rhs.map { rhs in lhs == rhs } } }
            switch (agreement(active.uuid, candidate.uuid), agreement(active.audit, candidate.audit)) {
            case (true, true): self = .sessionAndAudit
            case (true, nil): self = .session
            case (nil, true): self = .audit
            case (nil, nil) where active.uuid == nil && active.audit == nil: self = .user
            case (false, _), (_, false), (nil, nil): return nil
            }
        }
    }

    package init(consoleUsers: [[String: Any]], userID: uid_t, session: [String: Any] = [:]) {
        let identity = session[kCGSessionUserIDKey] == nil || session.userID == userID ? session.identity : nil
        let process = identity.flatMap { active -> pid_t? in
            let matches = consoleUsers.lazy.filter { $0.userID == userID }.compactMap { user in user.identity.flatMap { Match(active: active, candidate: $0) }.map { ($0, Optional(user)) } }
            let unique = Dictionary(matches) { _, _ in nil }
            let owner = unique.max { lhs, rhs in lhs.key < rhs.key }?.value
            return owner?.property(kCGSSessionSecureInputPID)
        }
        self.init(frontmostWhenEnabled: process.flatMap { $0 > 0 ? $0 : nil })
    }

    fileprivate static func current(in session: [String: Any]) -> Self {
        let userID = getuid()
        let resources = session.userID == userID ? RegistryEntry(path: "\(kIOServicePlane):/\(kIOResourcesClass)") : nil
        return resources.map { Self(consoleUsers: $0[kIOConsoleUsersKey] as? [[String: Any]] ?? [], userID: userID, session: session) } ?? Self()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Dictionary where Key == String, Value == Any {
    fileprivate var userID: uid_t? { property(kCGSessionUserIDKey) }

    fileprivate var identity: (uuid: UUID?, audit: UInt32?)? {
        let uuid = self[kCGSSessionUniqueSessionUUID]
        let identifier = (uuid as? String).flatMap(UUID.init(uuidString:))
        let auditID: UInt32? = property(kCGSSessionAuditIDKey)
        return (uuid == nil || identifier != nil) && (self[kCGSSessionAuditIDKey] == nil || auditID != nil) ? (identifier, auditID) : nil
    }

    fileprivate func property<Property>(_ key: String) -> Property? { self[key].flatMap { value in decodedProperty(value) } }
}
