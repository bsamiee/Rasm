internal import CustomDump
internal import Desktop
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
        let session = LoginSession(onConsole: onConsole, locked: locked, asleep: asleep, secureInput: true)
        expectNoDifference(session.availability, expected)
    }

    @Test func observationEmitsInitialStateAndDistinguishesSecureInputWhileLocked() async {
        let open = LoginSession(onConsole: true, locked: false, asleep: false, secureInput: false)
        let locked = LoginSession(onConsole: true, locked: true, asleep: false, secureInput: false)
        let secure = LoginSession(onConsole: true, locked: true, asleep: false, secureInput: true)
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
