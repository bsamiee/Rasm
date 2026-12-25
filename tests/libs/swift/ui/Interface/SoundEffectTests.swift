internal import AVFAudio
internal import CasePathsCore
internal import CustomDump
internal import Foundation
internal import Interface
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct SoundEffectTests {
    @Test(arguments: [([], 48_000), ([0.1], 0), ([0.1], -44_100), ([.nan], 48_000), ([.infinity], 48_000), ([0.1], .infinity)] as [([Float], Double)]) func samplesThatCannotPlayAreRefused(
        samples: [Float], rate: Double
    ) { expectNoDifference(SoundSamples(samples: samples, sampleRate: rate), nil) }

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

    // --- [SYNTHESIS]

    @Test(arguments: [SoundSynthesis.rise, .wobble, .click]) func aRecipeStartsAndEndsInSilenceAndStaysWithinItsGain(recipe: SoundSynthesis) throws {
        let clip = try #require(recipe.samples())
        expectNoDifference(clip.samples.first, 0)
        #expect(abs(clip.samples.last ?? 1) < 0.001)
        #expect(clip.samples.allSatisfy { sample in abs(sample) <= Float(recipe.gain) })
        #expect(clip.samples.contains { sample in abs(sample) > 0.02 })
    }

    @Test func aToneTurnsAsOftenAsItsFrequencyStates() throws {
        let clip = try #require(SoundSynthesis(start: 1_000, end: 1_000, duration: .milliseconds(100)).samples())
        let crossings = zip(clip.samples, clip.samples.dropFirst()).filter { first, second in (first < 0) != (second < 0) }
        #expect((198...201).contains(crossings.count))
    }

    @Test func aPartialAboveTheHighestFrequencyOfTheRateIsLeftOut() throws {
        let partials = [SoundSynthesis.Partial(ratio: 1, gain: 1), SoundSynthesis.Partial(ratio: 30, gain: 1)]
        let tone = SoundSynthesis(start: 1_000, end: 1_000, duration: .milliseconds(20), gain: 0.4, partials: partials)
        let halved = SoundSynthesis(start: 1_000, end: 1_000, duration: .milliseconds(20), gain: 0.2)
        let (heard, expected) = try (#require(tone.samples()), #require(halved.samples()))
        #expect(zip(heard.samples, expected.samples).allSatisfy { first, second in abs(first - second) < 1e-6 })
    }

    @Test func aRecipeLongerThanThePlayerAllowsIsRefused() async {
        let recipe = SoundSource.synthesized(SoundSynthesis(start: 440, end: 440, duration: .seconds(3_600)))
        let error = await #expect(throws: InterfaceError.self) { try await SoundEffectPlayer().preload(recipe) }
        expectNoDifference(error?[case: \.soundDuration]?.0, recipe)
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
