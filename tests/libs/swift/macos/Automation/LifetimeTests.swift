internal import AsyncAlgorithms
internal import CasePathsCore
internal import Clocks
internal import Concurrency
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Processes
internal import Subprocess
internal import System
internal import TestSupport
internal import Testing

@testable internal import Automation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InstanceState.Termination.Report {
    fileprivate var found: CrashReport? {
        switch self {
        case .completed(let report): report
        case .pending: nil
        }
    }
}

// --- [FIXTURES] ------------------------------------------------------------------------

private func ended(_ exit: ProcessExit, _ report: InstanceState.Termination.Report = .completed(nil)) -> InstanceState { .exited(termination: .init(exit: exit, report: report)) }

private let lifetimes: [(exit: Result<ProcessExit, Errno>?, states: [InstanceState], elapsed: Duration)] = [
    (.success(.exited(.exited(0), detail: [])), [ended(.exited(.exited(0), detail: []))], .zero),
    (.success(.exited(.signaled(SIGSEGV), detail: [])), [ended(.exited(.signaled(SIGSEGV), detail: []), .pending), ended(.exited(.signaled(SIGSEGV), detail: []))], .milliseconds(1_750)),
    (.success(.statusWithheld(detail: [.memory])), [ended(.statusWithheld(detail: [.memory]), .pending), ended(.statusWithheld(detail: [.memory]))], .milliseconds(1_750)),
    (nil, [ended(.unobserved(nil), .pending), ended(.unobserved(nil))], .milliseconds(2_000)), (.failure(.noSuchProcess), [.failed(failure: .system(.noSuchProcess))], .zero)
]

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct LifetimeTests {
    @Test(arguments: lifetimes) func anExitWaitsForItsReportOnlyWhereItCanHaveOne(exit: Result<ProcessExit, Errno>?, states: [InstanceState], elapsed: Duration) async {
        let clock = ImmediateClock()
        let began = clock.now
        let (exits, noticed) = AsyncStream<Result<ProcessExit, Errno>>.makeStream()
        [exit].compactMap(\.self).forEach { exit in noticed.yield(exit) }
        let terminated = [exit == nil].async
        let seen = await Array(InstanceState.lifetime(exits: exits, terminated: terminated, reportLookup: { nil }, clock: clock))
        expectNoDifference(seen, states)
        expectNoDifference(began.duration(to: clock.now), elapsed)
    }

    @Test(.temporaryFolder) func theReportOfAnEarlierProcessWithTheSameNumberIsNotTaken() async throws {
        let folder = try TemporaryFolder.current.url
        let process = try #require(ProcessInstance(rawValue: "501@1735689600250042"))
        let (staged, report) = (folder.appending(component: "Worker.partial"), folder.appending(component: "Worker.ips"))
        try CrashReportFixture.write(
            to: folder.appending(component: "Earlier.ips"), pid: process.pid, captured: "2025-01-01 00:00:00.2400 +0000", launched: "2025-01-01 00:00:00.1000 +0000", modifiedAt: .testEpoch)
        try CrashReportFixture.write(to: staged, pid: process.pid, captured: "2025-01-01 00:00:01.0000 +0000", launched: "2025-01-01 00:00:00.2500 +0000", modifiedAt: .testEpoch)
        let clock = HeldClock { _ in try FileManager.default.moveItem(at: staged, to: report) }
        let began = clock.now
        let states = InstanceState.lifetime(
            exits: [Result<ProcessExit, Errno>.success(.statusWithheld(detail: []))].async, terminated: AsyncStream<Bool>.makeStream().stream,
            reportLookup: { CrashReport.reports(since: .testEpoch, limit: 1, in: [folder]) { report in report.kind == .crash && report.isWritten(by: process) }.reports.first }, clock: clock)
        let ends = await Array(states).compactMap { state in state[case: \.exited]?.report }
        expectNoDifference(ends.first, .pending)
        expectNoDifference(ends.last?.found?.url.lastPathComponent, "Worker.ips")
        expectNoDifference(began.duration(to: clock.now), .milliseconds(250))
    }

    @Test func everyReaderHearsBothEndsOnceWheneverItJoins() async throws {
        let process = try #require(ProcessInstance(rawValue: "42@1700000000"))
        let exit = ProcessExit.exited(.signaled(SIGSEGV), detail: [])
        let ends = [(41, InstanceState.Termination.Report.pending), (44, .completed(nil))].map { sequence, report in
            InstanceEvent(instance: process, sequence: sequence, at: .testEpoch, change: .exited(termination: .init(exit: exit, report: report)))
        }
        let live = Broadcast<ApplicationSession.Message>()
        let recorded = Recorded<Int>()
        var state = ApplicationSession.ReconciliationState()
        state.recordings[UUID()] = { event in recorded.append(event.sequence) }
        let before = state.messages(on: live, closedWith: nil, replay: [])
        state.publish(ends[0], to: live)
        let between = state.messages(on: live, closedWith: nil, replay: state.exits)
        state.publish(ends[1], to: live)
        live.finish()
        let after = state.messages(on: live, closedWith: ended(exit), replay: [])
        func heard(_ messages: AsyncStream<ApplicationSession.Message>) async -> [Int] { await Array(messages).compactMap { message in message.event?.sequence } }
        let readers = await [heard(before), heard(between), heard(after)]
        expectNoDifference(readers, [[41, 44], [41, 44], [41, 44]])
        expectNoDifference(recorded.elements, [41, 44])
    }
}
