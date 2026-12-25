internal import CustomDump
internal import Desktop
internal import Foundation
internal import Synchronization
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private let availabilityCases: [(onConsole: Bool, locked: Bool, asleep: Bool, expected: LoginSession.Availability)] = [
    (false, false, false, .notOnConsole), (false, true, false, .notOnConsole), (false, false, true, .notOnConsole), (false, true, true, .notOnConsole), (true, true, false, .screenLocked),
    (true, true, true, .screenLocked), (true, false, true, .displayAsleep), (true, false, false, .available)
]

// --- [TESTS] ---------------------------------------------------------------------------

struct LoginSessionTests {
    @Test(arguments: availabilityCases) func availabilityFollowsConsoleLockAndSleepPrecedence(onConsole: Bool, locked: Bool, asleep: Bool, expected: LoginSession.Availability) {
        let session = LoginSession(onConsole: onConsole, locked: locked, asleep: asleep, secureInput: .init())
        expectNoDifference(session.availability, expected)
    }

    @Test func secureInputNamesTheApplicationInFrontOfThisUsersSessionAlone() {
        let users: [[String: Any]] = [
            ["kCGSSessionUserIDKey": NSNumber(value: 502), "kCGSSessionSecureInputPID": NSNumber(value: 77)],
            ["kCGSSessionUserIDKey": NSNumber(value: 501), "kCGSSessionSecureInputPID": NSNumber(value: 4242)], ["kCGSSessionUserIDKey": NSNumber(value: 503)]
        ]
        let read = [501, 503, 504].map { userID in LoginSession.SecureInput(consoleUsers: users, userID: userID).frontmostWhenEnabled }
        expectNoDifference(read, [4242, nil, nil])
    }

    @Test func aScreenSaverEndsWithItsOwnNewsOrWithAnUnlock() async {
        let news = AsyncStream<String> { continuation in
            ["screensaver.didstart", "screensaver.didstart", "screenIsUnlocked", "screensaver.didstop", "screensaver.didstart"].forEach { name in continuation.yield(name) }
            continuation.finish()
        }.map { name in Notification.Name("com.apple.\(name)") }
        let states = await LoginSession.screenSaverChanges(on: news).reduce(into: []) { states, isActive in states.append(isActive) }
        expectNoDifference(states, [true, false, true])
    }

    @Test func observationEmitsInitialStateAndDistinguishesSecureInputWhileLocked() async {
        let open = LoginSession(onConsole: true, locked: false, asleep: false)
        let locked = LoginSession(onConsole: true, locked: true, asleep: false)
        let secure = LoginSession(onConsole: true, locked: true, asleep: false, secureInput: .init())
        let samples = [open, locked, locked, secure]
        let pending = Mutex(samples[...])
        let events = AsyncStream<Void> { continuation in
            samples.dropFirst().forEach { _ in continuation.yield() }
            continuation.finish()
        }
        let changes = LoginSession.changes(on: events) { pending.withLock { $0.popFirst() ?? open } }
        let states = await changes.reduce(into: [LoginSession]()) { values, session in values.append(session) }
        expectNoDifference(states, [open, locked, secure])
    }
}
