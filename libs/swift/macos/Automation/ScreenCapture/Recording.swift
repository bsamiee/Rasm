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
internal import Rendering
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import Synchronization
internal import UniformTypeIdentifiers
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public enum Recording: Sendable {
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

    enum Framing: Equatable, Sendable {
        case application
        case windows
        case window(CGWindowID)

        init(_ wanted: Set<CGWindowID>, over area: CGRect, on displays: [CGRect], among stack: [InstanceState.Window]) {
            let shown = stack.filter(\.onScreen)
            let ahead = wanted.count == 1 ? shown.prefix { row in !wanted.contains(row.number) } : shown[...]
            let isMixed = ahead.contains { row in !wanted.contains(row.number) && row.frame.intersects(area) }
            let isWhole = shown.contains { row in wanted.contains(row.number) } && displays.count(where: area.intersects) == 1
            self =
                switch (wanted.first, wanted.count == 1 && !isWhole, isMixed) {
                case (let sole?, true, _): .window(sole)
                case (_, _, true): .windows
                case (_, _, false): .application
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

        public func encode(to encoder: any Encoder) throws(any Error) {
            try screenshot.encode(to: encoder)
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(at, forKey: .at)
            try fields.encodeIfPresent(changed, forKey: .changed)
            try fields.encode(markers, forKey: .markers)
        }
    }
}

private final class CaptureStreamDelegate: NSObject, SCStreamDelegate, SCStreamOutput, SCRecordingOutputDelegate, Sendable {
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

    let recordingDone = AsyncStream<Result<Void, AutomationError>>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let recordingStarted = Atomic(false)
    private let updates = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let stopped = AsyncStream<AutomationError>.makeStream(bufferingPolicy: .bufferingOldest(1))
    private let state = Mutex(State())
    private let scope: StreamedWindowFrame.Scope
    private let anchor = (date: Date.now, time: CMClock.hostTimeClock.time)

    init(scope: StreamedWindowFrame.Scope) { self.scope = scope }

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

    // --- [LIFECYCLE]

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

    // --- [STREAM]

    func stream(_: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        switch (type, ScreenFrameInfo(sample)) {
        case (.screen, let info?) where info.status == .complete || info.status == .started:
            do throws(WindowServerError) { publish(try StreamedWindowFrame(sample, info: info, scope: scope)) } catch { finishFrames(failing: AutomationError(error)) }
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

    private func publish(_ frame: StreamedWindowFrame) {
        let displayed = frame.info.displayTime.map(CMClock.convertSystemUnitsToHostTime)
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

    func stream(_: SCStream, didStopWithError error: any Error) { finishFrames(failing: Self.failure(stopping: error)) }

    static func failure(stopping error: any Error) -> AutomationError {
        switch error {
        case SCStreamError.userStopped: .cancelled
        default: .foundation(error as NSError)
        }
    }

    // --- [RECORDING]

    func recordingOutputDidStartRecording(_: SCRecordingOutput) { recordingStarted.store(true, ordering: .releasing) }

    func recordingOutputDidFinishRecording(_: SCRecordingOutput) {
        recordingDone.continuation.yield(.success(()))
        recordingDone.continuation.finish()
    }

    func recordingOutput(_: SCRecordingOutput, didFailWithError error: any Error) {
        let failure = AutomationError.foundation(error as NSError)
        finishFrames(failing: failure)
        recordingDone.continuation.yield(.failure(failure))
        recordingDone.continuation.finish()
    }
}

private struct RecordedFrame: Sendable {
    let image: CGImage
    let at: Date
    let bounds: CGRect
    let changed: CGRect?

    init(_ sample: CaptureStreamDelegate.Sample) async throws(AutomationError) {
        let raster = sample.frame.image
        let space = raster.colorSpace.flatMap { space in space.model == .rgb && space.supportsOutput ? space : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)
        let region = sample.changed.intersection(sample.bounds)
        image = try await AutomationError.catching { try await CapturePlan.imageContext.cgImage(of: raster, in: raster.extent, format: .RGBA8, colorSpace: space) }
        at = sample.at
        bounds = sample.bounds
        changed = region.isEmpty ? nil : region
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

    mutating func take(_ arrival: CaptureStreamDelegate.Arrival) async throws(AutomationError) {
        switch arrival.sample {
        case var sample?:
            sample.changed = pending.map { previous in previous.bounds == sample.bounds ? sample.changed.union(previous.changed).intersection(sample.bounds) : sample.bounds } ?? sample.changed
            pending = sample
        case nil: ()
        }
        let settled = arrival.settled ? pending.take() : nil
        try await retain(settled)
    }

    mutating func retain(_ sample: CaptureStreamDelegate.Sample?) async throws(AutomationError) {
        let shown: RecordedFrame? =
            switch sample {
            case let sample?: try await RecordedFrame(sample)
            case nil: nil
            }
        switch shown {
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

// --- [OPERATIONS] ----------------------------------------------------------------------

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
                        let content = try await CapturePlan.shareable(onScreenWindowsOnly: requested?.count != 1)
                        let plans: [CapturePlan] =
                            switch requested {
                            case .some: []
                            case nil: try await capturePlan(options.source, showing: false, content: content).map { plan throws(AutomationError) in try plan.get() }
                            }
                        let windows = requested ?? Array(plans.flatMap(\.windows).uniqued())
                        let label = "\(SCStream.self) of \(windows.map { number in "window \(number)" }.formatted(.list(type: .and)))"
                        let wanted = Set(windows)
                        let owners = Dictionary(plans.flatMap { plan in plan.windows.map { number in (number, plan.ownerPID) } }) { first, _ in first }
                        let recorded = Set(owners.values).union([pid])
                        let selected = content.windows.filter { window in wanted.contains(window.windowID) && window.owningApplication?.processID == (owners[window.windowID] ?? pid) }
                        let area = (requested == nil ? plans.map(\.frame) : selected.map(\.frame)).reduce(CGRect.null) { joint, frame in joint.union(frame) }
                        let displays = content.displays.filter { display in display.frame.intersects(area) }
                        let framing = Recording.Framing(
                            wanted, over: area, on: displays.map(\.frame), among: InstanceState.Window.listed(in: connection, reading: []) { row in recorded.contains(row.owner) })
                        let region = { (display: SCDisplay) in (scope: StreamedWindowFrame.Scope.region(area.intersection(display.frame)), origin: Optional(display.frame.origin)) }
                        let (filter, (scope, origin)): (SCContentFilter, (scope: StreamedWindowFrame.Scope, origin: CGPoint?)) =
                            switch (selected.first, selected.count == wanted.count, framing, displays.first, displays.count) {
                            case (nil, _, _, _, _), (_, false, _, _, _): throw .absent
                            case (let window?, true, .window, _, _): (SCContentFilter(desktopIndependentWindow: window), (.window(window.windowID, initialBounds: window.frame), nil))
                            case (_, true, _, nil, _): throw .outsideDisplays
                            case (_, true, .windows, let display?, 1): (SCContentFilter(display: display, including: selected), region(display))
                            case (_, true, .application, let display?, 1):
                                (
                                    SCContentFilter(display: display, excludingApplications: content.applications.filter { running in !recorded.contains(running.processID) }, exceptingWindows: []),
                                    region(display)
                                )
                            case (_, true, _, .some, _): throw .spansDisplays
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
                        configuration.queueDepth = 8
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
                                case nil: throw .noEncoder(url, supportedTypes: file.availableOutputFileTypes.compactMap { available in UTType(available.rawValue) })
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
                                            held = await Result { [held] () async throws(AutomationError) -> Selection in
                                                var next = try held.get()
                                                try await next.take(arrival)
                                                return next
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
                                    try await selection.retain(pending)
                                    return selection
                                }, against: { await output.waitForFailure().map(Result.failure) })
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
            case (nil, .run) where !Task.isCancelled && frames[case: \.failure] != .cancelled: await Result { () async throws(AutomationError) -> Value in try await run { _ in } }
            case (nil, _): nil
            }
        let value: Result<Value, AutomationError> =
            switch (attempted, frames) {
            case (.failure(let failure), .failure(let streamFailure)): .failure(failure.adding([streamFailure]))
            case (let outcome?, _): outcome
            case (nil, .failure(let failure)): .failure(failure)
            case (nil, .success): .failure(.absent)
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
        let expired = AutomationError.unanswered
        let attached = Result { () throws(AutomationError) in
            try AutomationError.checkCancellation()
            try AutomationError.catching { try addStreamOutput(output, type: .screen, sampleHandlerQueue: DispatchQueue(label: label, qos: .userInteractive)) }
        }
        let recording = attached.flatMap { _ in Result { () throws(AutomationError) in try AutomationError.catching { try recorder.map(addRecordingOutput) } } }
        let started = await Result { () async throws(AutomationError) in
            _ = try recording.get()
            try AutomationError.checkCancellation()
            try await AutomationError.catching { try await startCapture() }
        }
        let ran = await Result { () async throws(AutomationError) -> Value? in
            try started.get()
            try AutomationError.checkCancellation()
            let opening = try await Task.withDeadline(in: bound) { () async throws(AutomationError) -> RecordedFrame? in
                switch await output.arrivals.compactMap(\.sample).first(where: { _ in true }) {
                case let sample?: try await RecordedFrame(sample)
                case nil: nil
                }
            }
            return switch opening {
            case let opening??: try await body(opening)
            case .some(nil) where output.failure != nil: nil
            case .some(nil): throw .cancelled
            case nil: throw expired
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
                    switch await Result(catching: { () async throws(AutomationError) in try await AutomationError.catching { try await self.stopCapture() } }) {
                    case .success: nil
                    case .failure(let error):
                        switch (error[case: \.foundation], isCapturing) {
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
                switch Result(catching: { () throws(AutomationError) in try AutomationError.catching { try self.removeRecordingOutput(recorder) } }) {
                case .success: nil
                case .failure(let error): error
                }
            }
            let finished: AutomationError? =
                recorded != nil && began
                ? await { () async -> AutomationError? in
                    switch await Result(catching: { () async throws(AutomationError) in
                        let done = await Task.withDeadline(in: bound) { await output.recordingDone.stream.first { _ in true } ?? .failure(.cancelled) }
                        try (done ?? .failure(expired)).get()
                    }) {
                    case .success: nil
                    case .failure(let error): error
                    }
                }() : nil
            let detached: AutomationError? =
                switch attached.flatMap({ _ in Result { () throws(AutomationError) in try AutomationError.catching { try self.removeStreamOutput(output, type: .screen) } } }) {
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
        return switch (ran, AutomationError(distinct)) {
        case (_, let failure?): throw failure
        case (.success(let value?), nil): value
        case (.success(nil), nil), (.failure, nil): throw .cancelled
        }
    }
}
