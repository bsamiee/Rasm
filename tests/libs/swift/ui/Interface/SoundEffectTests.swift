internal import AVFAudio
internal import Algorithms
internal import CasePathsCore
internal import CustomDump
internal import Foundation
internal import Interface
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private func recording(_ name: String, frames: AVAudioFrameCount = 1) throws -> URL {
    let url = try TemporaryFolder.current.url.appending(path: "\(name).caf")
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    buffer.frameLength = frames
    try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    return url
}

// --- [TESTS] ---------------------------------------------------------------------------

struct SoundEffectTests {

    // --- [PLAYBACK]

    @Test(arguments: [([], 48_000), ([0.1], 0), ([0.1], -44_100), ([.nan], 48_000), ([.infinity], 48_000), ([0.1], .infinity)] as [([Float], Double)]) func samplesThatCannotPlayAreRefused(
        samples: [Float], rate: Double
    ) { expectNoDifference(SoundSamples(samples: samples, sampleRate: rate), nil) }

    @Test func aSoundOfTheInterfaceIsSilentWhereThePersonTurnedThemOff() async throws {
        let player = SoundEffectPlayer(maximumDuration: .zero, playsInterfaceSounds: { false })
        let click = try SoundSource.pcm(#require(SoundSamples(samples: [0], sampleRate: 48_000)))
        try await player.play(click)
        let refused = await #expect(throws: InterfaceError.self) { try await player.play(click, isContent: true) }
        expectNoDifference(refused?[case: \.soundDuration]?.0, click)
    }

    @Test(.temporaryFolder) func aSoundLongerThanThePlayerAllowsIsRefused() async throws {
        let player = SoundEffectPlayer(maximumDuration: .milliseconds(1))
        let clips = try [48, 49].map { frames in try SoundSource.pcm(#require(SoundSamples(samples: Array(repeating: 0, count: frames), sampleRate: 48_000))) }
        let files = try [recording("fitting", frames: 48), recording("long", frames: 49)].map(SoundSource.file)
        try await player.preload(clips[0])
        try await player.preload(files[0])
        let clip = await #expect(throws: InterfaceError.self) { try await player.preload(clips[1]) }
        let file = await #expect(throws: InterfaceError.self) { try await player.preload(files[1]) }
        expectNoDifference([clip, file].map { error in error?[case: \.soundDuration]?.0 }, [clips[1], files[1]])
    }

    // --- [CACHE]

    @Test(.temporaryFolder) func aPreloadedSoundOutlivesItsFileUntilTheCacheIsCleared() async throws {
        let url = try recording("click")
        let player = SoundEffectPlayer()
        try await player.preload(.file(url))
        try FileManager.default.removeItem(at: url)
        await player.stopAll()
        try await player.preload(.file(url))
        await player.clearCache()
        let error = await #expect(throws: InterfaceError.self) { try await player.preload(.file(url)) }
        expectNoDifference(error?[case: \.soundFile]?.0, url)
    }

    @Test(.temporaryFolder, arguments: [(0, false), (1, false), (2, true)]) func aPlayerKeepsAsManySoundsAsItIsAllowed(count: Int, isKept: Bool) async throws {
        let (first, second) = try (recording("first"), recording("second"))
        let player = SoundEffectPlayer(maximumCacheCount: count)
        try await player.preload(.file(first))
        try await player.preload(.file(second))
        try FileManager.default.removeItem(at: first)
        do throws(InterfaceError) {
            try await player.preload(.file(first))
            #expect(isKept)
        } catch {
            #expect(!isKept)
            expectNoDifference(error[case: \.soundFile]?.0, first)
        }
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
        let crossings = clip.samples.adjacentPairs().count { first, second in (first < 0) != (second < 0) }
        #expect((198...201).contains(crossings))
    }

    @Test(arguments: [30, -30, 24] as [Double]) func aPartialAtOrAboveTheHighestFrequencyOfTheRateIsLeftOut(ratio: Double) throws {
        let partials = [SoundSynthesis.Partial(ratio: 1, gain: 1), SoundSynthesis.Partial(ratio: ratio, gain: 1)]
        let tone = SoundSynthesis(start: 1_000, end: 1_000, duration: .milliseconds(20), gain: 0.4, partials: partials)
        let halved = SoundSynthesis(start: 1_000, end: 1_000, duration: .milliseconds(20), gain: 0.2)
        let (heard, expected) = try (#require(tone.samples()), #require(halved.samples()))
        #expect(heard.samples.elementsEqual(expected.samples) { first, second in abs(first - second) < 1e-6 })
    }

    @Test func aRecipeLongerThanThePlayerAllowsIsRefused() async {
        let recipe = SoundSource.synthesized(SoundSynthesis(start: 440, end: 440, duration: .seconds(3_600)))
        let error = await #expect(throws: InterfaceError.self) { try await SoundEffectPlayer().preload(recipe) }
        expectNoDifference(error?[case: \.soundDuration]?.0, recipe)
    }
}
