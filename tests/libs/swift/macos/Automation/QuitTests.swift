internal import Clocks
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Processes
internal import TestSupport
internal import Testing

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

private let ending = InstanceState.exited(termination: .init(exit: .unobserved(nil), report: .pending))
private let ended = InstanceState.exited(termination: .init(exit: .unobserved(nil), report: .completed(nil)))
private let modes: [ApplicationSession.QuitMode] = [.asking, .saving, .discarding, .forcing]

private func running(prompting: Bool = false) -> InstanceState {
    let dialog = InstanceState.Window(owner: 501, number: 7, frame: .zero, layer: 0, onScreen: true, prompting: prompting, presented: true)
    return .running(InstanceState.Activity(status: .responding, active: true, windows: [dialog], usage: nil, statusItems: nil))
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct QuitTests {
    private func settled(_ mode: ApplicationSession.QuitMode, after states: [InstanceState], clock: some Clock<Duration> = HeldClock.stopped) async -> Result<InstanceState?, AutomationError> {
        let (messages, feed) = AsyncStream<ApplicationSession.Message>.makeStream()
        states.forEach { state in feed.yield(.state(state)) }
        return await Result { () async throws(AutomationError) in try await mode.settled(in: messages, until: clock.now.advanced(by: .seconds(30)), clock: clock) }
    }

    @Test(arguments: modes) func waitsPastAnExitForItsReport(mode: ApplicationSession.QuitMode) async {
        let state = await settled(mode, after: [running(), ending, ended])
        expectNoDifference(state, .success(ended))
    }

    @Test func askingReturnsTheLastRunningStateAsSoonAsAPromptArrives() async throws {
        let clock = HeldClock.stopped
        let (messages, feed) = AsyncStream<ApplicationSession.Message>.makeStream()
        let change = InstanceEvent.Change.prompting(container: 7, kind: .prompt, title: nil, text: [], answers: [], default: nil, cancel: nil, close: nil, secure: nil, activation: nil)
        feed.yield(.state(running()))
        feed.yield(.event(InstanceEvent(instance: ProcessInstance(pid: 501, started: 1), sequence: 7, at: .distantPast, change: change)))
        feed.finish()
        let state = try await ApplicationSession.QuitMode.asking.settled(in: messages, until: clock.now.advanced(by: .seconds(30)), clock: clock)
        expectNoDifference(state, running())
    }

    @Test(arguments: modes) func onlyForcingWaitsPastAPromptAndAFailure(mode: ApplicationSession.QuitMode) async {
        let states = await [settled(mode, after: [running(prompting: true), ended]), settled(mode, after: [.failed(failure: .refused), ended])]
        expectNoDifference(states, mode == .forcing ? [.success(ended), .success(ended)] : [.success(running(prompting: true)), .failure(.refused)])
    }

    @Test(arguments: modes) func endsAtItsLimitForAnApplicationThatNeitherExitsNorAsks(mode: ApplicationSession.QuitMode) async {
        let state = await settled(mode, after: [running(), ending], clock: ImmediateClock())
        expectNoDifference(state, .success(nil))
    }
}
