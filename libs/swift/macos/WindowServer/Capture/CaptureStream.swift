internal import Algorithms
internal import Concurrency
public import CoreGraphics
public import CoreMedia
internal import Desktop
public import Dispatch
internal import Encoding
internal import Foundation
internal import MemberwiseInit
internal import Processes
@unsafe @preconcurrency public import ScreenCaptureKit
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct CaptureStream: Sendable {
    public enum Activity: Sendable { case active, inactive, videoEffectStarted, videoEffectStopped }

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
        case filter(SCContentFilter, requiring: [SCWindow] = [])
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
        var requestedStop = false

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
    private let signals: SingleReader<ThrowingStream<Void, WindowServerError>>
    private let state: Mutex<State>
    private let activity: (@Sendable (CaptureStream.Activity) -> Void)?
    private let scope: StreamedWindowFrame.Scope
    private let sound: (@Sendable (CMSampleBuffer, SCStreamOutputType) -> Void)?

    init(scope: StreamedWindowFrame.Scope, activity: (@Sendable (CaptureStream.Activity) -> Void)? = nil, sound: (@Sendable (CMSampleBuffer, SCStreamOutputType) -> Void)? = nil) {
        let (stream, signal) = ThrowingStream<Void, WindowServerError>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.activity = activity
        (self.scope, self.sound, signals) = (scope, sound, stream.singleReader())
        state = Mutex(State(signal: signal))
    }

    var changes: some AsyncSequence<CaptureStream.Change, WindowServerError> { signals.compactMap { [self] _ in state.withLock { held in held.pending.take() } } }

    // --- [SAMPLES]

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) { receive(sample, of: type, clock: stream.synchronizationClock) }
    func streamDidBecomeActive(_: SCStream) { activity?(.active) }
    func streamDidBecomeInactive(_: SCStream) { activity?(.inactive) }
    func outputVideoEffectDidStart(for _: SCStream) { activity?(.videoEffectStarted) }
    func outputVideoEffectDidStop(for _: SCStream) { activity?(.videoEffectStopped) }

    func stream(_: SCStream, didStopWithError error: any Error) { finish((error as? SCStreamError)?.code == .userStopped ? nil : WindowServerError(error)) }

    func receive(_ sample: CMSampleBuffer, of type: SCStreamOutputType, clock: CMClock? = nil) {
        let valid = sample.isValid
        let info = type == .screen && valid ? ScreenFrameInfo(sample, clock: clock) : nil
        let active = valid && (type != .screen || info.map { $0.status != .stopped } == true)
        let running = state.withLock { held in
            held.observedStart = held.observedStart || active
            return held.signal != nil
        }
        switch (running ? type : nil, info) {
        case (.screen?, let info?) where (info.status == .complete || info.status == .started) && sample.dataReadiness == .ready:
            do throws(WindowServerError) { offer(try StreamedWindowFrame(sample, info: info, scope: scope, copier: copier)) } catch { finish(error) }
        case (.screen?, let info?) where info.status == .idle && sample.dataReadiness == .ready: offer(nil)
        case (.screen?, let info?) where info.status == .stopped: finish()
        case (.screen?, _): state.withLock { $0.isMoving = false }
        case (.audio?, _) where valid, (.microphone?, _) where valid: sound?(sample, type)
        case _: ()
        }
    }

    func finish(_ failure: WindowServerError? = nil) {
        let signal = state.withLock { held in
            held.failures.append(contentsOf: failure?.errors ?? [])
            return held.signal.take()
        }
        signal?.yield(())
        signal?.finish(throwing: failure)
    }

    private func offer(_ frame: StreamedWindowFrame?) {
        let damage = frame?.dirtyBounds
        let change = state.withLock { $0.change(frame, damage: damage) }
        extendLifetime(change?.displaced)
        change?.signal.yield(())
    }

    // --- [RECORDING]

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

    fileprivate func captureStarted() { state.withLock { $0.observedStart = true } }

    // --- [ENDING]

    func disconnect(
        from stream: SCStream, types: [SCStreamOutputType], receiving: DispatchSerialQueue, movie: (output: SCRecordingOutput, timeout: Duration)?, clock: some Clock<Duration> = SuspendingClock(),
        capturing: (SCStream) -> Bool = { $0.isCapturing }, stop: (SCStream) async -> WindowServerError? = CaptureStreamOutput.stopCapture
    ) async -> [WindowServerError] {
        defer { extendLifetime((self, stream, movie)) }
        finish()
        extendLifetime(state.withLock { $0.pending.take() })
        let shouldStop =
            capturing(stream)
            && state.withLock { state in
                state.observedStart = true
                return !exchange(&state.requestedStop, with: true)
            }
        let stopped = shouldStop ? await stop(stream) : nil
        let detached = types.compactMap { type in Result { try stream.removeStreamOutput(self, type: type) }.failure.map { WindowServerError($0) } }
        await Task(executorPreference: receiving) {}.value
        let remove = (stopped != nil && capturing(stream)) || !state.withLock(\.observedStart)
        let removed: WindowServerError? =
            switch (movie, remove) {
            case (let movie?, true): Result { try stream.removeRecordingOutput(movie.output) }.failure.map { WindowServerError($0) }
            case (.some, false), (nil, _): nil
            }
        let written: Result<Void, WindowServerError> =
            switch (movie, recorded.result) {
            case (.some, let completed?): completed
            case (let movie?, nil) where state.withLock(\.observedStart):
                await Task.withDeadline(in: movie.timeout, clock: clock) { [recorded] in await recorded.outcome() }.flatMap(\.self) ?? .failure(.unansweredMayHaveRun)
            case (.some, nil), (nil, _): .success(())
            }
        return [stopped, removed, written.failure].compactMap(\.self) + state.withLock(\.failures) + detached
    }

    private static func stopCapture(_ stream: SCStream) async -> WindowServerError? {
        do {
            try await stream.stopCapture()
            return nil
        } catch let error as SCStreamError where error.code == .attemptToStopStreamState && !stream.isCapturing { return nil } catch { return WindowServerError(error) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CaptureService {
    public static func stream<Value>(
        _ source: CaptureStream.Source, configuration configured: SCStreamConfiguration? = nil, recording: CaptureStream.Recording? = nil, scheduler: CaptureScheduler = .shared,
        activity: (@Sendable (CaptureStream.Activity) -> Void)? = nil, receivingOn queue: DispatchSerialQueue? = nil, sound: (@Sendable (CMSampleBuffer, SCStreamOutputType) -> Void)? = nil,
        prepare: (SCStream) throws(any Error) -> Void = { _ in }, started: (SCStream, SCRecordingOutput?) async throws(any Error) -> Void = { _, _ in },
        consume: (CaptureStream) async throws(WindowServerError) -> Value
    ) async throws(WindowServerError) -> Value {
        let (filter, windows, owners, region) = try await selection(of: source, scheduler: scheduler)
        let configuration =
            switch configured {
            case let supplied?: supplied
            case nil: try filter.streamConfiguration()
            }
        let audio: [SCStreamOutputType] = (configuration.capturesAudio ? [.audio] : []) + (configuration.captureMicrophone ? [.microphone] : [])
        try WindowServerError.require(audio.isEmpty || sound != nil || recording != nil, .init(CGError.illegalArgument))
        try WindowServerError.checkCancellation()
        let scope: StreamedWindowFrame.Scope =
            switch region {
            case .window(let window): .window(window.windowID, initialBounds: window.frame)
            case .display(let display): .region(configuration.sourceRect.isFiniteNonEmpty ? configuration.sourceRect.offsetBy(dx: display.minX, dy: display.minY) : filter.contentRect)
            }
        let output = CaptureStreamOutput(scope: scope, activity: activity, sound: sound)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
        let receiving = queue ?? DispatchSerialQueue(label: String(reflecting: SCStream.self), qos: .userInteractive)
        var attached: [SCStreamOutputType] = []
        var movie: (output: SCRecordingOutput, timeout: Duration)?
        let result = await Result { () async throws(WindowServerError) -> Value in
            try ([SCStreamOutputType.screen] + (sound == nil ? [] : audio)).forEach { type throws(WindowServerError) in
                try WindowServerError.checkCancellation()
                try WindowServerError.catching { try stream.addStreamOutput(output, type: type, sampleHandlerQueue: receiving) }
                attached.append(type)
            }
            movie = try recording.map { recording throws(WindowServerError) in
                try WindowServerError.checkCancellation()
                let file = SCRecordingOutput(configuration: recording.configuration, delegate: output)
                try WindowServerError.catching { try stream.addRecordingOutput(file) }
                return (file, recording.finishTimeout)
            }
            try await scheduler.withCapture { () async throws(WindowServerError) in
                try WindowServerError.checkCancellation()
                try WindowServerError.catching { try prepare(stream) }
                try WindowServerError.checkCancellation()
                try requireCurrent(windows, owners: owners)
                try await WindowServerError.catching { try await stream.startCapture() }
                output.captureStarted()
            }
            try WindowServerError.checkCancellation()
            try await WindowServerError.catching { try await started(stream, movie?.output) }
            let value = try await consume(CaptureStream(output: output))
            try WindowServerError.checkCancellation()
            return value
        }
        let teardown = await withTaskCancellationShield { await output.disconnect(from: stream, types: attached, receiving: receiving, movie: movie) }.flatMap(\.errors)
        let outcome = result.flatMap { Task.isCancelled ? .failure(.cancelled) : .success($0) }
        let reported = outcome.failure?.errors ?? []
        let failures = teardown.indexed().compactMap { index, failure -> WindowServerError? in reported.contains(failure) || teardown[..<index].contains(failure) ? nil : failure }
        return try outcome.joined(with: WindowServerError(failures))
    }

    static func selection(
        of source: CaptureStream.Source, scheduler: CaptureScheduler
    ) async throws(WindowServerError) -> (filter: SCContentFilter, windows: [SCWindow], owners: [ProcessInstance], region: Shot.Source) {
        try WindowServerError.checkCancellation()
        switch source {
        case .filter(let filter, let required):
            let (windows, applications, region) = try filter.captureSelection(requiring: required)
            let pids = try windows.map { window throws(WindowServerError) in try WindowServerError.require(window.owningApplication?.processID, or: .absent) }
            return (filter, windows, try chain(pids, applications).uniqued().map(ServerTransport.live.processInstance), region)
        case .window(let id, let ownerPID):
            let listed = try WindowServerError.require(ownerPID == nil ? ServerTransport.publicWindows(.ids([id])) : [], or: .unanswered)
            let pid = try WindowServerError.require(ownerPID ?? listed.first { $0.id == id }?.ownerPID, or: .absent)
            let owner = try ServerTransport.live.processInstance(pid)
            let content = try await Screen(scheduler.shareableContent())
            try owner.requireLiving()
            let window = try WindowServerError.require(content.window(id, ownedBy: pid), or: .absent)
            return (SCContentFilter(desktopIndependentWindow: window), [window], [owner], .window(window))
        }
    }

    static func requireCurrent(_ windows: [SCWindow], owners: [ProcessInstance]) throws(WindowServerError) {
        try owners.forEach { owner throws(WindowServerError) in try owner.requireLiving() }
        let ids = windows.captureIDs
        let current = try WindowServerError.require(ids.isEmpty ? [] : ServerTransport.publicWindows(.ids(ids)), or: .unanswered).keyed(by: \.id) { _, first, _ in first }
        try windows.requireCurrent { current[$0] }
    }
}

extension SCContentFilter {
    package func streamConfiguration(for frame: CGRect? = nil, longestSide: Int? = nil) throws(WindowServerError) -> SCStreamConfiguration {
        let size = try WindowServerError.require(fittedPixelSize(for: frame ?? contentRect, at: CGFloat(pointPixelScale), longestSide: longestSide), or: .init(CGError.illegalArgument))
        let configuration = SCStreamConfiguration()
        (configuration.width, configuration.height) = (size.width, size.height)
        return configuration
    }
}
