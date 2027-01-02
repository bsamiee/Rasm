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

private let movies: [(finish: (@Sendable (CaptureStreamOutput, SCRecordingOutput) -> Void)?, failures: [WindowServerError], waited: Duration)] = [
    (nil, [.unansweredMayHaveRun], .seconds(3)), ({ output, movie in output.recordingOutputDidFinishRecording(movie) }, [], .zero)
]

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
    private let receiving = DispatchSerialQueue(label: "samples")
    private let output = CaptureStreamOutput(scope: .region(CGRect(x: 10, y: 20, width: 8, height: 4)))
    private let scheduler = CaptureScheduler(clock: HeldClock.stopped) {}

    // --- [STARTUP]

    @Test func aStreamRefusedWhileItIsPreparedGivesBackItsOutputsAndMovie() async {
        _ = await confirmation(expectedCount: 0) { read in
            await #expect(throws: WindowServerError.refused) {
                try await CaptureService.stream(
                    .filter(SCContentFilter()), configuration: sounding(), recording: CaptureStream.Recording(configuration: recording()), scheduler: scheduler, sound: { _, _ in },
                    prepare: { _ in throw WindowServerError.refused }
                ) { _ in read() }
            }
        }
    }

    @Test func soundNobodyTakesIsRefusedBeforeAStreamOpens() async {
        _ = await confirmation(expectedCount: 0) { prepared in
            await #expect(throws: WindowServerError(CGError.illegalArgument)) {
                try await CaptureService.stream(.filter(SCContentFilter()), configuration: sounding(), scheduler: scheduler, prepare: { _ in prepared() }) { _ in () }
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

    @Test func aFailedStopKeepsEveryCleanupFailureWithoutStoppingTwice() async throws(any Error) {
        let stream = idleStream(for: output)
        let movie = SCRecordingOutput(configuration: try recording(), delegate: output)
        let stops = Recorded<Bool>()
        func close() async -> [WindowServerError] {
            await output.disconnect(
                from: stream, types: [.screen], receiving: receiving, movie: (movie, .zero), clock: HeldClock(), capturing: { _ in true },
                stop: { _ in
                    stops.append(true)
                    return .refused
                })
        }
        let failures = await close()
        expectNoDifference(failures.first, .refused)
        #expect(failures.contains(.unansweredMayHaveRun))
        #expect(failures.count == 4)
        _ = await close()
        expectNoDifference(stops.elements, [true])
    }

    @Test(arguments: movies) func aMovieThatBeganIsAwaitedUntilItsFileIsWritten(
        finish: (@Sendable (CaptureStreamOutput, SCRecordingOutput) -> Void)?, failures: [WindowServerError], waited: Duration
    ) async throws {
        let movie = SCRecordingOutput(configuration: try recording(), delegate: output)
        output.recordingOutputDidStartRecording(movie)
        finish?(output, movie)
        let clock = HeldClock()
        let start = clock.now
        let ended = await output.disconnect(from: idleStream(for: output), types: [], receiving: receiving, movie: (movie, .seconds(3)), clock: clock)
        expectNoDifference(ended, failures)
        expectNoDifference(start.duration(to: clock.now), waited)
    }
}
