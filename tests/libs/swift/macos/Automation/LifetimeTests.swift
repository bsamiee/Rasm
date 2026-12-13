internal import AsyncAlgorithms
internal import CasePathsCore
internal import Clocks
internal import CustomDump
internal import Foundation
internal import Hosting
internal import Processes
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing
internal import TestingSupport

@testable internal import Automation

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite struct LifetimeTests {
    @Test func emitsWithheldExitAndStopsWhenNoCrashReportArrives() async {
        let clock = ImmediateClock()
        let started = clock.now
        let (exits, exitSink) = AsyncStream<Result<ProcessExit, Errno>>.makeStream()
        let (terminated, _) = AsyncStream<Bool>.makeStream()
        let lifetime = InstanceState.lifetime(exits: exits, terminated: terminated, reportLookup: { nil }, clock: clock)
        exitSink.yield(.success(.statusWithheld(detail: [.memory])))
        exitSink.finish()
        let states = await Array(lifetime)
        let ends: [ProcessExit?] = states.map { state in state[case: \.exited]?.exit }
        expectNoDifference(ends, [.statusWithheld(detail: [.memory])])
        expectNoDifference(started.duration(to: clock.now), .milliseconds(1_750))
    }

    @Test(.temporaryDirectory) func attachesCrashReportWhenReportAppearsAfterInitialBackoff() async throws {
        let clock = ImmediateClock()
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
        let reports: [Result<CrashReport, HostingError>] = states.compactMap { state in state[case: \.exited]?.report }
        let matched = try #require(reports.first)
        expectNoDifference(try matched.get(), report)
        expectNoDifference(started.duration(to: clock.now), .milliseconds(250))
    }

    @Test func emitsFailedStateWhenExitWaitFails() async {
        let clock = ImmediateClock()
        let (exits, exitSink) = AsyncStream<Result<ProcessExit, Errno>>.makeStream()
        let (terminated, _) = AsyncStream<Bool>.makeStream()
        let lifetime = InstanceState.lifetime(exits: exits, terminated: terminated, reportLookup: { nil }, clock: clock)
        exitSink.yield(.failure(.noSuchProcess))
        exitSink.finish()
        let states = await Array(lifetime)
        expectNoDifference(states, [.failed(failure: AutomationError(.system(.noSuchProcess)))])
    }

    @Test func fallsBackToUnobservedExitWhenTerminationArrivesBeforeExitCode() async {
        let clock = ImmediateClock()
        let (exits, _) = AsyncStream<Result<ProcessExit, Errno>>.makeStream()
        let (terminated, termSink) = AsyncStream<Bool>.makeStream()
        let lifetime = InstanceState.lifetime(exits: exits, terminated: terminated, reportLookup: { nil }, clock: clock)
        termSink.yield(true)
        termSink.finish()
        let states = await Array(lifetime)
        let ends: [ProcessExit?] = states.map { state in state[case: \.exited]?.exit }
        expectNoDifference(ends, [.unobserved(nil)])
    }
}
