import AppKit
import Clocks
import Motion
import TestSupport
import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct HapticSoundTests {
    @MainActor
    @Test
    func hapticGateEnforcesCooldownResetAndPolicyWithTestClock() async {
        let clock = makeTestClock()
        var recorded: [(NSHapticFeedbackManager.FeedbackPattern, NSHapticFeedbackManager.PerformanceTime)] = []
        let gate = HapticGate(clock: clock, minimumInterval: .milliseconds(20)) { pattern, timing in
            recorded.append((pattern, timing))
        }

        let firstTriggered = gate.trigger(.alignment, timing: .now, policy: .system)
        let firstCount = recorded.count == 1
        #expect(firstTriggered)
        #expect(firstCount)

        await clock.advance(by: .milliseconds(10))
        let suppressedEarly = !gate.trigger(.generic, timing: .default, policy: .system)
        let countUnchanged = recorded.count == 1
        #expect(suppressedEarly)
        #expect(countUnchanged)

        await clock.advance(by: .milliseconds(10))
        let firedAfterCooldown = gate.trigger(.levelChange, timing: .drawCompleted, policy: .reduced)
        let secondCount = recorded.count == 2
        let recordedPattern = recorded.last?.0 == .levelChange
        let recordedTiming = recorded.last?.1 == .drawCompleted
        #expect(firedAfterCooldown)
        #expect(secondCount)
        #expect(recordedPattern)
        #expect(recordedTiming)

        gate.reset()
        let firedImmediatelyAfterReset = gate.trigger(.generic, timing: .now, policy: .system)
        let thirdCount = recorded.count == 3
        #expect(firedImmediatelyAfterReset)
        #expect(thirdCount)

        await clock.advance(by: .milliseconds(50))
        let blockedWhenDisabled = !gate.trigger(.alignment, timing: .default, policy: .disabled)
        let finalCountUnchanged = recorded.count == 3
        #expect(blockedWhenDisabled)
        #expect(finalCountUnchanged)
    }

    @MainActor
    @Test
    func hapticGateClampsNegativeCooldownToZero() {
        let clock = makeTestClock()
        var triggerCount = 0
        let gate = HapticGate(clock: clock, minimumInterval: .milliseconds(-10)) { _, _ in
            triggerCount += 1
        }
        let first = gate.trigger()
        let second = gate.trigger()
        let firedTwice = triggerCount == 2
        #expect(first)
        #expect(second)
        #expect(firedTwice)
    }

    @Test
    func soundSamplesValidatesFiniteNonEmptyPCM() {
        let rejectsEmpty = SoundSamples(samples: [], sampleRate: 48_000) == nil
        let rejectsZeroRate = SoundSamples(samples: [0.1], sampleRate: 0) == nil
        let rejectsNegativeRate = SoundSamples(samples: [0.1], sampleRate: -44_100) == nil
        let rejectsNaN = SoundSamples(samples: [.nan], sampleRate: 48_000) == nil
        let rejectsInfinity = SoundSamples(samples: [.infinity], sampleRate: 48_000) == nil
        let acceptsValid = SoundSamples(samples: [0.0, 0.25, -0.25], sampleRate: 48_000) != nil
        #expect(rejectsEmpty)
        #expect(rejectsZeroRate)
        #expect(rejectsNegativeRate)
        #expect(rejectsNaN)
        #expect(rejectsInfinity)
        #expect(acceptsValid)
    }
}
