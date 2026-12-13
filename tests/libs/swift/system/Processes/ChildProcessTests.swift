internal import CasePathsCore
internal import Clocks
internal import CustomDump
internal import Darwin
internal import Encoding
internal import Subprocess
internal import TestSupport
internal import Testing

@testable internal import Processes

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ChildProcessTests {
    @Test(arguments: [TerminationStatus.exited(3), .signaled(SIGTERM)]) func failsWithTheExitStatusAndWholeStandardErrorOfAnUnsuccessfulChild(status: TerminationStatus) async throws {
        let failure = await #expect(throws: ProcessError.self) {
            try await Configuration.execute(executable: .name("child"), within: .seconds(10), clock: TestClock()) { (status, "first\nlast\n \n", ()) }
        }
        let exit = try #require(failure?.reason[case: \.exit])
        expectNoDifference(exit.0, .name("child"))
        expectNoDifference(exit.1, status)
        expectNoDifference(exit.standardError, "first\nlast\n \n")
    }

    @Test func reportsCancellationInPlaceOfTheSignalItsTeardownSent() async {
        let (started, markStarted) = AsyncStream<Void>.makeStream()
        let task = Task { () async -> Bool? in
            do throws(ProcessError) {
                try await Configuration.execute(executable: .name("sleep")) { () async throws(ProcessError) in
                    markStarted.yield()
                    markStarted.finish()
                    try await ProcessError.catching(as: { _ in .cancelled }) { () async throws(CancellationError) in try await NeverCompleting.wait() }
                    return (.exited(0), "", ())
                }
                return nil
            } catch { return error.reason.is(\.cancelled) }
        }
        _ = await started.first { _ in true }
        task.cancel()
        let cancelled = await task.value
        expectNoDifference(cancelled, true)
    }

    @Test func expiresAtTheConfiguredTimeoutAndCancelsTheExecution() async {
        let clock = ImmediateClock<Duration>()
        let (interruptions, interrupted) = AsyncStream<Void>.makeStream()
        let failure = await #expect(throws: ProcessError.self) {
            try await Configuration.execute(executable: .name("slow-command"), within: .seconds(1), clock: clock) { () async throws(ProcessError) in
                do throws(CancellationError) { try await NeverCompleting.wait() } catch {
                    interrupted.yield()
                    throw ProcessError(.cancelled)
                }
                return (.exited(0), "", ())
            }
        }
        interrupted.finish()
        let cancelledCount = await interruptions.reduce(0) { count, _ in count + 1 }
        expectNoDifference(failure?.reason[case: \.timedOut], .seconds(1))
        expectNoDifference(clock.now, ImmediateClock<Duration>.Instant(offset: .seconds(1)))
        expectNoDifference(cancelledCount, 1)
    }
}
