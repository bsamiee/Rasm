internal import CasePathsCore
internal import Concurrency
public import CoreGraphics
public import CoreMedia
internal import Desktop
internal import Dispatch
internal import Encoding
internal import Foundation
internal import MemberwiseInit
internal import Processes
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
    private struct State {
        var signal: ThrowingStream<Void, WindowServerError>.Continuation?
        var failure: WindowServerError?
        var pending: CaptureStream.Change?
        var isMoving = false

        mutating func change(_ frame: StreamedWindowFrame?) -> ThrowingStream<Void, WindowServerError>.Continuation? {
            switch (signal, frame) {
            case (nil, _): return nil
            case (.some, let frame?):
                let dirty =
                    switch pending?.frame {
                    case let skipped? where skipped.bounds != frame.bounds: frame.bounds
                    default: (frame.dirtyBounds ?? frame.bounds).union(pending?.changed ?? .null)
                    }
                pending = CaptureStream.Change(frame: frame, changed: dirty, isSettled: false)
            case (.some, nil) where isMoving: pending = CaptureStream.Change(frame: pending?.frame, changed: pending?.changed, isSettled: true)
            case (.some, nil): return nil
            }
            isMoving = frame != nil
            return signal
        }
    }

    private let copier = StreamedWindowFrame.Copier()
    private let recordingStarted = Atomic(false)
    private let recorded = Deferred<Void, WindowServerError>()
    private let signals: ThrowingStream<Void, WindowServerError>
    private let state: Mutex<State>
    private let scope: StreamedWindowFrame.Scope
    private let sound: (@Sendable (CMSampleBuffer, SCStreamOutputType) -> Void)?

    init(scope: StreamedWindowFrame.Scope, sound: (@Sendable (CMSampleBuffer, SCStreamOutputType) -> Void)? = nil) {
        let (stream, signal) = ThrowingStream<Void, WindowServerError>.makeStream(bufferingPolicy: .bufferingNewest(1))
        (self.scope, self.sound, signals) = (scope, sound, stream)
        state = Mutex(State(signal: signal))
    }

    var changes: some AsyncSequence<CaptureStream.Change, WindowServerError> { signals.compactMap { [self] _ in state.withLock { held in held.pending.take() } } }

    // --- [SAMPLES]

    func receive(_ sample: CMSampleBuffer, of type: SCStreamOutputType, clock: CMClock? = nil) {
        let isRunning = state.withLock { $0.signal != nil }
        switch (isRunning, type) {
        case (true, .screen) where sample.isValid:
            switch ScreenFrameInfo(sample, clock: clock) {
            case let info?: receive(sample, info: info)
            case nil: ()
            }
        case (true, .audio), (true, .microphone): sound?(sample, type)
        default: ()
        }
    }

    private func receive(_ sample: CMSampleBuffer, info: ScreenFrameInfo) {
        switch (info.status, sample.dataReadiness) {
        case (.complete, .ready), (.started, .ready):
            do throws(WindowServerError) {
                let frame = try StreamedWindowFrame(sample, info: info, scope: scope, copier: copier)
                state.withLock { $0.change(frame) }?.yield(())
            } catch { finish(error) }
        case (.idle, _): state.withLock { $0.change(nil) }?.yield(())
        case (.blank, _), (.suspended, _), (.complete, _), (.started, _): state.withLock { $0.isMoving = false }
        case (.stopped, _): finish()
        @unknown default: ()
        }
    }

    func finish(_ failure: WindowServerError? = nil) {
        let signal = state.withLock { $0.signal.take() }
        signal?.yield(())
        signal?.finish(throwing: failure)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) { receive(sample, of: type, clock: stream.synchronizationClock) }

    func stream(_: SCStream, didStopWithError error: any Error) {
        let failure = (error as? SCStreamError)?.code == .userStopped ? nil : WindowServerError(error)
        state.withLock { held in held.failure = held.failure ?? failure }
        finish(failure)
    }

    // --- [RECORDING]

    func recordingOutputDidStartRecording(_: SCRecordingOutput) { recordingStarted.store(true, ordering: .releasing) }

    func recordingOutputDidFinishRecording(_: SCRecordingOutput) { recorded.resolve() }

    func recordingOutput(_: SCRecordingOutput, didFailWithError error: any Error) {
        let failure = WindowServerError(error)
        recorded.resolve(with: .failure(failure))
        finish(failure)
    }

    // --- [ENDING]

    func disconnect(from stream: SCStream, types: [SCStreamOutputType], receiving: DispatchQueue, movie: (output: SCRecordingOutput, timeout: Duration, isStarted: Bool)?) async -> [WindowServerError]
    {
        finish()
        let wasCapturing = stream.isCapturing
        let stopped = wasCapturing ? await stop(stream) : nil
        let began = movie?.isStarted == true || wasCapturing || recordingStarted.load(ordering: .acquiring)
        let remove = stopped != nil && stream.isCapturing || !began
        let removed = (remove ? movie : nil).flatMap { movie in failure { try stream.removeRecordingOutput(movie.output) } }
        let detached = types.compactMap { type in failure { try stream.removeStreamOutput(self, type: type) } }
        await withCheckedContinuation { (drained: CheckedContinuation<Void, Never>) in receiving.async { drained.resume() } }
        let written: WindowServerError? =
            switch movie {
            case let movie? where began || recorded.isResolved || recordingStarted.load(ordering: .acquiring): await failureToWrite(within: movie.timeout)
            default: nil
            }
        return ([stopped, removed, written, state.withLock(\.failure)].compactMap(\.self) + detached).reduce(into: []) { distinct, failure in distinct += distinct.contains(failure) ? [] : [failure] }
    }

    private func stop(_ stream: SCStream) async -> WindowServerError? {
        do {
            try await stream.stopCapture()
            return nil
        } catch let error as SCStreamError where error.code == .attemptToStopStreamState && !stream.isCapturing { return nil } catch { return WindowServerError(error) }
    }

    private func failureToWrite(within limit: Duration) async -> WindowServerError? {
        let result: Result<Void, WindowServerError>? =
            switch recorded.isResolved {
            case true: await recorded.outcome()
            case false: await Task.withDeadline(in: limit) { [recorded] in await recorded.outcome() }.flatMap(\.self)
            }
        return switch result {
        case .success?: nil
        case .failure(let failure)?: failure
        case nil: .unansweredMayHaveRun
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
        ownerPID: pid_t? = nil, sound: (@Sendable (CMSampleBuffer, SCStreamOutputType) -> Void)? = nil, prepare: (SCStream) throws(any Error) -> Void = { _ in },
        consume: (CaptureStream) async throws(WindowServerError) -> Value
    ) async throws(WindowServerError) -> Value {
        let owner = try ownerPID.map { pid throws(WindowServerError) in try WindowServerError.catching { try ProcessInstance(of: pid) } }
        let windows = try await turns.shareableContent().windows
        switch (owner?.hasExited, windows.first(where: { window in window.windowID == windowID && (ownerPID.map { window.owningApplication?.processID == $0 } ?? true) })) {
        case (true?, _): throw .noSuchProcess
        case (_, let window?):
            return try await stream(
                SCContentFilter(desktopIndependentWindow: window), configuration: configuration, recording: recording, turns: turns, sound: sound,
                prepare: { stream in
                    try prepare(stream)
                    switch owner?.hasExited {
                    case true?: throw WindowServerError.noSuchProcess
                    default: ()
                    }
                }, consume: consume)
        case (_, nil): throw .absent
        }
    }

    public static func stream<Value>(
        _ filter: SCContentFilter, configuration configured: SCStreamConfiguration? = nil, recording: CaptureStream.Recording? = nil, turns: CaptureTurns = .shared,
        sound: (@Sendable (CMSampleBuffer, SCStreamOutputType) -> Void)? = nil, prepare: (SCStream) throws(any Error) -> Void = { _ in },
        consume: (CaptureStream) async throws(WindowServerError) -> Value
    ) async throws(WindowServerError) -> Value {
        let configuration = configured ?? SCStreamConfiguration()
        switch (configured, fittedPixelSize(for: filter.contentRect, at: CGFloat(filter.pointPixelScale), longestSide: nil)) {
        case (nil, let size?): (configuration.width, configuration.height) = (size.width, size.height)
        case (nil, nil): throw WindowServerError(CGError.illegalArgument)
        case (.some, _): ()
        }
        let audio: [SCStreamOutputType] = (configuration.capturesAudio ? [.audio] : []) + (configuration.captureMicrophone ? [.microphone] : [])
        try WindowServerError.check(audio.isEmpty || sound != nil || recording != nil ? .success : .illegalArgument)
        let types: [SCStreamOutputType] = [.screen] + (sound == nil ? [] : audio)
        try WindowServerError.checkCancellation()
        let output = CaptureStreamOutput(scope: StreamedWindowFrame.Scope(filter, showing: configuration.sourceRect), sound: sound)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
        let receiving = DispatchQueue(label: String(reflecting: SCStream.self), qos: .userInteractive)
        let attachments = types.map { type in Result { try stream.addStreamOutput(output, type: type, sampleHandlerQueue: receiving) }.map { type } }
        let movie = recording.map { recording in (output: SCRecordingOutput(configuration: recording.configuration, delegate: output), timeout: recording.finishTimeout) }
        let attached: Result<Void, any Error> = Result {
            try attachments.forEach { attachment in _ = try attachment.get() }
            _ = try movie.map { movie in try stream.addRecordingOutput(movie.output) }
        }
        let started = await Result { () async throws(WindowServerError) in
            try WindowServerError.catching { try attached.get() }
            try await turns.take { () async throws(WindowServerError) in
                try WindowServerError.catching { try prepare(stream) }
                try WindowServerError.checkCancellation()
                switch (filter.style, filter.includedWindows.first) {
                case (.window, let target?):
                    switch ServerTransport.publicWindows(.ids([target.windowID])) {
                    case nil: throw .unanswered
                    case let records? where records.contains(where: { $0.id == target.windowID && $0.ownerPID == target.owningApplication?.processID && $0.bounds == target.frame }): break
                    default: throw .absent
                    }
                default: break
                }
                try await WindowServerError.catching { try await stream.startCapture() }
            }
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
            switch (filter.style, filter.includedWindows.first) {
            case (.window, let window?) where sourceRect.isFiniteNonEmpty:
                .window(window.windowID, initialBounds: sourceRect.offsetBy(dx: window.frame.minX, dy: window.frame.minY).intersection(window.frame))
            case (.window, let window?): .window(window.windowID, initialBounds: window.frame)
            default: .region(sourceRect.isFiniteNonEmpty ? sourceRect.offsetBy(dx: origin.x, dy: origin.y) : filter.contentRect)
            }
    }
}
