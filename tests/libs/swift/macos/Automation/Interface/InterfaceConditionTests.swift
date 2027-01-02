internal import Concurrency
internal import CustomDump
internal import Encoding
internal import System
internal import TestSupport
internal import Testing

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

private actor Slots {
    private(set) var bound = 12

    func bind(_ id: Int) { bound = id }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct InterfaceConditionTests {
    private func waited(
        on slots: Slots, spending spent: Duration = .zero, stopped: AsyncStream<Void> = AsyncStream<Void>.makeStream().stream,
        reading read: @escaping @Sendable (Duration) async throws(AutomationError) -> Bool?
    ) async -> AutomationError? {
        let clock = HeldClock.stopped
        let expires = clock.now.advanced(by: .milliseconds(5))
        clock.advance(by: spent)
        let result = await Result { () async throws(AutomationError) in
            try await InterfaceCondition.wait(
                on: slots, until: expires, clock: clock, timeout: .zero, stopped: stopped,
                requiring: { slots throws(AutomationError) in try AutomationError.require(slots.bound == 12, .notOpen(nearest: nil)) }, reading: read,
                observing: { _, check async throws(AutomationError) in try await check() })
        }
        return result.failure
    }

    @Test func aMatchCountsOnlyWhileItsControlStaysBound() async {
        let (slots, limits) = (Slots(), Recorded<Duration>())
        let matched = await waited(on: slots, spending: .milliseconds(3)) { limit async throws(AutomationError) in
            limits.append(limit)
            return true
        }
        expectNoDifference(matched, nil)
        expectNoDifference(limits.elements, [.milliseconds(2)])
        let withheld = await waited(on: slots) { _ async throws(AutomationError) in nil }
        expectNoDifference(withheld, .secureField)
        let rebound = await waited(on: slots) { _ async throws(AutomationError) in
            await slots.bind(14)
            return true
        }
        expectNoDifference(rebound, .notOpen(nearest: nil))
    }

    @Test func aWaitReadsNothingPastItsLimitAndEndsWithItsSession() async {
        let reads = Recorded<Duration>()
        let late = await waited(on: Slots(), spending: .milliseconds(5)) { limit async throws(AutomationError) in
            reads.append(limit)
            return true
        }
        expectNoDifference(late, .unanswered)
        expectNoDifference(reads.elements, [])
        let (stopped, stop) = AsyncStream<Void>.makeStream()
        stop.finish()
        let ended = await waited(on: Slots(), stopped: stopped) { _ async throws(AutomationError) in
            _ = await Result(catching: Task.waitForCancellation)
            return false
        }
        expectNoDifference(ended, .system(.noSuchProcess))
    }

    @Test func aReplacementCannotUseTheAnswerOfAHeldRead() async {
        let slots = Slots()
        let (started, release) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let answer = Task {
            await waited(on: slots) { _ async throws(AutomationError) in
                started.resolve()
                _ = await release.wait()
                return true
            }
        }
        _ = await started.outcome()
        await slots.bind(14)
        release.resolve()
        let outcome = await answer.value
        expectNoDifference(outcome, .notOpen(nearest: nil))
    }
}
