internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Processes
internal import Subprocess
internal import System
internal import TestSupport
internal import Testing

@testable internal import NowPlaying

// --- [FIXTURES] ------------------------------------------------------------------------

private let started = Date.testEpoch

private func micros(_ offset: TimeInterval) -> String { String(Int64((started.timeIntervalSince1970 + offset) * 1_000_000)) }

private func message(_ payload: String, isPartial: Bool = true) throws -> Playback.Report.Event {
    .message(try JSONDecoder().decode(Playback.Report.Message.self, from: Data(#"{"type":"data","diff":\#(isPartial),"payload":{\#(payload)}}"#.utf8)))
}

private func track(at seconds: Int = 0) throws -> Playback.Report.Event {
    try message(
        #""bundleIdentifier":"com.spotify.client","title":"Song","artist":"Band","durationMicros":300000000,"playing":true,"playbackRate":1,"elapsedTimeMicros":\#(seconds * 1_000_000),"timestampEpochMicros":\#(micros(0))"#,
        isPartial: false)
}

private func report(_ events: [(at: TimeInterval, event: Playback.Report.Event)]) -> Playback.Report {
    events.reduce(Playback.Report(maximumSampleAge: .seconds(2), seekSettlingTime: .seconds(1))) { report, received in report.applying(received.event, at: started.addingTimeInterval(received.at)) }
}

extension Playback.Report { fileprivate func elapsed(at offset: TimeInterval) -> TimeInterval? { playback?.elapsed(at: started.addingTimeInterval(offset)) } }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct PlaybackTests {
    @Test func readsAMessageOfTheAdapter() throws {
        let payload =
            #""processIdentifier":812,"bundleIdentifier":"com.apple.WebKit.GPU","parentApplicationBundleIdentifier":"com.apple.Safari","title":"Song","artist":"Band","album":"Record","trackNumber":3,"artworkMimeType":"image/png","artworkData":"iVBORw==","durationMicros":215500000,"elapsedTimeMicros":40342000,"timestampEpochMicros":\#(micros(0.25)),"playbackRate":1.5,"playing":true"#
        let playback = report([(1, try message(payload, isPartial: false))]).playback
        let position = Playback.Position(seconds: 40.342, date: started.addingTimeInterval(0.25), rate: 1.5)
        expectNoDifference(
            playback,
            Playback(application: "com.apple.Safari", title: "Song", artist: "Band", album: "Record", artwork: Data([0x89, 0x50, 0x4E, 0x47]), duration: 215.5, position: position, isPlaying: true))
    }

    // --- [POSITION]

    @Test func aPlayerSilentSinceItsTrackBeganHasPlayedTheWholeTime() throws {
        let held = report([(141, try track())])
        #expect(held.elapsed(at: 141) == 141)
    }

    @Test(arguments: [(#""elapsedTimeMicros":200000000"#, 200.0), (#""timestampEpochMicros":\#(micros(141))"#, 0.0)]) func aPositionAndItsTimeAreOnePair(changed: String, expected: TimeInterval) throws
    {
        let held = report([(0, try track()), (141, try message(changed))])
        #expect(held.elapsed(at: 141) == expected)
        #expect(held.elapsed(at: 151) == expected + 10)
    }

    @Test(arguments: [235.0, 241, 247, 254]) func aPauseIsNeverCountedAsPlayed(age: TimeInterval) throws {
        let pause = #""playing":false,"elapsedTimeMicros":40342000,"timestampEpochMicros":\#(micros(40.342))"#
        let resume = #""playing":true,"elapsedTimeMicros":40342000,"timestampEpochMicros":\#(micros(40.342))"#
        let held = report([(0, try track()), (40.5, try message(pause)), (40.5 + age, try message(resume))])
        #expect(held.elapsed(at: 50.5 + age) == 40.342 + 10)
    }

    @Test func aPauseWithoutASampleStopsWhereThePlayerHadGot() throws {
        let held = report([(0, try track()), (60, try message(#""playing":false"#)), (300, try message(#""playing":true"#))])
        #expect(held.elapsed(at: 310) == 70)
    }

    @Test func theSampleOfAPauseRepeatedAfterTheResumeIsRefused() throws {
        let repeated = try message(#""elapsedTimeMicros":60000000,"timestampEpochMicros":\#(micros(60))"#)
        let held = report([(0, try track()), (60, try message(#""playing":false"#)), (300, try message(#""playing":true"#)), (300.5, repeated)])
        #expect(held.elapsed(at: 310) == 70)
    }

    @Test func aFreshSampleWinsOverThePositionWorkedOut() throws {
        let seekWhilePaused = #""playing":true,"elapsedTimeMicros":120000000,"timestampEpochMicros":\#(micros(299))"#
        let held = report([(0, try track()), (60, try message(#""playing":false"#)), (300, try message(seekWhilePaused))])
        #expect(held.elapsed(at: 310) == 131)
    }

    @Test func aTrackEndsAtItsLengthAndAStreamOfUnknownLengthRunsOn() throws {
        let (ended, streams) = (report([(0, try track(at: 290))]), try [#""durationMicros":null"#, #""durationMicros":0"#].map { length in try message(length) })
        #expect(ended.elapsed(at: 60) == 300)
        #expect(streams.map { stream in ended.applying(stream, at: started).elapsed(at: 60) } == [350, 350])
    }

    // --- [PARTIAL_MESSAGES]

    @Test func aMissingKeyIsUnchangedAndANullIsGone() throws {
        let helped = try message(#""parentApplicationBundleIdentifier":"com.apple.Safari""#)
        let held = report([(0, try track()), (1, helped)])
        let gone = held.applying(try message(#""parentApplicationBundleIdentifier":null,"artist":null,"elapsedTimeMicros":null"#), at: started).playback
        expectNoDifference(held.playback?.application, "com.apple.Safari")
        expectNoDifference(held.playback?.artist, "Band")
        expectNoDifference(gone, Playback(application: "com.spotify.client", title: "Song", duration: 300, isPlaying: true))
    }

    @Test func aWholeMessageKeepsNothingOfTheTrackBefore() throws {
        let next = try message(#""bundleIdentifier":"com.apple.Music","title":"Next","playing":true"#, isPartial: false)
        let held = report([(0, try track()), (30, next)])
        expectNoDifference(held.playback, Playback(application: "com.apple.Music", title: "Next", isPlaying: true))
        let silence = report([(0, try track()), (30, try message("", isPartial: false))])
        expectNoDifference(silence.playback, nil)
    }

    @Test func aFieldOfAnUnexpectedTypeIsAbsentAndTheRestStands() throws {
        let held = report([(0, try track()), (1, try message(#""artist":7,"album":"Record""#))])
        expectNoDifference(held.playback?.artist, nil)
        expectNoDifference(held.playback?.album, "Record")
    }

    // --- [SEEKING]

    @Test func aSampleFromBeforeASeekIsRefusedForAMomentAlone() throws {
        let sought = report([(0, try track()), (30, .seek(to: 200))])
        let stale = try message(#""elapsedTimeMicros":29500000,"timestampEpochMicros":\#(micros(29.5))"#)
        let answer = try message(#""elapsedTimeMicros":201000000,"timestampEpochMicros":\#(micros(30.5))"#)
        #expect(sought.elapsed(at: 40) == 210)
        #expect(sought.applying(stale, at: started.addingTimeInterval(30.5)).elapsed(at: 40) == 210)
        #expect(sought.applying(stale, at: started.addingTimeInterval(31)).elapsed(at: 40) == 40)
        #expect(sought.applying(answer, at: started.addingTimeInterval(30.5)).elapsed(at: 40) == 210.5)
    }

    @Test func aRefusedSeekGoesBackUnlessAnotherOneFollowed() throws {
        let (sought, refused) = (report([(0, try track()), (30, .seek(to: 200))]), Playback.Report.Event.seekRefused(at: started.addingTimeInterval(30)))
        let followed = sought.applying(.seek(to: 100), at: started.addingTimeInterval(31))
        #expect(sought.applying(refused, at: started.addingTimeInterval(32)).elapsed(at: 40) == 40)
        #expect(followed.applying(refused, at: started.addingTimeInterval(32)).elapsed(at: 40) == 109)
    }
}

// --- [ADAPTER]

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct PlaybackAdapterTests {
    private static let playing =
        #"{"type":"data","diff":false,"payload":{"bundleIdentifier":"com.apple.Music","title":"Song","playing":false,"elapsedTimeMicros":1000000,"timestampEpochMicros":1735689600000000}}"#

    private func adapter(_ script: String) throws -> Playback.Adapter {
        let file = try TemporaryFolder.current.url.appending(component: "adapter.sh")
        try Data(script.utf8).write(to: file)
        return Playback.Adapter(script: file, framework: URL(filePath: "/Library/Adapter.framework"), interpreter: "/bin/sh")
    }

    @Test func yieldsEachStateOnceUntilTheAdapterEnds() async throws {
        let adapter = try adapter("echo '\(Self.playing)'; sleep 0.1; echo '\(Self.playing)'; sleep 0.1; echo '{\"diff\":true,\"payload\":{\"playbackRate\":1}}'; exit 3")
        var titles: [String?] = []
        let failure = try await #require(throws: ProcessError.self) { try await adapter.states().forEach { state in titles.append(state?.title) } }
        expectNoDifference(titles, ["Song"])
        expectNoDifference(failure[case: \.exit]?.1, .exited(3))
    }

    @Test func aSeekMovesTheStateAndReachesThePlayerInMicroseconds() async throws {
        let adapter = try adapter(#"case "$2" in stream) echo '\#(Self.playing)'; exec sleep 30 ;; seek) test "$1 $3" = "/Library/Adapter.framework 90500000" ;; esac"#)
        var states = adapter.states().makeAsyncIterator()
        let first = try await states.next()
        try await adapter.seek(to: 90.5)
        let second = try await states.next()
        expectNoDifference(first??.position?.seconds, 1)
        expectNoDifference(second??.position?.seconds, 90.5)
    }
}
