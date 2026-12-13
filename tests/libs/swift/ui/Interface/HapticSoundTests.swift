internal import AppKit
internal import AVFAudio
internal import CasePathsCore
internal import Clocks
internal import Foundation
internal import Interface
internal import Testing
internal import TestingSupport

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite struct HapticSoundTests {
    @MainActor @Test func hapticGateEnforcesCooldownResetAndPolicyWithTestClock() async {
        let clock = TestClock()
        var recorded: [(NSHapticFeedbackManager.FeedbackPattern, NSHapticFeedbackManager.PerformanceTime)] = []
        let gate = HapticGate(clock: clock, minimumInterval: .milliseconds(20)) { pattern, timing in recorded.append((pattern, timing)) }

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

    @MainActor @Test func hapticGateClampsNegativeCooldownToZero() {
        let clock = TestClock()
        var triggerCount = 0
        let gate = HapticGate(clock: clock, minimumInterval: .milliseconds(-10)) { _, _ in triggerCount += 1 }
        let first = gate.trigger()
        let second = gate.trigger()
        let firedTwice = triggerCount == 2
        #expect(first)
        #expect(second)
        #expect(firedTwice)
    }

    @Test func soundSamplesValidatesFiniteNonEmptyPCM() {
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

    @Test func soundPreloadEnforcesDurationBeforeAllocation() async throws {
        let player = SoundEffectPlayer(maximumDuration: .milliseconds(1))
        let fittingSamples = SoundSamples(samples: Array(repeating: Float(0), count: 48), sampleRate: 48_000)
        let oversizedSamples = SoundSamples(samples: Array(repeating: Float(0), count: 49), sampleRate: 48_000)
        let fitting = try #require(fittingSamples)
        let oversized = try #require(oversizedSamples)
        try await player.preload(.pcm(fitting))
        let error = await #expect(throws: InterfaceError.self) { try await player.preload(.pcm(oversized)) }
        let isTooLarge = error?.reason[case: \.soundDuration]?.0 == .pcm(oversized)
        #expect(isTooLarge)
    }

    @Test(.temporaryDirectory) func stoppingPreservesPreloadedSoundsAndCacheEvictsLeastRecentlyUsed() async throws {
        let directory = try #require(TemporaryDirectory.current)
        let sources = try (0..<3).map { index -> SoundSource in
            let url = directory.appending(path: "\(index).caf")
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1))
            buffer.frameLength = 1
            switch unsafe buffer.mutableChannelData(0) {
            case .float(var channel): channel[0] = 0
            case .int16: throw CocoaError(.fileReadUnknown)
            case .int32: throw CocoaError(.fileReadUnknown)
            @unknown default: throw CocoaError(.fileReadUnknown)
            }
            try file.write(from: buffer)
            return .file(url)
        }
        let zeroDuration = SoundEffectPlayer(maximumDuration: .zero)
        let oversizedFile = await #expect(throws: InterfaceError.self) { try await zeroDuration.preload(sources[0]) }
        let isFileTooLarge = oversizedFile?.reason[case: \.soundDuration]?.0 == sources[0]
        #expect(isFileTooLarge)
        let player = SoundEffectPlayer(maximumCacheCount: 2)
        try await player.preload(sources[0])
        try await player.preload(sources[1])
        try await player.preload(sources[0])
        try await player.preload(sources[2])
        try FileManager.default.removeItem(at: directory.appending(path: "0.caf"))
        try FileManager.default.removeItem(at: directory.appending(path: "1.caf"))
        await player.stopAll()
        try await player.preload(sources[0])
        let evicted = await #expect(throws: InterfaceError.self) { try await player.preload(sources[1]) }
        await player.clearCache()
        let cleared = await #expect(throws: InterfaceError.self) { try await player.preload(sources[0]) }
        #expect(evicted?.reason.is(\.soundFile) == true)
        #expect(cleared?.reason.is(\.soundFile) == true)
    }
}
