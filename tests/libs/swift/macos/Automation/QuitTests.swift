internal import AsyncAlgorithms
internal import Clocks
internal import CustomDump
internal import Foundation
internal import Processes
internal import TestSupport
internal import Testing

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

private let active = running(.responding, presented: true)
private let prompting = running(.responding, prompting: true, presented: true)
private let ending = ended(.unobserved(nil), .pending)
private let reported = ended(.unobserved(nil))
private let modes: [ApplicationSession.QuitMode] = [.asking, .saving, .discarding, .forcing]

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct QuitTests {
    private func settled(_ mode: ApplicationSession.QuitMode, after states: [InstanceState], clock: some Clock<Duration> = HeldClock.stopped) async -> Result<InstanceState?, AutomationError> {
        let (messages, feed) = AsyncStream<ApplicationSession.Message>.makeStream()
        states.forEach { state in feed.yield(.state(state)) }
        return await Result { () async throws(AutomationError) in try await mode.settled(in: messages, until: clock.now.advanced(by: .seconds(30)), clock: clock) }
    }

    @Test(arguments: modes) func waitsPastAnExitForItsReport(mode: ApplicationSession.QuitMode) async {
        let state = await settled(mode, after: [active, ending, reported])
        expectNoDifference(state, .success(reported))
    }

    @Test func askingReturnsTheLastRunningStateAsSoonAsAPromptArrives() async throws {
        let clock = HeldClock.stopped
        let prompt = InstanceEvent(instance: ProcessInstance(pid: 501, started: 1), sequence: 7, at: .distantPast, change: .prompt(7))
        let messages: [ApplicationSession.Message] = [.state(active), .event(prompt)]
        let state = try await ApplicationSession.QuitMode.asking.settled(in: messages.async, until: clock.now.advanced(by: .seconds(30)), clock: clock)
        expectNoDifference(state, active)
    }

    @Test(arguments: modes) func onlyForcingWaitsPastAPromptAndAFailure(mode: ApplicationSession.QuitMode) async {
        let states = await [settled(mode, after: [prompting, reported]), settled(mode, after: [.failed(failure: .refused), reported])]
        expectNoDifference(states, mode == .forcing ? [.success(reported), .success(reported)] : [.success(prompting), .failure(.refused)])
    }

    @Test(arguments: modes) func endsAtItsLimitForAnApplicationThatNeitherExitsNorAsks(mode: ApplicationSession.QuitMode) async {
        let state = await settled(mode, after: [active, ending], clock: ImmediateClock())
        expectNoDifference(state, .success(nil))
    }
}
