internal import CasePathsCore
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
        let failure = await #expect(throws: ProcessError.self) { try await Configuration.execute(executable: .name("child")) { (status, "first\nlast\n \n", ()) } }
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
                    try await ProcessError.catching(as: { _ in .cancelled }, Task.waitForCancellation)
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
        let (started, ready) = AsyncStream<Void>.makeStream()
        let clock = ScheduledClock { _ in _ = await started.first { _ in true } }
        let (interruptions, interrupted) = AsyncStream<Void>.makeStream()
        let failure = await #expect(throws: ProcessError.self) {
            try await Configuration.execute(executable: .name("slow-command"), within: .seconds(1), clock: clock) { () async throws(ProcessError) in
                ready.yield()
                ready.finish()
                do throws(CancellationError) { try await Task.waitForCancellation() } catch {
                    interrupted.yield()
                    throw ProcessError(.cancelled)
                }
                return (.exited(0), "", ())
            }
        }
        interrupted.finish()
        let cancelledCount = await interruptions.reduce(0) { count, _ in count + 1 }
        expectNoDifference(failure?.reason[case: \.timedOut], .seconds(1))
        expectNoDifference(cancelledCount, 1)
    }
}
