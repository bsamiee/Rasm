internal import Clocks
internal import Processes
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct QuitTests {
    private static let running = InstanceState.running(InstanceState.Activity(status: .responding, active: true, windows: [], usage: nil, statusItems: nil))
    private static let ending = InstanceState.exited(termination: InstanceState.Termination(exit: .unobserved(nil), report: .pending))
    private static let ended = InstanceState.exited(termination: InstanceState.Termination(exit: .unobserved(nil), report: .completed(nil)))
    private static let failed = InstanceState.failed(failure: .refused)

    private func settled(_ mode: ApplicationSession.QuitMode, after states: [InstanceState], clock: some Clock<Duration>) async throws(AutomationError) -> InstanceState? {
        let (messages, feed) = AsyncStream<ApplicationSession.Message>.makeStream()
        states.forEach { state in feed.yield(.state(state)) }
        return try await mode.settled(in: messages, within: .seconds(30), clock: clock)
    }

    @Test(arguments: [(.asking, [running]), (.saving, [running, ending]), (.forcing, [running, failed])] as [(ApplicationSession.QuitMode, [InstanceState])])
    func endsAtItsLimitForAnApplicationThatNeitherExitsNorAsks(mode: ApplicationSession.QuitMode, states: [InstanceState]) async throws {
        #expect(try await settled(mode, after: states, clock: ImmediateClock()) == nil)
    }

    @Test(arguments: [.asking, .saving, .discarding, .forcing] as [ApplicationSession.QuitMode]) func waitsForTheReportOfAnExit(mode: ApplicationSession.QuitMode) async throws {
        #expect(try await settled(mode, after: [Self.running, Self.ending, Self.ended], clock: TestClock()) == Self.ended)
    }

    @Test func endsForcingAtTheExitAloneAndEveryOtherModeAtAFailure() async throws {
        #expect(try await settled(.forcing, after: [Self.failed, Self.ended], clock: TestClock()) == Self.ended)
        await #expect(throws: AutomationError.self) { () async throws in _ = try await settled(.asking, after: [Self.failed, Self.ended], clock: TestClock()) }
    }
}
