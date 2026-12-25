internal import AsyncAlgorithms
internal import CasePathsCore
internal import Clocks
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Hosting
internal import Processes
internal import System
internal import TestSupport
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

struct LifetimeTests {
    @Test func emitsWithheldExitAndStopsWhenNoCrashReportArrives() async {
        let clock = ImmediateClock()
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

    @Test(.temporaryFolder) func waitsForTheMatchingCrashReportWhenAPIDWasReused() async throws {
        let (exits, exitSink) = AsyncStream<Result<ProcessExit, Errno>>.makeStream()
        let (terminated, _) = AsyncStream<Bool>.makeStream()
        let directory = try TemporaryFolder.current.url
        let process = try #require(ProcessInstance(rawValue: "501@1735689600250042"))
        let staged = directory.appending(component: "Worker.partial")
        let reportURL = directory.appending(component: "Worker.ips")
        let staleURL = directory.appending(component: "PreviousWorker.ips")
        try CrashReportFixture.write(to: staleURL, pid: process.pid, captured: "2025-01-01 00:00:00.2400 +0000", launched: "2025-01-01 00:00:00.1000 +0000", modifiedAt: .testEpoch)
        try CrashReportFixture.write(to: staged, pid: process.pid, captured: "2025-01-01 00:00:01.0000 +0000", launched: "2025-01-01 00:00:00.2500 +0000", modifiedAt: .testEpoch)
        let clock = HeldClock { _ in try FileManager.default.moveItem(at: staged, to: reportURL) }
        let started = clock.now
        let lifetime = InstanceState.lifetime(
            exits: exits, terminated: terminated,
            reportLookup: { CrashReport.reports(since: .testEpoch, limit: 1, in: [directory]) { report in report.kind == .crash && report.isWritten(by: process) }.reports.first.map(Result.success) },
            clock: clock)
        exitSink.yield(.success(.statusWithheld(detail: [])))
        exitSink.finish()
        let states = await Array(lifetime)
        let ends = states.compactMap { state in state[case: \.exited] }
        expectNoDifference(ends.map(\.exit), [.statusWithheld(detail: []), .statusWithheld(detail: [])])
        expectNoDifference(ends.first?.reportPending, true)
        switch ends.last?.report {
        case .completed(.success(let report)?)?: expectNoDifference(report.url.resolvingSymlinksInPath(), reportURL.resolvingSymlinksInPath())
        default: Issue.record("Expected the newly published crash report")
        }
        expectNoDifference(started.duration(to: clock.now), .milliseconds(250))
    }

    @Test func emitsFailedStateWhenExitWaitFails() async {
        let (exits, exitSink) = AsyncStream<Result<ProcessExit, Errno>>.makeStream()
        let (terminated, _) = AsyncStream<Bool>.makeStream()
        let lifetime = InstanceState.lifetime(exits: exits, terminated: terminated, reportLookup: { nil }, clock: ImmediateClock())
        exitSink.yield(.failure(.noSuchProcess))
        exitSink.finish()
        let states = await Array(lifetime)
        expectNoDifference(states, [.failed(failure: AutomationError(.system(.noSuchProcess)))])
    }

    @Test func fallsBackToUnobservedExitWhenTerminationArrivesBeforeExitCode() async {
        let (exits, _) = AsyncStream<Result<ProcessExit, Errno>>.makeStream()
        let (terminated, termSink) = AsyncStream<Bool>.makeStream()
        let lifetime = InstanceState.lifetime(exits: exits, terminated: terminated, reportLookup: { nil }, clock: ImmediateClock())
        termSink.yield(true)
        termSink.finish()
        let states = await Array(lifetime)
        let ends = states.compactMap { state in state[case: \.exited] }
        expectNoDifference(ends, [.init(exit: .unobserved(nil), report: .pending), .init(exit: .unobserved(nil), report: .completed(nil))])
    }
}
