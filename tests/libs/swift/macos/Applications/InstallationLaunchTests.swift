internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Foundation
internal import Processes
internal import TestSupport
internal import Testing

@testable internal import Applications

// --- [FIXTURES] ------------------------------------------------------------------------

private let process = ProcessInstance(pid: 640, started: 1_700_000_000)

private let launches: [(prohibited: Bool, running: Bool, creating: Bool, configured: Bool, outcome: Result<Bool, ApplicationError>)] = [
    (true, true, true, false, .failure(.multipleInstancesProhibited(running: process))), (true, false, true, false, .success(false)), (true, true, false, false, .success(true)),
    (false, true, true, true, .success(false)), (false, true, false, true, .failure(.alreadyRunning))
]

// --- [TESTS] ---------------------------------------------------------------------------

struct InstallationLaunchTests {
    @Test func countsAnApplicationThatIsStillStartingAsRunning() throws {
        let resolve = { (name: String) in name == "Running" ? name : nil }
        let running = try Installation.applications(listed: ["Other", "Ended"], starting: { ["Starting"] }, resolving: resolve)
        expectNoDifference(running, ["Starting"])
        let listed = try Installation.applications(listed: ["Ended", "Running"], starting: { () throws(ApplicationError) in throw .refused }, resolving: resolve)
        expectNoDifference(listed, ["Running"])
        let counted = try Installation.applications(listed: ["Running"], countingStarting: true, starting: { ["Running", "Starting"] }, resolving: resolve)
        expectNoDifference(counted, ["Running", "Starting"])
    }

    @Test func aCancelledLaunchReturnsBeforeItsAnswer() async throws {
        let submitted = Deferred<@Sendable (ProcessInstance?, (any Error)?) -> Void, Never>()
        let launch = Task { try await Installation.opened { answer in submitted.resolve(answer) } }
        let answer = try await submitted.value()
        launch.cancel()
        await #expect(throws: ApplicationError.cancelled) { try await launch.value }
        answer(process, nil)
    }

    @Test func anExpiredLaunchSubmitsNothingAndOneThatExpiresLaterIgnoresItsAnswers() async throws {
        let clock = HeldClock()
        _ = await confirmation(expectedCount: 0) { submitted in
            await #expect(throws: ApplicationError.deadlineExpired) { let _: ProcessInstance = try await Installation.opened(until: clock.now, clock: clock) { _ in submitted() } }
        }
        let submitted = Deferred<@Sendable (ProcessInstance?, (any Error)?) -> Void, Never>()
        await #expect(throws: ApplicationError.launchTimedOut) {
            let _: ProcessInstance = try await Installation.opened(until: clock.now.advanced(by: .seconds(1)), clock: clock) { answer in submitted.resolve(answer) }
        }
        let answer = try await submitted.value()
        answer(process, nil)
        answer(nil, nil)
    }

    @Test(.temporaryFolder) func aMissingFileRefusesALaunchThatAWebAddressAndARepeatedFileDoNot() throws {
        let file = try TemporaryFolder.current.url.appending(component: "draft.txt")
        try Data().write(to: file)
        let web = try #require(URL(string: "https://example.invalid/draft.txt"))
        try Installation.requireReachable([file, file, web])
        let missing = file.appendingPathExtension("missing")
        let native = try #require(throws: CocoaError.self) { try missing.checkResourceIsReachable() }
        let refusal = try #require(throws: ApplicationError.self) { try Installation.requireReachable([file, web, file, missing]) }
        let failure = try #require(refusal[case: \.foundation])
        expectNoDifference(failure.domain, NSCocoaErrorDomain)
        expectNoDifference(failure.code, native.code.rawValue)
        let clock = HeldClock.stopped
        let deadline = clock.now.advanced(by: .seconds(1))
        try Installation.requireReachable([file], by: deadline, clock: clock)
        clock.advance(by: .seconds(1))
        #expect(throws: ApplicationError.deadlineExpired) { try Installation.requireReachable([file], by: deadline, clock: clock) }
    }

    @Test(.temporaryFolder, arguments: launches) func startsNoSecondInstanceOfAnApplicationThatProhibitsIt(
        prohibited: Bool, running: Bool, creating: Bool, configured: Bool, outcome: Result<Bool, ApplicationError>
    ) throws {
        let bundle = try application("Single", ["LSMultipleInstancesProhibited": prohibited], in: TemporaryFolder.current.url)
        let instances = running ? [process] : []
        let reused = Result { () throws(ApplicationError) in try Installation(at: bundle).reusesInstance(of: instances, creating: creating, configured: configured) }
        #expect(reused == outcome)
    }
}
