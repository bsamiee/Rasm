internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import Desktop

// --- [FIXTURES] ------------------------------------------------------------------------

private let availabilityCases: [(onConsole: Bool, locked: Bool, asleep: Bool, expected: LoginSession.Availability)] = [
    (false, false, false, .notOnConsole), (false, true, false, .notOnConsole), (false, false, true, .notOnConsole), (false, true, true, .notOnConsole), (true, true, false, .screenLocked),
    (true, true, true, .screenLocked), (true, false, true, .displayAsleep), (true, false, false, .available)
]

private let awake = LoginSession(onConsole: true, locked: false, asleep: false)
private let asleep = LoginSession(onConsole: true, locked: false, asleep: true)
private let locked = LoginSession(onConsole: true, locked: true, asleep: false)
private let elsewhere = LoginSession(onConsole: false, locked: false, asleep: false)
private let unreadable = DesktopError.graphics(.onlineDisplays, GraphicsStatus(.cannotComplete))

private let wakes: [(limit: Duration, readings: [Result<LoginSession, DesktopError>], outcome: Result<LoginSession, DesktopError>, log: [String])] = [
    (.zero, [.success(asleep)], .failure(.displayAsleep), []), (.seconds(5), [.success(awake)], .success(awake), []), (.seconds(5), [.success(locked)], .failure(.screenLocked), []),
    (.seconds(5), [.success(asleep), .success(awake)], .success(awake), ["observed"]),
    (.seconds(5), [.success(asleep), .success(asleep), .success(asleep), .success(awake)], .success(awake), ["observed", "activated", "released"]),
    (.seconds(5), [.success(asleep), .success(asleep), .success(locked)], .failure(.screenLocked), ["observed", "activated", "released"]),
    (.seconds(5), [.success(asleep), .success(asleep), .success(elsewhere)], .failure(.notOnConsole), ["observed", "activated", "released"]),
    (.seconds(5), [.success(asleep), .success(asleep), .failure(unreadable)], .failure(unreadable), ["observed", "activated", "released"])
]

private struct Activity: ~Copyable, Sendable {
    let log: Recorded<String>

    init(recordedIn log: Recorded<String>) {
        self.log = log
        log.append("activated")
    }

    deinit { log.append("released") }
}

private func script(_ readings: [Result<LoginSession, DesktopError>]) -> @Sendable () async throws(DesktopError) -> LoginSession {
    let read = Recorded<Void>()
    return { () async throws(DesktopError) in
        read.append(())
        return try readings[min(read.elements.count, readings.count) - 1].get()
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct LoginSessionTests {

    // --- [READINGS]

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

    // --- [OBSERVATION]

    @Test func aScreenSaverEndsWithItsOwnNewsOrWithAnUnlock() async {
        let news = AsyncStream<String> { continuation in
            ["screensaver.didstart", "screensaver.didstart", "screenIsUnlocked", "screensaver.didstop", "screensaver.didstart"].forEach { name in continuation.yield(name) }
            continuation.finish()
        }.map { name in Notification.Name("com.apple.\(name)") }
        let states = await LoginSession.screenSaverChanges(on: news).reduce(into: []) { states, isActive in states.append(isActive) }
        expectNoDifference(states, [true, false, true])
    }

    @Test func onlyAnEqualReadingIsLeftOutOfTheChanges() async {
        let secured = LoginSession(onConsole: true, locked: true, asleep: false, secureInput: .init())
        let readings: [Result<LoginSession, DesktopError>] = [.success(awake), .success(locked), .success(locked), .success(secured), .failure(unreadable), .failure(unreadable), .success(secured)]
        let events = AsyncStream<Void> { continuation in
            readings.dropFirst().forEach { _ in continuation.yield() }
            continuation.finish()
        }
        let changes = LoginSession.changes(on: events, read: script(readings))
        let states = await changes.reduce(into: [Result<LoginSession, DesktopError>]()) { states, session in states.append(session) }
        expectNoDifference(states, [readings[0], readings[1], readings[3], readings[4], readings[5], readings[6]])
    }

    // --- [WAKE]

    @Test(arguments: wakes) func aSleepingDisplayStaysAwakeOnlyWhileItIsAwaited(
        limit: Duration, readings: [Result<LoginSession, DesktopError>], outcome: Result<LoginSession, DesktopError>, log: [String]
    ) async {
        let seen = Recorded<String>()
        let settled = await Result { () async throws(DesktopError) in
            try await LoginSession.require(
                waking: limit, clock: HeldClock.stopped, read: script(readings),
                observe: {
                    seen.append("observed")
                    return AsyncStream<Void> { continuation in
                        readings.forEach { _ in continuation.yield() }
                        continuation.finish()
                    }
                }, activate: { Activity(recordedIn: seen) })
        }
        expectNoDifference(settled, outcome)
        expectNoDifference(seen.elements, log)
    }

    @Test(arguments: [(true, DesktopError.cancelled), (false, .displayAsleep)]) func aWakeNobodyAnswersReleasesTheDisplay(isCancelled: Bool, failure: DesktopError) async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        let (activations, activated) = AsyncStream<Void>.makeStream()
        let events = AsyncStream<Void>.makeStream()
        let seen = Recorded<String>()
        let waking = Task {
            try await LoginSession.require(
                waking: .seconds(5), clock: HeldClock(pause: pause), read: { asleep }, observe: { events.stream },
                activate: {
                    defer { activated.yield() }
                    return Activity(recordedIn: seen)
                })
        }
        let timer = try #require(await pauses.first { _ in true })
        _ = await activations.first { _ in true }
        isCancelled ? waking.cancel() : timer.answer()
        await #expect(throws: failure) { try await waking.value }
        expectNoDifference(seen.elements, ["activated", "released"])
        events.continuation.finish()
    }
}
