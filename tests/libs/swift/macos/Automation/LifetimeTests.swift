internal import AsyncAlgorithms
internal import CasePathsCore
internal import Clocks
internal import CustomDump
internal import Diagnostics
internal import Errors
internal import Foundation
internal import Processes
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

@testable internal import Automation

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct LifetimeTests {
    @Test
    func emitsWithheldExitAndStopsWhenNoCrashReportArrives() async {
        let clock = TestClock()
        let (exits, exitSink) = AsyncStream<Result<ProcessExit, Errno>>.makeStream()
        let (terminated, _) = AsyncStream<Bool>.makeStream()
        let lifetime = InstanceState.lifetime(
            exits: exits,
            terminated: terminated,
            subject: "worker",
            reportLookup: { nil },
            clock: clock,
        )
        let collected = Task {
            await Array(lifetime)
        }
        exitSink.yield(.success(.statusWithheld(detail: [.memory])))
        exitSink.finish()
        await clock.advance(by: .seconds(5))
        let states = await collected.value
        let ends: [ProcessExit?] = states.map { state in state[case: \.exited]?.exit }
        expectNoDifference(ends, [.statusWithheld(detail: [.memory]), .statusWithheld(detail: [.memory])])
    }

    @Test
    func attachesCrashReportWhenReportAppearsAfterInitialBackoff() async throws {
        let clock = TestClock()
        let (exits, exitSink) = AsyncStream<Result<ProcessExit, Errno>>.makeStream()
        let (terminated, _) = AsyncStream<Bool>.makeStream()
        let polls = Mutex(0)
        try await withTemporaryDirectory { directory in
            let reportURL = directory.appending(component: "crash.ips")
            let body = #"{"pid":501,"captureTime":"2026-11-30 16:55:31.5000 -0600","procPath":"/Applications/Worker.app/Contents/MacOS/Worker"}"#
            let written = #"{"bug_type":"309"}"# + "\n" + body
            try Data(written.utf8).write(to: reportURL)
            let report: CrashReport = try #require(try CrashReport(reportURL))
            let lifetime = InstanceState.lifetime(
                exits: exits,
                terminated: terminated,
                subject: "worker",
                reportLookup: {
                    let attempt = polls.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    return attempt >= 2 ? .success(report) : nil
                },
                clock: clock,
            )
            let collected = Task {
                await Array(lifetime)
            }
            exitSink.yield(.success(.statusWithheld(detail: [])))
            exitSink.finish()
            await clock.advance(by: .milliseconds(300))
            let states = await collected.value
            let reports: [Result<CrashReport, DomainError<DiagnosticReason>>] = states.compactMap { state in state[case: \.exited]?.report }
            let matched = try #require(reports.first)
            expectNoDifference(try matched.get(), report)
        }
    }

    @Test
    func emitsFailedStateWhenExitWaitFails() async {
        let clock = TestClock()
        let (exits, exitSink) = AsyncStream<Result<ProcessExit, Errno>>.makeStream()
        let (terminated, _) = AsyncStream<Bool>.makeStream()
        let lifetime = InstanceState.lifetime(
            exits: exits,
            terminated: terminated,
            subject: "worker",
            reportLookup: { nil },
            clock: clock,
        )
        let collected = Task {
            await Array(lifetime)
        }
        exitSink.yield(.failure(.noSuchProcess))
        exitSink.finish()
        let states = await collected.value
        expectNoDifference(states, [.failed(failure: DomainError<AutomationReason>(subject: "worker", reason: .system(.noSuchProcess)))])
    }

    @Test
    func fallsBackToUnobservedExitWhenTerminationArrivesBeforeExitCode() async {
        let clock = TestClock()
        let (exits, _) = AsyncStream<Result<ProcessExit, Errno>>.makeStream()
        let (terminated, termSink) = AsyncStream<Bool>.makeStream()
        let lifetime = InstanceState.lifetime(
            exits: exits,
            terminated: terminated,
            subject: "worker",
            reportLookup: { nil },
            clock: clock,
        )
        let collected = Task {
            await Array(lifetime)
        }
        termSink.yield(true)
        termSink.finish()
        await clock.advance(by: .seconds(5))
        let states = await collected.value
        let ends: [ProcessExit?] = states.map { state in state[case: \.exited]?.exit }
        expectNoDifference(ends, [.unobserved(nil), .unobserved(nil)])
    }
}
