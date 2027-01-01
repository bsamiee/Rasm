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

extension Playback.Report { fileprivate func applying(_ steps: [(at: TimeInterval, event: Event)]) -> Self { steps.reduce(self) { report, step in report.applying(step.event, at: moment(step.at)) } } }

private let progressions: [(changes: [(at: TimeInterval, payload: String)], at: TimeInterval, seconds: TimeInterval)] = [
    ([], 141, 141), ([(141, measured(200))], 151, 210), ([(141, #""timestampEpochMicros":\#(Int64((Date.testEpoch.timeIntervalSince1970 + 141) * 1_000_000))"#)], 151, 10),
    ([(60, #""playing":false"#), (300, #""playing":true"#)], 310, 70), ([(60, #""playing":false"#), (300, #""playing":true"#), (300.5, measured(60, at: 60))], 310, 70),
    ([(60, #""playing":false"#), (300, #""playing":true,\#(measured(120, at: 299))"#)], 310, 131), ([(0, measured(290))], 60, 300), ([(0, #""durationMicros":null,\#(measured(290))"#)], 60, 350),
    ([(0, #""durationMicros":0,\#(measured(290))"#)], 60, 350), ([(30, #""playing":false,\#(measured(10, at: 32))"#)], 40, 10), ([(30, #""playing":false,\#(measured(10, at: 32.25))"#)], 40, 30)
]

private let replies: [(replies: [Playback.Report.Event], seconds: TimeInterval)] = [
    ([], 110), ([.seekRefused(id: 1)], 110), ([.seekRefused(id: 2)], 210), ([.seekRefused(id: 1), .seekRefused(id: 2)], 40), ([.seekRefused(id: 2), .seekRefused(id: 1)], 40),
    ([.seekSucceeded(id: 1), .seekRefused(id: 2)], 210), ([.seekSucceeded(id: 2), .seekRefused(id: 1)], 110)
]

// --- [TESTS] ---------------------------------------------------------------------------

struct PlaybackReportTests {
    private let empty = Playback.Report(options: .init())

    private func song(at seconds: TimeInterval = 0) throws -> Playback.Report {
        let payload = #""bundleIdentifier":"com.example.player","title":"Song","artist":"Band","durationMicros":300000000,"playing":true,"playbackRate":1,\#(measured(seconds, at: 0))"#
        return empty.applying(try message(payload, isPartial: false), at: moment(0))
    }

    private var sought: Playback.Report { get throws { try song().applying([(30, .seek(id: 1, to: 200)), (30, .sent(id: 1))]) } }

    // --- [MESSAGES]

    @Test func aFullMessageStatesEveryFieldAndCreditsTheParentApplication() throws {
        let payload =
            #""bundleIdentifier":"com.example.helper","parentApplicationBundleIdentifier":"com.example.browser","title":"Song","artist":"Band","album":"Record","artworkData":"iVBORw==","durationMicros":215500000,"playbackRate":1.5,"playing":true,\#(measured(40.342, at: 0.25))"#
        expectNoDifference(
            empty.applying(try message(payload, isPartial: false), at: moment(1)).playback,
            Playback(
                application: "com.example.browser", title: "Song", artist: "Band", album: "Record", artwork: Data([0x89, 0x50, 0x4E, 0x47]), duration: 215.5,
                position: Playback.Position(seconds: 40.342, date: .testEpoch.addingTimeInterval(0.25), rate: 1.5), isPlaying: true))
    }

    @Test func aPartialMessageClearsWhatItNullsAndKeepsAGoodFieldBesideABadOne() throws {
        let playing = try song()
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

    @Test func changingTheParentKeepsTheTrackButAPlayerHandoffRetiresIt() throws {
        let playing = try song().applying(message(#""parentApplicationBundleIdentifier":"browser","artworkData":"AQI=""#), at: moment(1))
        #expect(playing.playback?.application == "browser")
        #expect(playing.playback?.artist == "Band")
        #expect(playing.playback?.artwork == Data([1, 2]))
        let damaged = playing.applying(try message(#""artworkData":"???","album":"Live""#), at: moment(2))
        expectNoDifference(damaged.playback?.artwork, nil)
        expectNoDifference(damaged.playback?.album, "Live")
        let cleared = playing.applying(try message(#""bundleIdentifier":null,"parentApplicationBundleIdentifier":null"#), at: moment(2))
        #expect(cleared.playback == nil)
        let next = cleared.applying(try message(#""bundleIdentifier":"radio","title":"News""#), at: moment(3))
        expectNoDifference(next.playback, Playback(application: "radio", title: "News"))
    }

    // --- [PROGRESS]

    @Test(
        arguments: [(2, 30, 25, 25), (-2, 30, 25, 0), (0, 30, 25, 10), (1, -20, nil, 0), (1, 30, 0, 40), (1, 30, .infinity, 40), (.infinity, 30, 25, nil)]
            as [(Double, TimeInterval, TimeInterval?, TimeInterval?)]) func progressRespectsTheRateAndOnlyAFinitePositiveEnd(
            rate: Double, offset: TimeInterval, duration: TimeInterval?, expected: TimeInterval?
        )
    {
        let playback = Playback(application: "player", title: "Song", duration: duration, position: .init(seconds: 10, date: .testEpoch, rate: rate), isPlaying: true)
        expectNoDifference(playback.elapsed(at: Date.testEpoch.addingTimeInterval(offset)), expected)
    }

    @Test(arguments: progressions) func timeRunsOnFromTheLastMeasurement(changes: [(at: TimeInterval, payload: String)], at offset: TimeInterval, seconds: TimeInterval) throws {
        let playing = try song().applying(changes.map { change in (change.at, try message(change.payload)) })
        expectNoDifference(playing.playback?.elapsed(at: moment(offset).date), seconds)
    }

    // --- [SEEKING]

    @Test func aSeekHoldsAgainstOlderSamplesUntilItSettles() throws {
        let dispatched = try sought
        func elapsed(after payload: String, at offset: TimeInterval) throws -> TimeInterval? { dispatched.applying(try message(payload), at: moment(offset)).playback?.elapsed(at: moment(40).date) }
        expectNoDifference([try elapsed(after: measured(29.5, at: 29.5), at: 30.5), try elapsed(after: measured(29.5, at: 29.5), at: 31)], [210, 40])
        expectNoDifference(try elapsed(after: measured(201, at: 30.5), at: 30.5), 210.5)
        expectNoDifference(empty.applying(.seek(id: 1, to: 50), at: moment(0)).playback, nil)
    }

    @Test(arguments: replies) func eachReplySettlesItsOwnSeek(replies: [Playback.Report.Event], seconds: TimeInterval) throws {
        let dispatched = try sought.applying([(30, .seek(id: 2, to: 100)), (30, .sent(id: 2))])
        expectNoDifference(dispatched.applying(replies.map { (30, $0) }).playback?.elapsed(at: moment(40).date), seconds)
    }

    @Test(arguments: [("", 104), (#""playbackRate":2"#, 108), (#""playing":false"#, 100)] as [(String, TimeInterval)]) func aQueuedSeekRunsFromItsDispatchAtTheSpeedOfTheMoment(
        change: String, seconds: TimeInterval
    ) throws {
        let queued = try sought.applying([(31, .seek(id: 2, to: 100)), (34, message(change)), (36, .sent(id: 2))])
        expectNoDifference(queued.playback?.elapsed(at: moment(40).date), seconds)
        let accepted = queued.applying(.seekSucceeded(id: 2), at: moment(37))
        expectNoDifference(accepted.playback?.elapsed(at: moment(40).date), seconds)
        #expect(!queued.canDispatch(2))
    }

    @Test func refusedSeeksKeepThePauseTheyOverlapped() throws {
        let pending = try song().applying([(30, .seek(id: 1, to: 200)), (30, .seek(id: 2, to: 100))])
        let refused = try pending.applying([(35, message(#""playing":false"#)), (60, message(#""playing":true"#)), (60, .seekRefused(id: 1)), (60, .seekRefused(id: 2))])
        expectNoDifference(refused.playback?.elapsed(at: moment(70).date), 45)
        expectNoDifference([1, 2].map(pending.canDispatch), [true, true])
        expectNoDifference([1, 2].map(refused.canDispatch), [false, false])
    }

    @Test(arguments: [(-15, 285), (30, 300), (-400, 0)] as [(Int, TimeInterval)]) func aSkipStopsAtEitherEnd(offset: Int, target: TimeInterval) throws {
        let playback = try #require(song(at: 300).applying(message(#""playing":false"#), at: moment(0)).playback)
        expectNoDifference(playback.seekTarget(by: .seconds(offset), at: .testEpoch), target)
    }
}

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct PlaybackAdapterTests {
    private let framework = "/Library/Media Adapter.framework"
    private var reading: [String] { [framework, "stream", "--micros"] }

    private var calls: [[String]] {
        get throws {
            let log = try String(contentsOf: TemporaryFolder.current.url.appending(component: "calls.log"), encoding: .utf8)
            return log.split(separator: "\n").map { $0.components(separatedBy: "\t") }
        }
    }

    private func adapter(_ script: String = "") async throws -> Playback.Adapter {
        let file = try TemporaryFolder.current.url.appending(component: "playback adapter.bash")
        let bash = try await Executable.name("bash").resolveExecutablePath(in: .inherit)
        try Data(("cd -- \"${0%/*}\" || exit\n(IFS=$'\\t'; printf '%s\\n' \"$*\") >> calls.log\n" + script).utf8).write(to: file)
        return Playback.Adapter(script: file, framework: URL(filePath: framework), options: .init(interpreter: bash))
    }

    @Test func aReaderSkipsRepeatsAndTheLastStatePrecedesTheFailure() async throws {
        let gate = try NamedPipe("gate")
        let full = #"{"type":"data","diff":false,"payload":{"bundleIdentifier":"com.example.player","title":"Song","artist":"A","playing":false,\#(measured(1, at: 0))}}"#
        let adapter = try await adapter(
            """
            printf '%s\\n' '\(full)'
            IFS= read -r action < gate
            [[ $action == stop ]] && exit 3
            printf '%s\\n' '\(full)'
            printf '%s\\n' '{"type":"data","diff":true,"payload":{"artist":"B"}}'
            IFS= read -r _ < gate
            printf '%s\\n' '{"type":"data","diff":true,"payload":{"album":"C"}}'
            IFS= read -r _ < gate
            exit 3
            """)
        func fields(_ playback: Playback??) -> [String?] { [playback??.artist, playback??.album] }
        var prompt = adapter.states().makeAsyncIterator()
        let opening = fields(try await prompt.next())
        expectNoDifference(opening, ["A", nil])
        let (first, updates) = await adapter.subscribe()
        var slow = updates
        gate.send()
        let artist = fields(try await prompt.next())
        gate.send()
        let album = fields(try await prompt.next())
        expectNoDifference([artist, album], [["B", nil], ["B", "C"]])
        gate.send()
        let ended = try await #require(throws: ProcessError.self) { _ = try await prompt.next() }
        expectNoDifference(ended[case: \.exit]?.1, .exited(3))
        let initial = fields(try await first.value())
        expectNoDifference(initial, ["A", nil])
        let latest = fields(try await slow.next())
        expectNoDifference(latest, ["B", "C"])
        let delayed = try await #require(throws: ProcessError.self) { _ = try await slow.next() }
        expectNoDifference(delayed[case: \.exit]?.1, .exited(3))
        var restarted = adapter.states().makeAsyncIterator()
        let fresh = fields(try await restarted.next())
        expectNoDifference(fresh, ["A", nil])
        gate.send("stop")
        let again = try await #require(throws: ProcessError.self) { _ = try await restarted.next() }
        expectNoDifference(again[case: \.exit]?.1, .exited(3))
    }

    @Test func aLateReaderAndASkipBothStartFromThePresentState() async throws {
        let gate = try NamedPipe("gate")
        let paused = #"{"type":"data","diff":false,"payload":{"bundleIdentifier":"com.example.player","title":"Song","artist":"A","durationMicros":300000000,"playing":false,\#(measured(83, at: 0))}}"#
        let adapter = try await adapter(
            """
            [[ $2 == stream ]] || exit 0
            printf '%s\\n' '\(paused)'
            IFS= read -r _ < gate
            """)
        var early = adapter.states().makeAsyncIterator()
        let opening = try await early.next()
        let late = try await adapter.states().first { _ in true }
        expectNoDifference([opening??.artist, late??.artist], ["A", "A"])
        #expect(try await adapter.seek(by: .seconds(-15)))
        let skipped = try await early.next()
        expectNoDifference(skipped??.position?.seconds, 68)
        expectNoDifference(try calls, [reading, [framework, "seek", "68000000"]])
        gate.send()
        let end = try await early.next()
        #expect(end == nil)
    }

    @Test func onlyAnOptionThatChangesStartsAReaderOfItsOwn() async throws {
        let gate = try NamedPipe("gate")
        let withoutArtwork = try NamedPipe("without-artwork")
        let song = #"{"type":"data","diff":false,"payload":{"bundleIdentifier":"com.example.player","title":"Song","playing":false,\#(measured(1, at: 0))}}"#
        let adapter = try await adapter(
            """
            printf '%s\\n' '\(song)'
            case "$4" in
            --no-artwork) IFS= read -r _ < without-artwork ;;
            *) IFS= read -r _ < gate ;;
            esac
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
        expectNoDifference(try calls, [reading, reading + ["--no-artwork"]])
        gate.send()
        withoutArtwork.send()
        let ends = try await [first.next(), second.next(), third.next()]
        #expect(ends == [nil, nil, nil])
    }

    @Test func anAbsoluteSeekNeedsNoReader() async throws {
        let adapter = try await adapter()
        try await adapter.seek(to: 90.5)
        try await adapter.seek(to: -4)
        #expect(try await adapter.seek(by: .seconds(15)) == false)
        let failure = try await #require(throws: ProcessError.self) { try await adapter.seek(to: .nan) }
        expectNoDifference(failure[case: \.system], .invalidArgument)
        expectNoDifference(try calls, [[framework, "seek", "90500000"], [framework, "seek", "0"]])
    }

    @Test func anEmptyStreamEndsWithoutPublishingSilenceAndCanRestart() async throws {
        let adapter = try await adapter()
        let states = adapter.states()
        let openings = try await [states.first { _ in true }, states.first { _ in true }]
        #expect(openings == [nil, nil])
        expectNoDifference(try calls, [reading, reading])
    }

    @Test(arguments: [true, false]) func aQueuedSeekIsProjectedBeforeDispatchAndCanBeWithdrawn(withdraw: Bool) async throws {
        let stream = try NamedPipe("stream")
        let entered = try NamedPipe("entered")
        let release = try NamedPipe("release")
        let adapter = try await adapter(
            """
            case "$2" in
            stream)
                printf '%s\\n' '{"diff":false,"payload":{"bundleIdentifier":"player","title":"Song","playing":false,"elapsedTimeMicros":0}}'
                IFS= read -r _ < stream ;;
            seek)
                [[ $3 == 200000000 ]] || exit 0
                printf 'started\\n' > entered
                IFS= read -r _ < release ;;
            esac
            """)
        var reader = adapter.states().makeAsyncIterator()
        defer {
            stream.send()
            extendLifetime(reader)
        }
        let opening = try await reader.next()
        try #require(opening??.title == "Song")
        async let first: Void = adapter.seek(to: 200, within: .seconds(15))
        defer { release.send() }
        let start = try await entered.line(within: .seconds(10))
        try #require(start == "started")
        let queued = Task {
            do { try await adapter.seek(to: 100) } catch ProcessError.cancelled { return true }
            return false
        }
        defer {
            queued.cancel()
            _ = await queued.result
        }
        let projection = try await adapter.states().first { $0?.position?.seconds == 100 }
        expectNoDifference(projection??.position?.seconds, 100)
        let withdrawn = withdraw ? queued : nil
        withdrawn?.cancel()
        release.send()
        try await first
        let cancelled = try await queued.value
        #expect(cancelled == withdraw)
        let latest = try await adapter.states().first { _ in true }
        expectNoDifference(latest??.position?.seconds, withdraw ? 200 : 100)
        let dispatched = [reading, [framework, "seek", "200000000"]]
        expectNoDifference(try calls, withdraw ? dispatched : dispatched + [[framework, "seek", "100000000"]])
    }
}
