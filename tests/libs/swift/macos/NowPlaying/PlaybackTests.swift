internal import CasePathsCore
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

private func moment(_ offset: TimeInterval) -> Playback.Report.Moment {
    Playback.Report.Moment(date: .testEpoch.addingTimeInterval(offset), instant: ContinuousClock().systemEpoch.advanced(by: .seconds(offset)))
}

private func measured(_ seconds: TimeInterval, at offset: TimeInterval? = nil) -> String {
    let date = offset.map { offset in #","timestampEpochMicros":\#(Int64((Date.testEpoch.timeIntervalSince1970 + offset) * 1_000_000))"# } ?? ""
    return #""elapsedTimeMicros":\#(Int64(seconds * 1_000_000))\#(date)"#
}

private func message(_ payload: String, isPartial: Bool = true) throws -> Playback.Report.Event {
    .message(try JSONDecoder().decode(Playback.Report.Message.self, from: Data(#"{"type":"data","diff":\#(isPartial),"payload":{\#(payload)}}"#.utf8)))
}

private func song(at seconds: TimeInterval = 0) throws -> Playback.Report.Event {
    try message(#""bundleIdentifier":"com.example.player","title":"Song","artist":"Band","durationMicros":300000000,"playing":true,"playbackRate":1,\#(measured(seconds, at: 0))"#, isPartial: false)
}

private func report(_ steps: [(at: TimeInterval, event: Playback.Report.Event)]) -> Playback.Report {
    steps.reduce(Playback.Report(options: .init(maximumSampleAge: .seconds(2), seekSettlingTime: .seconds(1)))) { report, step in report.applying(step.event, at: moment(step.at)) }
}

private let progressions: [(changes: [(at: TimeInterval, payload: String)], at: TimeInterval, seconds: TimeInterval)] = [
    ([], 141, 141), ([(141, measured(200))], 151, 210), ([(141, #""timestampEpochMicros":\#(Int64((Date.testEpoch.timeIntervalSince1970 + 141) * 1_000_000))"#)], 151, 10),
    ([(60, #""playing":false"#), (300, #""playing":true"#)], 310, 70), ([(60, #""playing":false"#), (300, #""playing":true"#), (300.5, measured(60, at: 60))], 310, 70),
    ([(60, #""playing":false"#), (300, #""playing":true,\#(measured(120, at: 299))"#)], 310, 131), ([(0, measured(290))], 60, 300), ([(0, #""durationMicros":null,\#(measured(290))"#)], 60, 350),
    ([(0, #""durationMicros":0,\#(measured(290))"#)], 60, 350), ([(30, #""playing":false,\#(measured(10, at: 32))"#)], 40, 10), ([(30, #""playing":false,\#(measured(10, at: 32.25))"#)], 40, 30)
]

private enum Reply {
    case accepted(UInt64)
    case refused(UInt64)
}

private let replies: [(replies: [Reply], seconds: TimeInterval)] = [
    ([], 110), ([.refused(1)], 110), ([.refused(2)], 210), ([.refused(1), .refused(2)], 40), ([.refused(2), .refused(1)], 40), ([.accepted(1), .refused(2)], 210), ([.accepted(2), .refused(1)], 110)
]

// --- [TESTS] ---------------------------------------------------------------------------

struct PlaybackReportTests {

    // --- [MESSAGES]

    @Test func aFullMessageStatesEveryFieldAndCreditsTheParentApplication() throws {
        let payload =
            #""bundleIdentifier":"com.example.helper","parentApplicationBundleIdentifier":"com.example.browser","title":"Song","artist":"Band","album":"Record","artworkData":"iVBORw==","durationMicros":215500000,"playbackRate":1.5,"playing":true,\#(measured(40.342, at: 0.25))"#
        expectNoDifference(
            report([(1, try message(payload, isPartial: false))]).playback,
            Playback(
                application: "com.example.browser", title: "Song", artist: "Band", album: "Record", artwork: Data([0x89, 0x50, 0x4E, 0x47]), duration: 215.5,
                position: Playback.Position(seconds: 40.342, date: .testEpoch.addingTimeInterval(0.25), rate: 1.5), isPlaying: true))
    }

    @Test func aPartialMessageClearsWhatItNullsAndKeepsAGoodFieldBesideABadOne() throws {
        let playing = report([(0, try song())])
        let cleared = playing.applying(try message(#""artist":null,"elapsedTimeMicros":null"#), at: moment(1)).playback
        expectNoDifference(cleared, Playback(application: "com.example.player", title: "Song", duration: 300, isPlaying: true))
        let malformed = playing.applying(try message(#""artist":7,"album":"Record""#), at: moment(1)).playback
        expectNoDifference([malformed?.artist, malformed?.album], [nil, "Record"])
        expectNoDifference(playing.applying(try message("", isPartial: false), at: moment(1)).playback, nil)
        let replaced = playing.applying(try message(#""bundleIdentifier":"com.example.radio","title":"News""#), at: moment(1)).playback
        expectNoDifference(replaced, Playback(application: "com.example.radio", title: "News"))
    }

    @Test(arguments: [#"{"payload":{}}"#, #"{"diff":"yes","payload":{}}"#, #"{"diff":true,"payload":[]}"#]) func aMessageOutsideItsFormIsRefused(text: String) {
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Playback.Report.Message.self, from: Data(text.utf8)) }
    }

    // --- [PROGRESS]

    @Test(arguments: progressions) func timeRunsOnFromTheLastMeasurement(changes: [(at: TimeInterval, payload: String)], at offset: TimeInterval, seconds: TimeInterval) throws {
        let opening: [(at: TimeInterval, event: Playback.Report.Event)] = [(0, try song())]
        let steps = try opening + changes.map { change in (at: change.at, event: try message(change.payload)) }
        expectNoDifference(report(steps).playback?.elapsed(at: moment(offset).date), seconds)
    }

    // --- [SEEKING]

    @Test func aSeekHoldsAgainstOlderSamplesUntilItSettles() throws {
        let sought = report([(0, try song()), (30, .seek(id: 1, to: 200)), (30, .sent(id: 1))])
        func elapsed(after payload: String, at offset: TimeInterval) throws -> TimeInterval? { sought.applying(try message(payload), at: moment(offset)).playback?.elapsed(at: moment(40).date) }
        expectNoDifference([try elapsed(after: measured(29.5, at: 29.5), at: 30.5), try elapsed(after: measured(29.5, at: 29.5), at: 31)], [210, 40])
        expectNoDifference(try elapsed(after: measured(201, at: 30.5), at: 30.5), 210.5)
        expectNoDifference(report([(0, .seek(id: 1, to: 50))]).playback, nil)
    }

    @Test(arguments: replies) private func eachReplySettlesItsOwnSeek(replies: [Reply], seconds: TimeInterval) throws {
        let answered = replies.map { reply -> (at: TimeInterval, event: Playback.Report.Event) in
            switch reply {
            case .accepted(let id): (30, .seekSucceeded(id: id))
            case .refused(let id): (30, .seekRefused(id: id))
            }
        }
        let steps: [(at: TimeInterval, event: Playback.Report.Event)] = [(0, try song()), (30, .seek(id: 1, to: 200)), (30, .seek(id: 2, to: 100))]
        expectNoDifference(report(steps + answered).playback?.elapsed(at: moment(40).date), seconds)
    }

    @Test(arguments: [("", 104), (#""playbackRate":2"#, 108), (#""playing":false"#, 100)] as [(String, TimeInterval)]) func aQueuedSeekRunsFromItsDispatchAtTheSpeedOfTheMoment(
        change: String, seconds: TimeInterval
    ) throws {
        let queued = report([(0, try song()), (30, .seek(id: 1, to: 200)), (30, .sent(id: 1)), (31, .seek(id: 2, to: 100)), (36, .sent(id: 2)), (36, try message(change))])
        expectNoDifference(queued.playback?.elapsed(at: moment(40).date), seconds)
    }

    @Test func refusedSeeksKeepThePauseTheyOverlapped() throws {
        let steps: [(at: TimeInterval, event: Playback.Report.Event)] = [
            (0, try song()), (30, .seek(id: 1, to: 200)), (30, .seek(id: 2, to: 100)), (35, try message(#""playing":false"#)), (60, try message(#""playing":true"#)), (60, .seekRefused(id: 1)),
            (60, .seekRefused(id: 2))
        ]
        expectNoDifference(report(steps).playback?.elapsed(at: moment(70).date), 45)
        expectNoDifference([1, 2].map(report(Array(steps.prefix(3))).canDispatch), [true, true])
        expectNoDifference([1, 2].map(report(steps).canDispatch), [false, false])
    }

    @Test(arguments: [(-15, 285), (30, 300), (-400, 0)] as [(Int, TimeInterval)]) func aSkipStopsAtEitherEnd(offset: Int, target: TimeInterval) throws {
        let playback = try #require(report([(0, try song(at: 300)), (0, try message(#""playing":false"#))]).playback)
        expectNoDifference(playback.seekTarget(by: .seconds(offset), at: .testEpoch), target)
    }
}

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct PlaybackAdapterTests {
    private func adapter(_ script: String) throws -> Playback.Adapter {
        let file = try TemporaryFolder.current.url.appending(component: "adapter.sh")
        try Data(script.utf8).write(to: file)
        return Playback.Adapter(script: file, framework: URL(filePath: "/Library/Adapter.framework"), options: .init(interpreter: "/bin/sh"))
    }

    @Test func aReaderSkipsRepeatsAndTheLastStatePrecedesTheFailure() async throws {
        let gate = try NamedPipe("gate")
        let full = #"{"type":"data","diff":false,"payload":{"bundleIdentifier":"com.example.player","title":"Song","artist":"A","playing":false,\#(measured(1, at: 0))}}"#
        let adapter = try adapter(
            """
            echo '\(full)'
            IFS= read -r _ < '\(gate.path)'
            echo '\(full)'
            echo '{"type":"data","diff":true,"payload":{"artist":"B"}}'
            echo '{"type":"data","diff":true,"payload":{"album":"C"}}'
            IFS= read -r _ < '\(gate.path)'
            exit 3
            """)
        func fields(_ playback: Playback??) -> [String?] { [playback??.artist, playback??.album] }
        var (prompt, slow) = (adapter.states().makeAsyncIterator(), adapter.states().makeAsyncIterator())
        let opening = try await [fields(prompt.next()), fields(slow.next())]
        expectNoDifference(opening, [["A", nil], ["A", nil]])
        gate.send()
        let changes = try await [fields(prompt.next()), fields(prompt.next())]
        expectNoDifference(changes, [["B", nil], ["B", "C"]])
        gate.send()
        let ended = try await #require(throws: ProcessError.self) { _ = try await prompt.next() }
        expectNoDifference(ended[case: \.exit]?.1, .exited(3))
        let latest = fields(try await slow.next())
        expectNoDifference(latest, ["B", "C"])
        await #expect(throws: ProcessError.self) { _ = try await slow.next() }
    }

    @Test func aLateReaderAndASkipBothStartFromThePresentState() async throws {
        let gate = try NamedPipe("gate")
        let log = try TemporaryFolder.current.url.appending(component: "calls.log")
        let paused = #"{"type":"data","diff":false,"payload":{"bundleIdentifier":"com.example.player","title":"Song","artist":"A","durationMicros":300000000,"playing":false,\#(measured(83, at: 0))}}"#
        let adapter = try adapter(
            """
            case "$2" in
            seek) echo "$@" >> '\(log.path(percentEncoded: false))' ;;
            *) echo '\(paused)'; IFS= read -r _ < '\(gate.path)' ;;
            esac
            """)
        var early = adapter.states().makeAsyncIterator()
        let opening = try await early.next()
        let late = try await adapter.states().first { _ in true }
        expectNoDifference([opening??.artist, late??.artist], ["A", "A"])
        #expect(try await adapter.seek(by: .seconds(-15)))
        expectNoDifference(try String(contentsOf: log, encoding: .utf8), "/Library/Adapter.framework seek 68000000\n")
        gate.send()
        withExtendedLifetime(early) {}
    }

    @Test func onlyAnOptionThatChangesStartsAReaderOfItsOwn() async throws {
        let gate = try NamedPipe("gate")
        let log = try TemporaryFolder.current.url.appending(component: "calls.log")
        let song = #"{"type":"data","diff":false,"payload":{"bundleIdentifier":"com.example.player","title":"Song","playing":false,\#(measured(1, at: 0))}}"#
        let adapter = try adapter(
            """
            echo "$@" >> '\(log.path(percentEncoded: false))'
            echo '\(song)'
            IFS= read -r _ < '\(gate.path)'
            """)
        let opened = adapter.states()
        var (unchanged, edited) = (adapter, adapter)
        unchanged.options = adapter.options
        edited.options.includesArtwork = false
        var (first, second, third) = (opened.makeAsyncIterator(), unchanged.states().makeAsyncIterator(), edited.states().makeAsyncIterator())
        let original = try await first.next()
        let shared = try await second.next()
        let own = try await third.next()
        expectNoDifference([original??.title, shared??.title, own??.title], ["Song", "Song", "Song"])
        let framework = "/Library/Adapter.framework"
        expectNoDifference(try String(contentsOf: log, encoding: .utf8), "\(framework) stream --micros\n\(framework) stream --micros --no-artwork\n")
        (0..<2).forEach { _ in gate.send() }
        withExtendedLifetime((first, second, third)) {}
    }

    @Test func anAbsoluteSeekNeedsNoReader() async throws {
        let log = try TemporaryFolder.current.url.appending(component: "calls.log")
        let adapter = try adapter(#"echo "$@" >> '\#(log.path(percentEncoded: false))'"#)
        try await adapter.seek(to: 90.5)
        try await adapter.seek(to: -4)
        #expect(try await adapter.seek(by: .seconds(15)) == false)
        expectNoDifference(try String(contentsOf: log, encoding: .utf8), "/Library/Adapter.framework seek 90500000\n/Library/Adapter.framework seek 0\n")
        await #expect(throws: ProcessError.self) { try await adapter.seek(to: .nan) }
        expectNoDifference(try String(contentsOf: log, encoding: .utf8).split(separator: "\n").count, 2)
    }
}
