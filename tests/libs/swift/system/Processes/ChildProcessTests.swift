internal import Clocks
internal import CustomDump
internal import Darwin
internal import Errors
internal import Subprocess
internal import TestSupport
internal import Testing

@testable internal import Processes

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1)))
struct ChildProcessTests {
    @Test(arguments: [TerminationStatus.exited(3), .signaled(SIGTERM)])
    func failsWithTheExitStatusAndWholeStandardErrorOfAnUnsuccessfulChild(status: TerminationStatus) async throws {
        let failure = await #expect(throws: DomainError<ProcessReason>.self) {
            try await Configuration.execute(subject: "child", within: .seconds(10), clock: TestClock()) {
                (status, "first\nlast\n \n", ())
            }
        }
        expectNoDifference(failure?.reason, .exit(status, standardError: "first\nlast\n \n"))
    }

    @Test
    func reportsCancellationInPlaceOfTheSignalItsTeardownSent() async {
        let (started, markStarted) = AsyncStream<Void>.makeStream()
        let task = Task { () async -> ProcessReason? in
            do throws(DomainError<ProcessReason>) {
                try await Configuration.execute(subject: "sleep 60", clock: TestClock()) {
                    markStarted.yield()
                    markStarted.finish()
                    try await NeverCompleting.wait()
                    return (.exited(0), "", ())
                }
                return nil
            } catch {
                return error.reason
            }
        }
        _ = await started.first { _ in true }
        task.cancel()
        let reason = await task.value
        expectNoDifference(reason, .cancelled)
    }

    @Test
    func expiresAtTheConfiguredTimeoutAndCancelsTheExecution() async {
        let clock = ImmediateClock<Duration>()
        let (interruptions, interrupted) = AsyncStream<Void>.makeStream()
        let failure = await #expect(throws: DomainError<ProcessReason>.self) {
            try await Configuration.execute(subject: "slow-command", within: .seconds(1), clock: clock) {
                do {
                    try await NeverCompleting.wait()
                } catch {
                    interrupted.yield()
                    throw error
                }
                return (.exited(0), "", ())
            }
        }
        interrupted.finish()
        let cancelledCount = await interruptions.reduce(0) { count, _ in count + 1 }
        expectNoDifference(failure?.reason, .timedOut(.seconds(1)))
        expectNoDifference(clock.now, ImmediateClock<Duration>.Instant(offset: .seconds(1)))
        expectNoDifference(cancelledCount, 1)
    }
}
