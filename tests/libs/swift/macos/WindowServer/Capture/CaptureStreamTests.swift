internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Dispatch
internal import Encoding
internal import Foundation
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private func idleStream(for output: CaptureStreamOutput) -> SCStream { SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: output) }

private func recording() throws -> SCRecordingOutputConfiguration {
    let configuration = SCRecordingOutputConfiguration()
    configuration.outputURL = try TemporaryFolder.current.url.appending(component: "movie.mp4")
    return configuration
}

private func sounding() -> SCStreamConfiguration {
    let configuration = SCStreamConfiguration()
    configuration.capturesAudio = true
    return configuration
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct CaptureStreamTests {
    private let receiving = DispatchQueue(label: "samples")
    private let output = CaptureStreamOutput(scope: .region(CGRect(x: 10, y: 20, width: 8, height: 4)))
    private let turns = CaptureTurns(clock: HeldClock.stopped) {}

    // --- [STARTUP]

    @Test func aStreamRefusedWhileItIsPreparedGivesBackItsOutputsAndMovie() async {
        _ = await confirmation(expectedCount: 0) { read in
            await #expect(throws: WindowServerError.refused) {
                try await CaptureService.stream(
                    .filter(SCContentFilter()), configuration: sounding(), recording: CaptureStream.Recording(configuration: recording()), turns: turns, sound: { _, _ in },
                    prepare: { _ in throw WindowServerError.refused }
                ) { _ in read() }
            }
        }
    }

    @Test func soundNobodyTakesIsRefusedBeforeAStreamOpens() async {
        _ = await confirmation(expectedCount: 0) { prepared in
            await #expect(throws: WindowServerError(CGError.illegalArgument)) {
                try await CaptureService.stream(.filter(SCContentFilter()), configuration: sounding(), turns: turns, prepare: { _ in prepared() }) { _ in () }
            }
        }
    }

    // --- [ENDING]

    @Test(arguments: [(SCStreamError.Code.userStopped, false, true), (.failedToStart, false, false), (.userStopped, true, false)]) func onlyAStreamThePersonStoppedEndsWithoutAnError(
        code: SCStreamError.Code, isMovie: Bool, isOrdinary: Bool
    ) async throws {
        let failure = SCStreamError(code)
        isMovie
            ? output.recordingOutput(SCRecordingOutput(configuration: try recording(), delegate: output), didFailWithError: failure) : output.stream(idleStream(for: output), didStopWithError: failure)
        let ended = await Result { () async throws(WindowServerError) -> Bool in
            var changes = output.changes.makeAsyncIterator()
            return try await changes.next(isolation: #isolation) == nil
        }
        expectNoDifference(ended, isOrdinary ? .success(true) : .failure(WindowServerError(failure)))
    }

    @Test func aStreamThatNeverBeganGivesBackWhatItAttachedAndReportsWhatItCannot() async throws {
        let (stream, movie) = (idleStream(for: output), SCRecordingOutput(configuration: try recording(), delegate: output))
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: receiving)
        try stream.addRecordingOutput(movie)
        output.finish(.unanswered)
        let ended = await output.disconnect(from: stream, types: [.screen], receiving: receiving, movie: (movie, .zero))
        expectNoDifference(ended, [.unanswered])
        let repeated = await output.disconnect(from: stream, types: [.screen], receiving: receiving, movie: (movie, .zero))
        try #require(repeated.count == 3)
        expectNoDifference(repeated[1], .unanswered)
    }

    @Test(arguments: [(false, [WindowServerError.unansweredMayHaveRun]), (true, [])]) func aMovieThatBeganIsAwaitedUntilItsFileIsWritten(isWritten: Bool, failures: [WindowServerError]) async throws {
        let movie = SCRecordingOutput(configuration: try recording(), delegate: output)
        output.recordingOutputDidStartRecording(movie)
        (isWritten ? output : nil)?.recordingOutputDidFinishRecording(movie)
        let clock = HeldClock()
        let start = clock.now
        let ended = await output.disconnect(from: idleStream(for: output), types: [], receiving: receiving, movie: (movie, .seconds(3)), clock: clock)
        expectNoDifference(ended, failures)
        expectNoDifference(start.duration(to: clock.now), isWritten ? .zero : .seconds(3))
    }
}
