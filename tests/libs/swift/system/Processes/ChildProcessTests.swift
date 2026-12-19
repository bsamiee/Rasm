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

    @Test(arguments: [nil, Duration.seconds(1)]) func reportsCancellationInPlaceOfTheSignalItsTeardownSent(timeout: Duration?) async throws {
        let (started, markStarted) = AsyncStream<Void>.makeStream()
        let clock = ScheduledClock { _ in try await Task.waitForCancellation() }
        let start = clock.now
        let outcome = await withTaskGroup(of: Result<Void, ProcessError>.self) { group in
            group.addTask {
                await Result { () async throws(ProcessError) in
                    try await Configuration.execute(executable: .name("sleep"), within: timeout, clock: clock) { () async throws(ProcessError) in
                        markStarted.yield()
                        markStarted.finish()
                        _ = await Result(catching: Task.waitForCancellation)
                        return (.signaled(SIGTERM), "", ())
                    }
                }
            }
            _ = await started.first { _ in true }
            group.cancelAll()
            return await group.next(isolation: #isolation)
        }
        let failure: ProcessError? =
            switch outcome {
            case .failure(let failure)?: failure
            case .success?, nil: nil
            }
        #expect(try #require(failure).reason.is(\.cancelled))
        #expect(clock.now == start)
    }

    @Test func expiresAtTheConfiguredTimeoutAndCancelsTheExecution() async {
        let (started, ready) = AsyncStream<Void>.makeStream()
        let clock = ScheduledClock { _ in _ = await started.first { _ in true } }
        let (interruptions, interrupted) = AsyncStream<Void>.makeStream()
        let failure = await #expect(throws: ProcessError.self) {
            try await Configuration.execute(executable: .name("slow-command"), within: .seconds(1), clock: clock) { () async throws(ProcessError) -> (TerminationStatus, String, Void) in
                ready.yield()
                ready.finish()
                do throws(CancellationError) { try await Task.waitForCancellation() } catch {
                    interrupted.yield()
                    throw ProcessError(.cancelled)
                }
            }
        }
        interrupted.finish()
        let cancelledCount = await interruptions.reduce(0) { count, _ in count + 1 }
        expectNoDifference(failure?.reason[case: \.timedOut], .seconds(1))
        expectNoDifference(cancelledCount, 1)
    }
}
