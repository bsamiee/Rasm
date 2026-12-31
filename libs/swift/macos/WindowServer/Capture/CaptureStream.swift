internal import Algorithms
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

        func following(_ skipped: Self?) -> Self {
            let damage: CGRect? =
                switch (frame, skipped?.frame) {
                case (nil, _): skipped?.changed
                case (let frame?, let prior?) where prior.bounds != frame.bounds: frame.bounds
                case (let frame?, _): (changed ?? frame.bounds).union(skipped?.changed ?? .null)
                }
            return Self(frame: frame ?? skipped?.frame, changed: damage, isSettled: isSettled)
        }
    }

    public enum Source: ~Sendable {
        case window(CGWindowID, ownerPID: pid_t? = nil)
        case filter(SCContentFilter)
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
        var failures: [WindowServerError] = []
        var pending: CaptureStream.Change?
        var isMoving = false
        var observedStart = false

        mutating func change(_ frame: StreamedWindowFrame?, damage: CGRect?) -> (signal: ThrowingStream<Void, WindowServerError>.Continuation, displaced: StreamedWindowFrame?)? {
            let receiving = frame != nil || isMoving ? signal : nil
            return receiving.map { signal in
                let previous = pending.take()
                isMoving = frame != nil
                pending = CaptureStream.Change(frame: frame, changed: damage, isSettled: !isMoving).following(previous)
                return (signal, previous?.frame)
            }
        }
    }

    private let copier = StreamedWindowFrame.Copier()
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
        let valid = sample.isValid
        let info = type == .screen && valid ? ScreenFrameInfo(sample, clock: clock) : nil
        let active = valid && (type != .screen || info.map { $0.status != .stopped } == true)
        let isRunning = state.withLock { held in
            held.observedStart = held.observedStart || active
            return held.signal != nil
        }
        switch (isRunning ? type : nil, info) {
        case (.screen?, let info?): receive(sample, info: info)
        case (.screen?, nil): state.withLock { $0.isMoving = false }
        case (.audio?, _), (.microphone?, _): sound?(sample, type)
        default: ()
        }
    }

    private func receive(_ sample: CMSampleBuffer, info: ScreenFrameInfo) {
        switch (info.status, sample.dataReadiness) {
        case (.complete, .ready), (.started, .ready):
            do throws(WindowServerError) {
                let frame = try StreamedWindowFrame(sample, info: info, scope: scope, copier: copier)
                offer(frame)
            } catch { finish(error) }
        case (.idle, .ready): offer(nil)
        case (.stopped, _): finish()
        default: state.withLock { $0.isMoving = false }
        }
    }

    private func offer(_ frame: StreamedWindowFrame?) {
        let damage = frame?.dirtyBounds
        let change = state.withLock { $0.change(frame, damage: damage) }
        extendLifetime(change?.displaced)
        change?.signal.yield(())
    }

    func finish(_ failure: WindowServerError? = nil) {
        let signal = state.withLock { held in
            held.failures.append(contentsOf: [failure].compactMap(\.self).filter { !held.failures.contains($0) })
            return held.signal.take()
        }
        signal?.yield(())
        signal?.finish(throwing: failure)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) { receive(sample, of: type, clock: stream.synchronizationClock) }

    func stream(_: SCStream, didStopWithError error: any Error) {
        finish((error as? SCStreamError)?.code == .userStopped ? nil : WindowServerError(error))
    }

    // --- [RECORDING]

    fileprivate func captureStarted() { state.withLock { $0.observedStart = true } }

    func recordingOutputDidStartRecording(_: SCRecordingOutput) { captureStarted() }

    func recordingOutputDidFinishRecording(_: SCRecordingOutput) {
        captureStarted()
        recorded.resolve()
    }

    func recordingOutput(_: SCRecordingOutput, didFailWithError error: any Error) {
        let failure = WindowServerError(error)
        recorded.resolve(with: .failure(failure))
        finish(failure)
    }

    // --- [ENDING]

    func disconnect(from stream: SCStream, types: [SCStreamOutputType], receiving: DispatchQueue, movie: (output: SCRecordingOutput, timeout: Duration)?) async -> [WindowServerError]
    {
        defer { extendLifetime((self, stream, movie)) }
        finish()
        let stopped = stream.isCapturing ? await stop(stream) : nil
        let detached = types.compactMap { type in
            WindowServerError.failure { () throws(WindowServerError) in try WindowServerError.catching { try stream.removeStreamOutput(self, type: type) } }
        }
        await withCheckedContinuation { (drained: CheckedContinuation<Void, Never>) in receiving.async { drained.resume() } }
        let remove = (stopped != nil && stream.isCapturing) || !state.withLock(\.observedStart)
        let removed = WindowServerError.failure { () throws(WindowServerError) in
            try WindowServerError.catching { try (remove ? movie : nil).map { movie in try stream.removeRecordingOutput(movie.output) } }
        }
        let written: WindowServerError? =
            switch movie {
            case let movie?: await failureToWrite(within: movie.timeout)
            case nil: nil
            }
        return [stopped, removed, written].compactMap(\.self) + state.withLock(\.failures) + detached
    }

    private func stop(_ stream: SCStream) async -> WindowServerError? {
        captureStarted()
        do {
            try await stream.stopCapture()
            return nil
        } catch let error as SCStreamError where error.code == .attemptToStopStreamState && !stream.isCapturing { return nil } catch { return WindowServerError(error) }
    }

    private func failureToWrite(within limit: Duration) async -> WindowServerError? {
        let result: Result<Void, WindowServerError>?
        switch recorded.result {
        case let completed?: result = completed
        case nil where state.withLock(\.observedStart):
            result = await Task.withDeadline(in: limit) { [recorded] in await recorded.outcome() }.flatMap(\.self)
        case nil: return nil
        }
        return switch result {
        case .success?: nil
        case .failure(let failure)?: failure
        case nil: .unansweredMayHaveRun
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CaptureService {
    public static func stream<Value>(
        _ source: CaptureStream.Source, configuration configured: SCStreamConfiguration? = nil, recording: CaptureStream.Recording? = nil, turns: CaptureTurns = .shared,
        sound: (@Sendable (CMSampleBuffer, SCStreamOutputType) -> Void)? = nil, prepare: (SCStream) throws(any Error) -> Void = { _ in },
        consume: (CaptureStream) async throws(WindowServerError) -> Value
    ) async throws(WindowServerError) -> Value {
        let (filter, windows, owners, region) = try await selection(of: source, turns: turns)
        let configuration =
            switch configured {
            case let supplied?: supplied
            case nil: try fitting(filter)
            }
        let audio: [SCStreamOutputType] = (configuration.capturesAudio ? [.audio] : []) + (configuration.captureMicrophone ? [.microphone] : [])
        try WindowServerError.require(audio.isEmpty || sound != nil || recording != nil, .init(CGError.illegalArgument))
        try WindowServerError.checkCancellation()
        let scope: StreamedWindowFrame.Scope =
            switch region {
            case .window(let window): .window(window.windowID, initialBounds: window.frame)
            case .display(let display):
                .region(configuration.sourceRect.isFiniteNonEmpty ? configuration.sourceRect.offsetBy(dx: display.minX, dy: display.minY) : filter.contentRect)
            }
        let output = CaptureStreamOutput(scope: scope, sound: sound)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
        let receiving = DispatchQueue(label: String(reflecting: SCStream.self), qos: .userInteractive)
        var attached: [SCStreamOutputType] = []
        var movie: (output: SCRecordingOutput, timeout: Duration)?
        let result = await Result { () async throws(WindowServerError) -> Value in
            try ([SCStreamOutputType.screen] + (sound == nil ? [] : audio)).forEach { type throws(WindowServerError) in
                try WindowServerError.checkCancellation()
                try WindowServerError.catching { try stream.addStreamOutput(output, type: type, sampleHandlerQueue: receiving) }
                attached.append(type)
            }
            switch recording {
            case let recording?:
                try WindowServerError.checkCancellation()
                let file = SCRecordingOutput(configuration: recording.configuration, delegate: output)
                try WindowServerError.catching { try stream.addRecordingOutput(file) }
                movie = (file, recording.finishTimeout)
            case nil: break
            }
            try await turns.take { () async throws(WindowServerError) in
                try WindowServerError.checkCancellation()
                try WindowServerError.catching { try prepare(stream) }
                try WindowServerError.checkCancellation()
                try requireCurrent(windows, owners: owners)
                try await WindowServerError.catching { try await stream.startCapture() }
                output.captureStarted()
            }
            try WindowServerError.checkCancellation()
            let value = try await consume(CaptureStream(output: output))
            try WindowServerError.checkCancellation()
            return value
        }
        let teardown = await withTaskCancellationShield {
            await output.disconnect(from: stream, types: attached, receiving: receiving, movie: movie)
        }.flatMap(\.errors)
        let outcome = result.flatMap { Task.isCancelled ? .failure(.cancelled) : .success($0) }
        let reported = outcome[case: \.failure]?.errors ?? []
        let failures = teardown.reduce(into: [WindowServerError]()) { distinct, error in distinct += reported.contains(error) || distinct.contains(error) ? [] : [error] }
        return try outcome.joined(with: WindowServerError(failures))
    }

    // --- [STARTUP]

    private static func selection(
        of source: CaptureStream.Source, turns: CaptureTurns
    ) async throws(WindowServerError) -> (filter: SCContentFilter, windows: [SCWindow], owners: [ProcessInstance], region: Shot.Source) {
        try WindowServerError.checkCancellation()
        switch source {
        case .filter(let filter):
            let (windows, region) = try filter.captureSelection
            let pids = try windows.map { window throws(WindowServerError) in try WindowServerError.require(window.owningApplication?.processID, or: .absent) }
            return (filter, windows, try pids.uniqued().map(ServerTransport.live.processInstance), region)
        case .window(let id, let ownerPID):
            let listed = try WindowServerError.require(ownerPID == nil ? ServerTransport.publicWindows(.ids([id])) : [], or: .unanswered)
            let pid = try WindowServerError.require(ownerPID ?? listed.first { $0.id == id }?.ownerPID, or: .absent)
            let owner = try ServerTransport.live.processInstance(pid)
            let content = try await Shot.Screen(turns.shareableContent())
            try owner.requireLiving()
            let window = try WindowServerError.require(content.window(id, ownedBy: pid), or: .absent)
            return (SCContentFilter(desktopIndependentWindow: window), [window], [owner], .window(window))
        }
    }

    private static func requireCurrent(_ windows: [SCWindow], owners: [ProcessInstance]) throws(WindowServerError) {
        try owners.forEach { owner throws(WindowServerError) in try owner.requireLiving() }
        let ids = Array(windows.map(\.windowID).uniqued())
        let current = try WindowServerError.require(ids.isEmpty ? [] : ServerTransport.publicWindows(.ids(ids)), or: .unanswered).keyed(by: \.id) { _, first, _ in first }
        try WindowServerError.require(windows.allSatisfy { current[$0.windowID]?.matches($0) == true }, .absent)
        try WindowServerError.checkCancellation()
    }

    private static func fitting(_ filter: SCContentFilter) throws(WindowServerError) -> SCStreamConfiguration {
        let size = try WindowServerError.require(fittedPixelSize(for: filter.contentRect, at: CGFloat(filter.pointPixelScale), longestSide: nil), or: .init(CGError.illegalArgument))
        let configuration = SCStreamConfiguration()
        (configuration.width, configuration.height) = (size.width, size.height)
        return configuration
    }
}
