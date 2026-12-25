internal import AVFAudio
internal import AppKit
internal import CasePathsCore
internal import Clocks
internal import CustomDump
internal import Foundation
internal import Interface
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct HapticSoundTests {
    @MainActor @Test func hapticGateEnforcesCooldownResetAndPolicyWithTestClock() async {
        let clock = TestClock()
        var recorded: [(NSHapticFeedbackManager.FeedbackPattern, NSHapticFeedbackManager.PerformanceTime)] = []
        let gate = HapticGate(clock: clock, minimumInterval: .milliseconds(20)) { pattern, timing in recorded.append((pattern, timing)) }

        #expect(gate.trigger(.alignment, timing: .now, policy: .system))
        await clock.advance(by: .milliseconds(10))
        #expect(!gate.trigger(.generic, timing: .default, policy: .system))
        await clock.advance(by: .milliseconds(10))
        #expect(gate.trigger(.levelChange, timing: .drawCompleted, policy: .reduced))

        gate.reset()
        #expect(gate.trigger(.generic, timing: .now, policy: .system))
        await clock.advance(by: .milliseconds(50))
        #expect(!gate.trigger(.alignment, timing: .default, policy: .disabled))
        expectNoDifference(recorded.map(\.0), [.alignment, .levelChange, .generic])
        expectNoDifference(recorded.map(\.1), [.now, .drawCompleted, .now])
    }

    @MainActor @Test func hapticGateClampsNegativeCooldownToZero() {
        var triggerCount = 0
        let gate = HapticGate(clock: TestClock(), minimumInterval: .milliseconds(-10)) { _, _ in triggerCount += 1 }
        gate.trigger()
        gate.trigger()
        expectNoDifference(triggerCount, 2)
    }

    @Test func soundSamplesValidatesFiniteNonEmptyPCM() {
        expectNoDifference(SoundSamples(samples: [], sampleRate: 48_000), nil)
        expectNoDifference(SoundSamples(samples: [0.1], sampleRate: 0), nil)
        expectNoDifference(SoundSamples(samples: [0.1], sampleRate: -44_100), nil)
        expectNoDifference(SoundSamples(samples: [.nan], sampleRate: 48_000), nil)
        expectNoDifference(SoundSamples(samples: [.infinity], sampleRate: 48_000), nil)
        #expect(SoundSamples(samples: [0.0, 0.25, -0.25], sampleRate: 48_000) != nil)
    }

    @Test func aSoundOfTheInterfaceIsSilentWhereThePersonTurnedThemOff() async throws {
        let player = SoundEffectPlayer(maximumDuration: .zero, playsInterfaceSounds: { false })
        let click = try SoundSource.pcm(#require(SoundSamples(samples: [0], sampleRate: 48_000)))
        try await player.play(click)
        await #expect(throws: InterfaceError.self) { try await player.play(click, isContent: true) }
    }

    @Test func soundPreloadEnforcesDurationBeforeAllocation() async throws {
        let player = SoundEffectPlayer(maximumDuration: .milliseconds(1))
        let fittingSamples = SoundSamples(samples: Array(repeating: Float(0), count: 48), sampleRate: 48_000)
        let oversizedSamples = SoundSamples(samples: Array(repeating: Float(0), count: 49), sampleRate: 48_000)
        let fitting = try #require(fittingSamples)
        let oversized = try #require(oversizedSamples)
        try await player.preload(.pcm(fitting))
        let error = await #expect(throws: InterfaceError.self) { try await player.preload(.pcm(oversized)) }
        expectNoDifference(error?[case: \.soundDuration]?.0, .pcm(oversized))
    }

    @Test(.temporaryFolder) func stoppingPreservesPreloadedSoundsAndCacheEvictsLeastRecentlyUsed() async throws {
        let directory = try TemporaryFolder.current.url
        let files = (0..<3).map { index in directory.appending(path: "\(index).caf") }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1))
        buffer.frameLength = 1
        switch unsafe buffer.mutableChannelData(0) {
        case .float(var channel): channel[0] = 0
        default: throw CocoaError(.fileReadUnknown)
        }
        try files.forEach { url in try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer) }
        let sources = files.map(SoundSource.file)
        let zeroDuration = SoundEffectPlayer(maximumDuration: .zero)
        let oversizedFile = await #expect(throws: InterfaceError.self) { try await zeroDuration.preload(sources[0]) }
        expectNoDifference(oversizedFile?[case: \.soundDuration]?.0, sources[0])
        let player = SoundEffectPlayer(maximumCacheCount: 2)
        try await player.preload(sources[0])
        try await player.preload(sources[1])
        try await player.preload(sources[0])
        try await player.preload(sources[2])
        try FileManager.default.removeItem(at: files[0])
        try FileManager.default.removeItem(at: files[1])
        await player.stopAll()
        try await player.preload(sources[0])
        let evicted = await #expect(throws: InterfaceError.self) { try await player.preload(sources[1]) }
        await player.clearCache()
        let cleared = await #expect(throws: InterfaceError.self) { try await player.preload(sources[0]) }
        expectNoDifference(evicted?[case: \.soundFile]?.0, files[1])
        expectNoDifference(cleared?[case: \.soundFile]?.0, files[0])
    }
}
