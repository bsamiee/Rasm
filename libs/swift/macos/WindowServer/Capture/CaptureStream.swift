internal import CasePathsCore
internal import Concurrency
public import CoreGraphics
public import CoreMedia
internal import Desktop
internal import Dispatch
internal import Encoding
internal import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import ScreenCaptureKit
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct CaptureStream: Sendable {
    public struct Change: Sendable {
        public let frame: StreamedWindowFrame?
        public let changed: CGRect?
        public let isSettled: Bool
    }

    @MemberwiseInit(.public) public struct Recording: ~Sendable {
        public let configuration: SCRecordingOutputConfiguration
        public var finishTimeout: Duration = .seconds(2)
    }

    fileprivate let output: CaptureStreamOutput

    public var changes: some AsyncSequence<Change, WindowServerError> { output.changes }

    public func finish() { output.finish() }
}

final class CaptureStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, SCRecordingOutputDelegate, Sendable {
    private enum Phase {
        case running
        case ended(WindowServerError?)
    }

    private struct State {
        var pending: CaptureStream.Change?
        var isMoving = false
        var phase = Phase.running

        var isRunning: Bool {
            switch phase {
            case .running: true
            case .ended: false
            }
        }

        var failure: WindowServerError? {
            switch phase {
            case .running: nil
            case .ended(let failure): failure
            }
        }

        mutating func show(_ frame: StreamedWindowFrame) {
            let dirty = frame.dirtyBounds ?? frame.bounds
            let joint = pending.flatMap { unread in unread.frame.map { skipped in skipped.bounds == frame.bounds ? dirty.union(unread.changed ?? .null) : frame.bounds } }
            (pending, isMoving) = (CaptureStream.Change(frame: frame, changed: joint ?? dirty, isSettled: pending?.isSettled ?? false), true)
        }

        mutating func settle() { (pending, isMoving) = (isMoving ? CaptureStream.Change(frame: pending?.frame, changed: pending?.changed, isSettled: true) : pending, false) }
    }

    private let copier = StreamedWindowFrame.Copier()
    private let recordingStarted = Atomic(false)
    private let recorded = Deferred<Void, WindowServerError>()
    private let signals = ThrowingStream<Void, WindowServerError>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let state = Mutex(State())
    private let scope: StreamedWindowFrame.Scope
    private let sound: (@Sendable (CMSampleBuffer, SCStreamOutputType) -> Void)?

    init(scope: StreamedWindowFrame.Scope, sound: (@Sendable (CMSampleBuffer, SCStreamOutputType) -> Void)? = nil) { (self.scope, self.sound) = (scope, sound) }

    var changes: some AsyncSequence<CaptureStream.Change, WindowServerError> { signals.stream.compactMap { [self] _ in state.withLock { held in held.pending.take() } } }

    // --- [SAMPLES]

    func receive(_ sample: CMSampleBuffer, of type: SCStreamOutputType) {
        let isRunning = state.withLock(\.isRunning)
        switch (type, isRunning && sample.isValid && sample.dataReadiness == .ready ? ScreenFrameInfo(sample) : nil) {
        case (.screen, let info?): receive(sample, info: info)
        case (.audio, _) where isRunning, (.microphone, _) where isRunning: sound?(sample, type)
        default: ()
        }
    }

    private func receive(_ sample: CMSampleBuffer, info: ScreenFrameInfo) {
        switch info.status {
        case .complete, .started:
            do throws(WindowServerError) {
                let frame = try StreamedWindowFrame(sample, info: info, scope: scope, copier: copier)
                change { held in held.show(frame) }
            } catch { finish(error) }
        case .idle, .blank, .suspended: change { held in held.settle() }
        case .stopped: ()
        @unknown default: ()
        }
    }

    private func change(_ transition: (inout State) -> Void) {
        let hasNews = state.withLock { held in
            let wasMoving = held.isMoving
            switch held.phase {
            case .running: transition(&held)
            case .ended: return false
            }
            return wasMoving || held.isMoving
        }
        switch hasNews {
        case true: signals.continuation.yield(())
        case false: ()
        }
    }

    func finish(_ failure: WindowServerError? = nil) {
        state.withLock { held in held.phase = held.isRunning ? .ended(failure) : held.phase }
        signals.continuation.yield(())
        signals.continuation.finish(throwing: failure)
    }

    func stream(_: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) { receive(sample, of: type) }

    func stream(_: SCStream, didStopWithError error: any Error) { finish((error as? SCStreamError)?.code == .userStopped ? nil : WindowServerError(error)) }

    // --- [RECORDING]

    func recordingOutputDidStartRecording(_: SCRecordingOutput) { recordingStarted.store(true, ordering: .releasing) }

    func recordingOutputDidFinishRecording(_: SCRecordingOutput) { recorded.resolve() }

    func recordingOutput(_: SCRecordingOutput, didFailWithError error: any Error) {
        let failure = WindowServerError(error)
        finish(failure)
        recorded.resolve(with: .failure(failure))
    }

    // --- [ENDING]

    func disconnect(from stream: SCStream, types: [SCStreamOutputType], receiving: DispatchQueue, movie: (output: SCRecordingOutput, timeout: Duration, isStarted: Bool)?) async -> [WindowServerError]
    {
        finish()
        let wasCapturing = stream.isCapturing
        let stopped = await stop(stream)
        let began = movie?.isStarted == true || recordingStarted.load(ordering: .acquiring)
        let isAttached = stopped != nil && stream.isCapturing || !wasCapturing && !began
        let removed = (isAttached ? movie : nil).flatMap { movie in failure { try stream.removeRecordingOutput(movie.output) } }
        let written: WindowServerError? =
            switch (began, movie) {
            case (true, let movie?): await failureToWrite(within: movie.timeout)
            case (false, _), (true, nil): nil
            }
        let detached = types.compactMap { type in failure { try stream.removeStreamOutput(self, type: type) } }
        await withCheckedContinuation { (drained: CheckedContinuation<Void, Never>) in receiving.async { drained.resume() } }
        return ([stopped, removed, written, state.withLock(\.failure)].compactMap(\.self) + detached).reduce(into: []) { distinct, failure in distinct += distinct.contains(failure) ? [] : [failure] }
    }

    private func stop(_ stream: SCStream) async -> WindowServerError? {
        do {
            switch stream.isCapturing {
            case true: try await stream.stopCapture()
            case false: ()
            }
            return nil
        } catch let error as SCStreamError where error.code == .attemptToStopStreamState && !stream.isCapturing { return nil } catch { return WindowServerError(error) }
    }

    private func failureToWrite(within limit: Duration) async -> WindowServerError? {
        switch await Task.withDeadline(in: limit, { [recorded] in await recorded.outcome() }) {
        case .some(.some(.success)): nil
        case .some(.some(.failure(let failure))): failure
        case nil, .some(nil): .unanswered
        }
    }

    private func failure(_ call: () throws(any Error) -> Void) -> WindowServerError? {
        do {
            try call()
            return nil
        } catch { return WindowServerError(error) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CaptureService {
    public static func stream<Value>(
        _ windowID: CGWindowID, configuration: SCStreamConfiguration? = nil, recording: CaptureStream.Recording? = nil, turns: CaptureTurns = .shared,
        sound: (@Sendable (CMSampleBuffer, SCStreamOutputType) -> Void)? = nil, prepare: (SCStream) throws(any Error) -> Void = { _ in },
        consume: (CaptureStream) async throws(WindowServerError) -> Value
    ) async throws(WindowServerError) -> Value {
        switch try await turns.shareableContent().windows.first(where: { window in window.windowID == windowID }) {
        case let window?:
            try await stream(SCContentFilter(desktopIndependentWindow: window), configuration: configuration, recording: recording, turns: turns, sound: sound, prepare: prepare, consume: consume)
        case nil: throw .absent
        }
    }

    public static func stream<Value>(
        _ filter: SCContentFilter, configuration configured: SCStreamConfiguration? = nil, recording: CaptureStream.Recording? = nil, turns: CaptureTurns = .shared,
        sound: (@Sendable (CMSampleBuffer, SCStreamOutputType) -> Void)? = nil, prepare: (SCStream) throws(any Error) -> Void = { _ in },
        consume: (CaptureStream) async throws(WindowServerError) -> Value
    ) async throws(WindowServerError) -> Value {
        let configuration = configured ?? SCStreamConfiguration()
        switch (configured, fittedPixelSize(for: filter.contentRect, at: CGFloat(filter.pointPixelScale), longestSide: nil)) {
        case (nil, let size?): (configuration.width, configuration.height, configuration.queueDepth) = (size.width, size.height, 8)
        case (nil, nil): throw WindowServerError(CGError.illegalArgument)
        case (.some, _): ()
        }
        let types: [SCStreamOutputType] = [.screen] + (configuration.capturesAudio ? [.audio] : []) + (configuration.captureMicrophone ? [.microphone] : [])
        try WindowServerError.check(types.count == 1 || sound != nil ? .success : .illegalArgument)
        try WindowServerError.checkCancellation()
        let output = CaptureStreamOutput(scope: StreamedWindowFrame.Scope(filter, showing: configuration.sourceRect), sound: sound)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
        let receiving = DispatchQueue(label: "SCStream", qos: .userInteractive)
        let attachments = types.map { type in Result { try stream.addStreamOutput(output, type: type, sampleHandlerQueue: receiving) }.map { type } }
        let movie = recording.map { recording in (output: SCRecordingOutput(configuration: recording.configuration, delegate: output), timeout: recording.finishTimeout) }
        let attached: Result<Void, any Error> = Result {
            try attachments.forEach { attachment in _ = try attachment.get() }
            _ = try movie.map { movie in try stream.addRecordingOutput(movie.output) }
        }
        let started = await Result { () async throws(WindowServerError) in
            try WindowServerError.catching {
                try attached.get()
                try prepare(stream)
            }
            try WindowServerError.checkCancellation()
            try await turns.take { () async throws(WindowServerError) in try await WindowServerError.catching { try await stream.startCapture() } }
        }
        let result = await Result { () async throws(WindowServerError) -> Value in
            try started.get()
            try WindowServerError.checkCancellation()
            let value = try await consume(CaptureStream(output: output))
            try WindowServerError.checkCancellation()
            return value
        }
        let recorded: (output: SCRecordingOutput, timeout: Duration, isStarted: Bool)? =
            switch (attached, started) {
            case (.failure, _): nil
            case (.success, .success): movie.map { movie in (movie.output, movie.timeout, true) }
            case (.success, .failure): movie.map { movie in (movie.output, movie.timeout, false) }
            }
        let teardown = await withTaskCancellationShield {
            await output.disconnect(from: stream, types: attachments.compactMap { attachment in attachment[case: \.success] }, receiving: receiving, movie: recorded)
        }
        let failures =
            switch result {
            case .success: teardown
            case .failure(let error): [error] + teardown.filter { $0 != error }
            }
        return switch WindowServerError(failures) {
        case nil: try result.get()
        case let failure?: throw failure
        }
    }
}

extension StreamedWindowFrame.Scope {
    fileprivate init(_ filter: SCContentFilter, showing sourceRect: CGRect) {
        let origin = filter.includedDisplays.first?.frame.origin ?? filter.contentRect.origin
        self =
            switch filter.style == .window ? filter.includedWindows.first : nil {
            case let window?: .window(window.windowID, initialBounds: window.frame)
            case nil: .region(sourceRect.isFiniteNonEmpty ? sourceRect.offsetBy(dx: origin.x, dy: origin.y) : filter.contentRect)
            }
    }
}
