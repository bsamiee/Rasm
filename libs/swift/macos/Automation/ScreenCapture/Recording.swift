internal import AVFoundation
internal import Algorithms
internal import Applications
internal import CasePathsCore
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CoreMedia
internal import Desktop
internal import Encoding
public import Foundation
internal import Processes
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import Synchronization
internal import UniformTypeIdentifiers
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

public enum Recording: Sendable {
    // --- [OPTIONS]

    public enum Unrecorded: Sendable {
        case run
        case skip
    }

    public struct KeyFrameLimit: RawRepresentable, Decodable, Sendable {
        public let rawValue: Int

        public init?(rawValue: Int) {
            switch rawValue {
            case 1...: self.rawValue = rawValue
            default: return nil
            }
        }
    }

    public struct Options: Decodable, Sendable {
        public let source: Capture.Source
        public let longestSide: Capture.LongestSide?
        public let keyFrameLimit: KeyFrameLimit
        public let movie: URL?

        public init(source: Capture.Source, keyFrameLimit: KeyFrameLimit, longestSide: Capture.LongestSide? = nil, movie: URL? = nil) {
            (self.source, self.keyFrameLimit, self.longestSide, self.movie) = (source, keyFrameLimit, longestSide, movie)
        }
    }

    // --- [KEY_FRAME]

    public struct KeyFrame: Encodable, Sendable {
        @TaggedEncodable enum Marker: Sendable {
            case step(index: Int, at: Date)
            case event(InstanceEvent)

            var at: Date {
                switch self {
                case .step(_, let at): at
                case .event(let event): event.at
                }
            }
        }

        private enum CodingKeys: CodingKey {
            case at
            case changed
            case markers
        }

        public let at: Date
        public let changed: CGRect?
        public let screenshot: Capture
        let markers: [Marker]

        public func encode(to encoder: any Encoder) throws(EncodingError) {
            try screenshot.encode(to: encoder)
            try EncodingError.converting(self, at: encoder.codingPath) {
                var fields = encoder.container(keyedBy: CodingKeys.self)
                try fields.encode(at, forKey: .at)
                try fields.encodeIfPresent(changed, forKey: .changed)
                try fields.encode(markers, forKey: .markers)
            }
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private final class CaptureStreamDelegate: NSObject, SCStreamDelegate, SCStreamOutput, SCRecordingOutputDelegate, Sendable {
    // --- [TYPES]

    struct Sample: Sendable {
        let frame: StreamedWindowFrame
        let at: Date
        var changed: CGRect

        var bounds: CGRect { frame.bounds }
    }

    struct Arrival: Sendable {
        var sample: Sample?
        var settled = false
    }

    private enum Phase: Sendable {
        case capturing
        case ended(AutomationError?)
    }

    private struct State: Sendable {
        var arrival: Arrival?
        var lastSampleAt: Date?
        var markers: [Recording.KeyFrame.Marker] = []
        var phase = Phase.capturing
    }

    // --- [STATE]

    let recordingDone = AsyncStream<Result<Void, AutomationError>>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let recordingStarted = Atomic(false)
    private let updates = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let stopped = AsyncStream<AutomationError>.makeStream(bufferingPolicy: .bufferingOldest(1))
    private let state = Mutex(State())
    private let receiver: StreamedWindowFrame.Receiver
    private let anchor = (date: Date.now, time: CMClock.hostTimeClock.time)

    var arrivals: some AsyncSequence<Arrival, Never> { updates.stream.compactMap { [self] _ in state.withLock { held in held.arrival.take() } } }

    var time: Date { date(of: CMClock.hostTimeClock.time) }

    var failure: AutomationError? {
        state.withLock { held in
            switch held.phase {
            case .capturing: nil
            case .ended(let failure): failure
            }
        }
    }

    var markers: [Recording.KeyFrame.Marker] { state.withLock(\.markers) }

    // --- [LIFETIME]

    init(scope: StreamedWindowFrame.Scope) { receiver = StreamedWindowFrame.Receiver(scope: scope) }

    func mark(_ marker: Recording.KeyFrame.Marker) {
        state.withLock { held in
            switch held.phase {
            case .capturing: held.markers.append(marker)
            case .ended: ()
            }
        }
    }

    func finishFrames(failing failure: AutomationError? = nil) {
        state.withLock { held in
            switch (held.phase, failure) {
            case (.ended(.some), _), (.ended(nil), nil): ()
            case (.capturing, nil):
                held.phase = .ended(nil)
                updates.continuation.finish()
            case (_, let failure?):
                held.phase = .ended(failure)
                held.arrival = nil
                stopped.continuation.yield(failure)
                stopped.continuation.finish()
                updates.continuation.finish()
            }
        }
    }

    func waitForFailure() async -> AutomationError? { await stopped.stream.first { _ in true } }

    // --- [DELEGATE]

    func stream(_: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        switch (type, ScreenFrameInfo(sample)) {
        case (.screen, let info?) where info.status == .complete || info.status == .started:
            do throws(WindowServerError) { publish(try receiver.frame(sample, info: info)) } catch { finishFrames(failing: AutomationError(error)) }
        case (.screen, let info?) where info.status == .idle || info.status == .blank || info.status == .suspended:
            state.withLock { held in
                switch held.phase {
                case .capturing:
                    held.arrival = Arrival(sample: held.arrival?.sample, settled: true)
                    updates.continuation.yield(())
                case .ended: ()
                }
            }
        default: ()
        }
    }

    func stream(_: SCStream, didStopWithError error: any Error) { finishFrames(failing: AutomationError(Self.reason(stopping: error))) }

    func recordingOutputDidStartRecording(_: SCRecordingOutput) { recordingStarted.store(true, ordering: .releasing) }

    func recordingOutputDidFinishRecording(_: SCRecordingOutput) {
        recordingDone.continuation.yield(.success(()))
        recordingDone.continuation.finish()
    }

    func recordingOutput(_: SCRecordingOutput, didFailWithError error: any Error) {
        let failure = AutomationError(.foundation(error as NSError))
        finishFrames(failing: failure)
        recordingDone.continuation.yield(.failure(failure))
        recordingDone.continuation.finish()
    }

    static func reason(stopping error: any Error) -> AutomationError.Reason {
        switch error {
        case SCStreamError.userStopped: .cancelled
        default: .foundation(error as NSError)
        }
    }

    private func publish(_ frame: StreamedWindowFrame) {
        let displayed = frame.info?.displayTime.map(CMClock.convertSystemUnitsToHostTime)
        let observed = date(of: displayed ?? CMClock.hostTimeClock.time)
        let dirty = frame.dirtyBounds ?? frame.bounds
        state.withLock { held in
            switch held.phase {
            case .capturing:
                let previous = held.arrival?.sample
                let changed = previous.map { sample in sample.bounds == frame.bounds ? dirty.union(sample.changed) : frame.bounds } ?? dirty
                let at = max(observed, held.lastSampleAt ?? observed)
                held.lastSampleAt = at
                held.arrival = Arrival(sample: Sample(frame: frame, at: at, changed: changed), settled: held.arrival?.settled ?? false)
                updates.continuation.yield(())
            case .ended: ()
            }
        }
    }

    private func date(of time: CMTime) -> Date {
        let elapsed = (time - anchor.time).seconds
        return anchor.date.addingTimeInterval(elapsed.isFinite ? elapsed : 0)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private struct RecordedFrame: Sendable {
    let image: CGImage
    let at: Date
    let bounds: CGRect
    let changed: CGRect?

    init(_ sample: CaptureStreamDelegate.Sample) throws(AutomationError) {
        let raster = sample.frame.image
        let space = raster.colorSpace.flatMap { space in space.model == .rgb && space.supportsOutput ? space : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)
        switch CapturePlan.imageContext.createCGImage(raster, from: raster.extent, format: .RGBA8, colorSpace: space, deferred: false) {
        case let image?:
            self.image = image
            at = sample.at
            bounds = sample.bounds
            changed = sample.changed.intersection(sample.bounds)
        case nil: throw .init(.absent)
        }
    }

    init(image: CGImage, at: Date, bounds: CGRect, changed: CGRect?) { (self.image, self.at, self.bounds, self.changed) = (image, at, bounds, changed) }
}

private struct Selection: Sendable {
    let windows: [CGWindowID]
    let document: URL?
    let limit: Int
    var kept: [RecordedFrame]
    var pending: CaptureStreamDelegate.Sample?
    var markers: [Recording.KeyFrame.Marker] = []

    mutating func take(_ arrival: CaptureStreamDelegate.Arrival) throws(AutomationError) {
        switch arrival.sample {
        case var sample?:
            sample.changed = pending.map { previous in previous.bounds == sample.bounds ? sample.changed.union(previous.changed).intersection(sample.bounds) : sample.bounds } ?? sample.changed
            pending = sample
        case nil: ()
        }
        let settled = arrival.settled ? pending.take() : nil
        try retain(settled)
    }

    mutating func retain(_ sample: CaptureStreamDelegate.Sample?) throws(AutomationError) {
        switch try sample.map(RecordedFrame.init) {
        case nil: ()
        case let frame? where kept.count < limit: kept.append(frame)
        case let frame?:
            kept.append(frame)
            let eligible = kept.indices.dropFirst(limit > 1 ? 1 : 0).dropLast()
            let index =
                eligible.min { first, second in
                    let a = kept[first].changed ?? .zero
                    let b = kept[second].changed ?? .zero
                    return a.width * a.height < b.width * b.height
                } ?? kept.startIndex
            let previous = kept.remove(at: index)
            let next = kept[index]
            let dirty = previous.bounds == next.bounds ? (previous.changed ?? .null).union(next.changed ?? .null).intersection(next.bounds) : next.bounds
            kept[index] = RecordedFrame(image: next.image, at: next.at, bounds: next.bounds, changed: dirty.isEmpty ? nil : dirty)
        }
    }

    func frames(activation: ApplicationSession.ActivationState?) -> [Recording.KeyFrame] {
        let owners = Dictionary(grouping: markers.sorted { first, second in first.at < second.at }) { marker in max(kept.partitioningIndex { shown in shown.at > marker.at } - 1, kept.startIndex) }
        return kept.indexed().map { index, shown in
            let pixel = CGAffineTransform(scaleX: CGFloat(shown.image.width) / shown.bounds.width, y: CGFloat(shown.image.height) / shown.bounds.height).translatedBy(
                x: -shown.bounds.minX, y: -shown.bounds.minY)
            let region =
                (index == kept.indices.last ? nil : shown.changed).map { change in
                    change.applying(pixel).integral.intersection(CGRect(x: 0, y: 0, width: shown.image.width, height: shown.image.height))
                } ?? .null
            let (image, frame) = shown.image.cropping(to: region).map { image in (image, region.applying(pixel.inverted())) } ?? (shown.image, shown.bounds)
            return Recording.KeyFrame(
                at: shown.at, changed: shown.changed, screenshot: Capture(image: image, frame: frame, windows: windows, document: document, activation: index == kept.startIndex ? activation : nil),
                markers: owners[index] ?? [])
        }
    }
}

extension ApplicationSession {
    public func record<Value: Sendable>(
        _ options: Recording.Options, unrecorded: Recording.Unrecorded = .skip, run: @escaping @Sendable (@escaping @Sendable (Int) -> Void) async throws(AutomationError) -> Value
    ) async -> (value: Result<Value, AutomationError>, frames: Result<[Recording.KeyFrame], AutomationError>, restored: AutomationError?) {
        let ran = Mutex<Result<Value, AutomationError>?>(nil)
        let pid = instance.process.pid
        let documents = self.documents()
        let recorded = await Result { () async throws(AutomationError) in
            try requireOpen()
            try LoginSession.require()
            return try await Capture.granted { () async throws(AutomationError) in
                try await presenting(options.source[case: \.element].map { ref in [ref] } ?? [], foreground: nil) { _ async -> Result<Selection, AutomationError> in
                    await Result { () async throws(AutomationError) -> Selection in
                        let requested = options.source[case: \.windows].map { numbers in Array(numbers.uniqued()) }
                        let independent = requested?.count == 1
                        let content = try await CapturePlan.shareable(onScreenWindowsOnly: !independent)
                        let plans: [CapturePlan] =
                            switch requested {
                            case .some: []
                            case nil: try await capturePlan(options.source, showing: false, content: content).map { plan throws(AutomationError) in try plan.get() }
                            }
                        let windows = requested ?? Array(plans.flatMap(\.windows).uniqued())
                        let label = "\(SCStream.self) of \(windows.map { number in "window \(number)" }.formatted(.list(type: .and)))"
                        let wanted = Set(windows)
                        let owners = Dictionary(plans.flatMap { plan in plan.windows.map { number in (number, plan.ownerPID) } }) { first, _ in first }
                        let selected = content.windows.filter { window in wanted.contains(window.windowID) && window.owningApplication?.processID == (owners[window.windowID] ?? pid) }
                        let area = (requested == nil ? plans.map(\.frame) : selected.map(\.frame)).reduce(CGRect.null) { joint, frame in joint.union(frame) }
                        let displays = content.displays.filter { display in display.frame.intersects(area) }
                        let (filter, scope, origin): (SCContentFilter, StreamedWindowFrame.Scope, CGPoint?) =
                            switch (selected.first, selected.count == wanted.count, independent, displays.first, displays.count) {
                            case (nil, _, _, _, _), (_, false, _, _, _): throw .init(.absent)
                            case (let window?, true, true, _, _): (SCContentFilter(desktopIndependentWindow: window), .window(window.windowID, initialBounds: window.frame), nil)
                            case (_, true, false, nil, _): throw .init(.outsideDisplays)
                            case (_, true, false, let display?, 1): (SCContentFilter(display: display, including: selected), .region(area.intersection(display.frame)), display.frame.origin)
                            case (_, true, false, .some, _): throw .init(.spansDisplays)
                            }
                        let shown = scope.bounds(for: nil)
                        let size =
                            switch fittedPixelSize(for: shown, at: CGFloat(filter.pointPixelScale), longestSide: options.longestSide?.rawValue) {
                            case let size?: size
                            case nil: throw AutomationError(CGError.illegalArgument)
                            }
                        let configuration = SCStreamConfiguration()
                        configuration.width = size.width
                        configuration.height = size.height
                        configuration.showsCursor = false
                        configuration.includeChildWindows = false
                        switch origin {
                        case let origin?:
                            configuration.sourceRect = shown.offsetBy(dx: -origin.x, dy: -origin.y)
                            configuration.ignoreShadowsDisplay = true
                        case nil: configuration.ignoreShadowsSingleWindow = true
                        }
                        let output = CaptureStreamDelegate(scope: scope)
                        let recorder = try options.movie.map { url throws(AutomationError) in
                            let file = SCRecordingOutputConfiguration()
                            let type = UTType(filenameExtension: url.pathExtension)
                            file.outputURL = url
                            file.outputFileType =
                                switch file.availableOutputFileTypes.first(where: { available in UTType(available.rawValue) == type }) {
                                case let available?: available
                                case nil: throw .init(.noEncoder(url, supportedTypes: file.availableOutputFileTypes.compactMap { available in UTType(available.rawValue) }))
                                }
                            return SCRecordingOutput(configuration: file, delegate: output)
                        }
                        return try await SCStream(filter: filter, configuration: configuration, delegate: output).capturing(output, recording: recorder, within: policy.recordingTimeout, label: label)
                        { opening async throws(AutomationError) -> Selection in
                            try await Task.race(
                                { () async throws(AutomationError) -> Selection in
                                    try AutomationError.checkCancellation()
                                    let events = self.live.stream().compactMap(\.event).filter(\.isPushed)
                                    async let _ = events.forEach { event in output.mark(.event(event)) }
                                    async let selected = Result { () async throws(AutomationError) -> Selection in
                                        let first = RecordedFrame(image: opening.image, at: opening.at, bounds: opening.bounds, changed: nil)
                                        let initial = Selection(windows: windows, document: windows.firstNonNil { documents[$0] }, limit: options.keyFrameLimit.rawValue, kept: [first])
                                        let folded = await output.arrivals.reduce(into: Result<Selection, AutomationError>.success(initial)) { held, arrival in
                                            held = held.flatMap { selection in
                                                Result { () throws(AutomationError) -> Selection in
                                                    var next = selection
                                                    try next.take(arrival)
                                                    return next
                                                }
                                            }
                                            switch held {
                                            case .success: ()
                                            case .failure(let failure): output.finishFrames(failing: failure)
                                            }
                                        }
                                        return try folded.get()
                                    }
                                    try AutomationError.checkCancellation()
                                    let outcome = await Result { () async throws(AutomationError) -> Value in
                                        try await run { [weak receiver = output] index in receiver.map { output in output.mark(.step(index: index, at: output.time)) } }
                                    }
                                    ran.withLock { held in held = outcome }
                                    output.finishFrames()
                                    var selection = try await selected.get()
                                    selection.markers = output.markers
                                    let pending = selection.pending.take()
                                    try selection.retain(pending)
                                    return selection
                                }, until: { await output.waitForFailure().map(Result.failure) })
                        }
                    }
                }
            }
        }
        let (frames, restored): (Result<[Recording.KeyFrame], AutomationError>, AutomationError?) =
            switch recorded {
            case .success(let recording): (recording.value.map { selection in selection.frames(activation: recording.activation) }, recording.restored)
            case .failure(let failure): (.failure(failure), nil)
            }
        let attempted: Result<Value, AutomationError>? =
            switch (ran.withLock({ held in held }), unrecorded) {
            case (let outcome?, _): outcome
            case (nil, .run) where !Task.isCancelled && frames[case: \.failure]?.reason != .cancelled: await Result { () async throws(AutomationError) -> Value in try await run { _ in } }
            case (nil, _): nil
            }
        let value: Result<Value, AutomationError> =
            switch (attempted, frames) {
            case (.failure(let failure), .failure(let streamFailure)): .failure(.init(.attempts([failure, streamFailure])))
            case (let outcome?, _): outcome
            case (nil, .failure(let failure)): .failure(failure)
            case (nil, .success): .failure(.init(.absent))
            }
        return (value, frames, restored)
    }
}

extension SCStream {
    fileprivate func capturing<Value: Sendable>(
        _ output: CaptureStreamDelegate, recording recorder: SCRecordingOutput?, within bound: Duration, label: String, _ body: @Sendable (RecordedFrame) async throws(AutomationError) -> Value
    ) async throws(AutomationError) -> Value {
        let activity = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: label)
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let expired = AutomationError(.unanswered)
        let cancelled = AutomationError(.cancelled)
        let attached = Result { () throws(AutomationError) in
            try AutomationError.checkCancellation()
            try AutomationError.foundation { try addStreamOutput(output, type: .screen, sampleHandlerQueue: DispatchQueue(label: label, qos: .userInteractive)) }
        }
        let recording = attached.flatMap { _ in Result { () throws(AutomationError) in try AutomationError.foundation { try recorder.map(addRecordingOutput) } } }
        let started = await Result { () async throws(AutomationError) in
            _ = try recording.get()
            try AutomationError.checkCancellation()
            try await AutomationError.foundation { try await startCapture() }
        }
        let ran = await Result { () async throws(AutomationError) -> Value? in
            try started.get()
            try AutomationError.checkCancellation()
            let opening = try await Task.withTimeout(bound, expired: expired) { () async throws(AutomationError) -> RecordedFrame? in
                switch await output.arrivals.compactMap(\.sample).first(where: { _ in true }) {
                case let sample?: try RecordedFrame(sample)
                case nil: nil
                }
            }
            return switch opening {
            case let opening?: try await body(opening)
            case nil where output.failure != nil: nil
            case nil: throw cancelled
            }
        }
        let teardown: [AutomationError] = await withTaskCancellationShield { () async -> [AutomationError] in
            output.finishFrames()
            let recorded: SCRecordingOutput? =
                switch recording {
                case .success: recorder
                case .failure: nil
                }
            let wasCapturing = isCapturing
            let stopped: AutomationError? =
                wasCapturing
                ? await { () async -> AutomationError? in
                    switch await Result(catching: { () async throws(AutomationError) in try await AutomationError.foundation { try await self.stopCapture() } }) {
                    case .success: nil
                    case .failure(let error):
                        switch (error.reason[case: \.foundation], isCapturing) {
                        case (let native?, false) where native.domain == SCStreamErrorDomain && native.code == SCStreamError.attemptToStopStreamState.rawValue: nil
                        default: error
                        }
                    }
                }() : nil
            let began: Bool =
                switch started {
                case .success: true
                case .failure: output.recordingStarted.load(ordering: .acquiring)
                }
            let stillAttached = (stopped != nil && isCapturing || !wasCapturing && !began) ? recorded : nil
            let removed: AutomationError? = stillAttached.flatMap { recorder in
                switch Result(catching: { () throws(AutomationError) in try AutomationError.foundation { try self.removeRecordingOutput(recorder) } }) {
                case .success: nil
                case .failure(let error): error
                }
            }
            let finished: AutomationError? =
                recorded != nil && began
                ? await { () async -> AutomationError? in
                    switch await Result(catching: { () async throws(AutomationError) in
                        try await Task.withTimeout(bound, expired: expired) { () async throws(AutomationError) in
                            try (await output.recordingDone.stream.first { _ in true } ?? .failure(cancelled)).get()
                        }
                    }) {
                    case .success: nil
                    case .failure(let error): error
                    }
                }() : nil
            let detached: AutomationError? =
                switch attached.flatMap({ _ in Result { () throws(AutomationError) in try AutomationError.foundation { try self.removeStreamOutput(output, type: .screen) } } }) {
                case .success: nil
                case .failure(let error): error
                }
            return [stopped, removed, finished, detached, output.failure].compactMap(\.self)
        }
        let ranFailure: AutomationError? =
            switch ran {
            case .success: nil
            case .failure(let error): error
            }
        let failures = [ranFailure].compactMap(\.self) + teardown
        let distinct = failures.enumerated().compactMap { index, failure in failures[..<index].contains(failure) ? nil : failure }
        return switch (ran, AutomationError.joined(distinct)) {
        case (_, let failure?): throw failure
        case (.success(let value?), nil): value
        case (.success(nil), nil), (.failure, nil): throw cancelled
        }
    }
}
