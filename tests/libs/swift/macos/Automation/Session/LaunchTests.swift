internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import CoreServices.AE
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Privacy
internal import Processes
internal import System
internal import TestSupport
internal import Testing

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

private func running(_ status: InstanceState.Activity.Status, prompting: Bool = false) -> InstanceState {
    let dialog = InstanceState.Window(owner: 501, number: 7, frame: .zero, layer: 0, onScreen: false, prompting: prompting, presented: false)
    return .running(InstanceState.Activity(status: status, active: true, windows: [dialog], usage: nil, statusItems: nil))
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct LaunchTests {

    // --- [READINESS]

    @Test func aRefusedRoleReplyLeavesReadinessToTheNextPrompt() async {
        let (launching, prompting) = (running(.launching), running(.launching, prompting: true))
        let refused = await launched(launching, then: [prompting], isAnswered: false)
        expectNoDifference(refused.states, [launching, prompting])
        let answered = await launched(launching, isAnswered: true)
        expectNoDifference(answered.states, [launching])
        let ready = await launched(running(.responding), isAnswered: false)
        expectNoDifference(ready.states, [running(.responding)])
        expectNoDifference([refused.roleReads, answered.roleReads, ready.roleReads], [1, 1, 0])
    }

    @Test func anApplicationThatNeverAnswersEndsItsWaitAtTheLimit() async {
        let silent = await launched(running(.launching), clock: HeldClock(), isAnswered: false)
        expectNoDifference(silent.states, [running(.launching)])
    }

    private func launched(_ initial: InstanceState, then updates: [InstanceState] = [], clock: HeldClock = .stopped, isAnswered: Bool) async -> (states: [InstanceState], roleReads: Int) {
        let (emitted, reads) = (Recorded<LaunchEvent>(), Recorded<Void>())
        let (states, state) = AsyncStream<InstanceState>.makeStream()
        await ApplicationSession.launchState(
            initial: initial, updates: states, until: clock.now.advanced(by: .seconds(1)), clock: clock, emitting: emitted.append,
            readingRole: {
                reads.append(())
                updates.forEach { update in state.yield(update) }
                return isAnswered
            })
        return (emitted.elements.compactMap { event in event[case: \.state] }, reads.elements.count)
    }

    // --- [CONSENT]

    private static let denied = AutomationError.event(.notPermitted(AppleEventStatus(OSStatus(errAEEventNotPermitted))))

    @Test(
        arguments: [
            ([.granted], [], nil), ([.denied], [], Self.denied), ([.restricted], [], Self.denied), ([.unavailable], [], .system(.notSupported)), ([.notDetermined, .granted], [nil, true], nil),
            ([.notDetermined, .denied], [nil, false], Self.denied)
        ] as [([Permission.Status], [Bool?], AutomationError?)]) func consentIsAskedForOnlyWhereItWasNeverDecided(answers: [Permission.Status], consents: [Bool?], failure: AutomationError?) async
    {
        let (prompts, told) = (Recorded<Bool>(), Recorded<Bool?>())
        let result = await Result { () async throws(AutomationError) in
            try await ApplicationSession.requireConsent(
                status: { isPrompting async throws(AutomationError) in
                    prompts.append(isPrompting)
                    return try AutomationError.require(isPrompting ? answers.last : answers.first, or: .absent)
                }, consenting: { granted in told.append(granted) })
        }
        expectNoDifference(prompts.elements, answers.count == 1 ? [false] : [false, true])
        expectNoDifference(told.elements, consents)
        expectNoDifference(result.failure, failure)
    }

    // --- [PUBLICATION]

    @Test(arguments: [true, false]) func aLaunchPastItsLimitEndsOnceWithThatFailureAlone(isFinishing: Bool) async {
        let clock = HeldClock()
        let (events, output) = AsyncStream<LaunchEvent>.makeStream()
        let (_, emit, finish) = LaunchEvent.publication(output, within: .seconds(1), clock: clock)
        [running(.launching), running(.launching), running(.responding)].forEach { state in emit(.state(state: state)) }
        clock.advance(by: .seconds(1))
        let late: () -> Void = isFinishing ? { finish(nil) } : { emit(.state(state: running(.launching))) }
        late()
        finish(.refused)
        let received = await Array(events)
        expectNoDifference(received.compactMap { event in event[case: \.state] }, [running(.launching), running(.responding)])
        expectNoDifference(received.compactMap { event in event[case: \.failed] }, [.pastReplyDeadline(.seconds(1))])
        expectNoDifference(received.count, 3)
    }
}
