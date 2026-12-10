import CustomDump
import Foundation
import Synchronization
import Testing

@testable import Desktop

// --- [CONSTANTS] -----------------------------------------------------------------------

private let availabilityCases: [(onConsole: Bool, locked: Bool, asleep: Bool, expected: LoginSession.Availability)] = [
    (false, false, false, .notOnConsole),
    (false, true, false, .notOnConsole),
    (false, false, true, .notOnConsole),
    (false, true, true, .notOnConsole),
    (true, true, false, .screenLocked),
    (true, true, true, .screenLocked),
    (true, false, true, .displayAsleep),
    (true, false, false, .available),
]

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct LoginSessionTests {
    @Test(arguments: availabilityCases)
    func availabilityFollowsConsoleLockAndSleepPrecedence(onConsole: Bool, locked: Bool, asleep: Bool, expected: LoginSession.Availability) {
        let session = LoginSession(onConsole: onConsole, locked: locked, asleep: asleep, secureInput: false)
        expectNoDifference(session.availability, expected)
    }

    @Test
    func changesDeduplicatesConsecutiveIdenticalSessionSnapshots() async {
        let samples: [LoginSession] = [
            LoginSession(onConsole: true, locked: false, asleep: false, secureInput: false),
            LoginSession(onConsole: true, locked: false, asleep: false, secureInput: false),
            LoginSession(onConsole: true, locked: true, asleep: false, secureInput: false),
            LoginSession(onConsole: true, locked: true, asleep: false, secureInput: true),
        ]
        let cursor = Mutex(0)
        let (triggers, trigger) = AsyncStream<Void>.makeStream()
        for _ in 0..<(samples.count - 1) {
            trigger.yield()
        }
        trigger.finish()

        let observed = await LoginSession.changes(extraTriggers: triggers) {
            let index = cursor.withLock { value in
                let current = min(value, samples.count - 1)
                value += 1
                return current
            }
            return samples[index]
        }
        .prefix(3)
        .reduce(into: []) { list, session in
            list.append(session)
        }

        expectNoDifference(
            observed,
            [
                samples[0],
                samples[2],
                samples[3],
            ],
        )
    }

    @Test
    func codableRoundTripsLoginSessionSnapshot() throws {
        let session = LoginSession(onConsole: true, locked: false, asleep: true, secureInput: true)
        let data = try JSONEncoder().encode(session)
        let decoded = try JSONDecoder().decode(LoginSession.self, from: data)
        expectNoDifference(decoded, session)
    }
}
