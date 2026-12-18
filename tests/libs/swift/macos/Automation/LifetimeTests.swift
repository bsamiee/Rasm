internal import AsyncAlgorithms
internal import CasePathsCore
internal import CustomDump
internal import Foundation
internal import Hosting
internal import Processes
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

@testable internal import Automation

// --- [OPERATIONS] ----------------------------------------------------------------------

struct LifetimeTests {
    @Test func emitsWithheldExitAndStopsWhenNoCrashReportArrives() async {
        let clock = ScheduledClock()
        let started = clock.now
        let (exits, exitSink) = AsyncStream<Result<ProcessExit, Errno>>.makeStream()
        let (terminated, _) = AsyncStream<Bool>.makeStream()
        let lifetime = InstanceState.lifetime(exits: exits, terminated: terminated, reportLookup: { nil }, clock: clock)
        exitSink.yield(.success(.statusWithheld(detail: [.memory])))
        exitSink.finish()
        let states = await Array(lifetime)
        let ends = states.compactMap { state in state[case: \.exited] }
        expectNoDifference(ends, [.init(exit: .statusWithheld(detail: [.memory]), report: .pending), .init(exit: .statusWithheld(detail: [.memory]), report: .completed(nil))])
        expectNoDifference(started.duration(to: clock.now), .milliseconds(1_750))
    }

    @Test(.temporaryDirectory) func attachesCrashReportWhenReportAppearsAfterInitialBackoff() async throws {
        let clock = ScheduledClock()
        let started = clock.now
        let (exits, exitSink) = AsyncStream<Result<ProcessExit, Errno>>.makeStream()
        let (terminated, _) = AsyncStream<Bool>.makeStream()
        let polls = Mutex(0)
        let directory = try #require(TemporaryDirectory.current)
        let reportURL = directory.appending(component: "crash.ips")
        try CrashReportFixture(pid: 501, executable: "/Applications/Worker.app/Contents/MacOS/Worker").write(to: reportURL)
        let report: CrashReport = try #require(try CrashReport(reportURL))
        let lifetime = InstanceState.lifetime(
            exits: exits, terminated: terminated,
            reportLookup: {
                let attempt = polls.withLock { count -> Int in
                    count += 1
                    return count
                }
                return attempt >= 2 ? .success(report) : nil
            }, clock: clock)
        exitSink.yield(.success(.statusWithheld(detail: [])))
        exitSink.finish()
        let states = await Array(lifetime)
        let ends = states.compactMap { state in state[case: \.exited] }
        expectNoDifference(ends, [.init(exit: .statusWithheld(detail: []), report: .pending), .init(exit: .statusWithheld(detail: []), report: .completed(.success(report)))])
        expectNoDifference(started.duration(to: clock.now), .milliseconds(250))
    }

    @Test func emitsFailedStateWhenExitWaitFails() async {
        let (exits, exitSink) = AsyncStream<Result<ProcessExit, Errno>>.makeStream()
        let (terminated, _) = AsyncStream<Bool>.makeStream()
        let lifetime = InstanceState.lifetime(exits: exits, terminated: terminated, reportLookup: { nil }, clock: ScheduledClock())
        exitSink.yield(.failure(.noSuchProcess))
        exitSink.finish()
        let states = await Array(lifetime)
        expectNoDifference(states, [.failed(failure: AutomationError(.system(.noSuchProcess)))])
    }

    @Test func fallsBackToUnobservedExitWhenTerminationArrivesBeforeExitCode() async {
        let (exits, _) = AsyncStream<Result<ProcessExit, Errno>>.makeStream()
        let (terminated, termSink) = AsyncStream<Bool>.makeStream()
        let lifetime = InstanceState.lifetime(exits: exits, terminated: terminated, reportLookup: { nil }, clock: ScheduledClock())
        termSink.yield(true)
        termSink.finish()
        let states = await Array(lifetime)
        let ends = states.compactMap { state in state[case: \.exited] }
        expectNoDifference(ends, [.init(exit: .unobserved(nil), report: .pending), .init(exit: .unobserved(nil), report: .completed(nil))])
    }
}
