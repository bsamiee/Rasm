internal import Algorithms
internal import Applications
internal import AsyncAlgorithms
internal import AVFoundation
internal import CasePathsCore
internal import Concurrency
public import CoreGraphics
internal import CoreMedia
internal import CoreVideo
internal import Desktop
public import Encoding
public import Foundation
internal import Processes
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import Synchronization
internal import UniformTypeIdentifiers
@unsafe @preconcurrency internal import VideoToolbox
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

        public init?(rawValue: Int) { try? self.init(admitted: (1...Int.max).admitting(rawValue)) }

        private init(admitted: Int) { rawValue = admitted }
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

        private enum CodingKeys: CodingKey { case at, changed, markers }

        public let at: Date
        public let changed: CGRect?
        public let screenshot: Capture
        let markers: [Marker]

        public func encode(to encoder: any Encoder) throws {
            try screenshot.encode(to: encoder)
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(at, forKey: .at)
            try fields.encodeIfPresent(changed, forKey: .changed)
            try fields.encode(markers, forKey: .markers)
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private final class CaptureStreamDelegate: NSObject, SCStreamDelegate, SCStreamOutput, SCRecordingOutputDelegate, Sendable {
    // --- [TYPES]

    struct Sample: Sendable {
        let buffer: CVReadOnlyPixelBuffer
        let at: Date
        let bounds: CGRect
        let pixels: CGRect
        var changed: CGRect
    }

    struct Arrival: Sendable {
        var sample: Sample?
        var settled = false
    }

    private enum Phase: Sendable {
        case capturing
        case ended(DomainError<AutomationReason>?)
    }

    private struct State: Sendable {
        var arrival: Arrival?
        var markers: [Recording.KeyFrame.Marker] = []
        var phase = Phase.capturing
    }

    // --- [STATE]

    let recordingDone = AsyncStream<Result<Void, DomainError<AutomationReason>>>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let recordingStarted = Atomic(false)
    private let updates = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let stopped = AsyncStream<DomainError<AutomationReason>>.makeStream(bufferingPolicy: .bufferingOldest(1))
    private let state = Mutex(State())
    private let area: CGRect
    private let followsWindow: Bool
    private let subject: String

    var arrivals: some AsyncSequence<Arrival, Never> { updates.stream.compactMap { [self] _ in state.withLock { held in held.arrival.take() } } }

    var failure: DomainError<AutomationReason>? {
        state.withLock { held in
            switch held.phase {
            case .capturing: nil
            case .ended(let failure): failure
            }
        }
    }

    var markers: [Recording.KeyFrame.Marker] { state.withLock(\.markers) }

    // --- [LIFETIME]

    init(showing area: CGRect, followsWindow: Bool, subject: String) {
        self.area = area
        self.followsWindow = followsWindow
        self.subject = subject
    }

    func mark(_ marker: Recording.KeyFrame.Marker) {
        state.withLock { held in
            switch held.phase {
            case .capturing: held.markers.append(marker)
            case .ended: break
            }
        }
    }

    func finishFrames(failing failure: DomainError<AutomationReason>? = nil) {
        state.withLock { held in
            switch (held.phase, failure) {
            case (.ended(.some), _), (.ended(nil), nil): break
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

    func waitForFailure() async -> DomainError<AutomationReason>? { await stopped.stream.first { _ in true } }

    // --- [DELEGATE]

    func stream(_: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        switch (type, ScreenFrameInfo(sample)) {
        case (.screen, let info?) where info.status == .complete || info.status == .started:
            let ready = sample.isValid && sample.dataReadiness == .ready && sample.imageBuffer != nil
            switch (ready, followsWindow ? info.screenRect : area) {
            case (true, let bounds?):
                let frame = CMReadySampleBuffer<CVReadOnlyPixelBuffer>(unsafeWithPixelBuffer: sample)
                publish(frame.content, info: info, in: bounds)
            case (false, _), (true, nil): finishFrames(failing: .init(subject: subject, reason: .absent))
            }
        case (.screen, let info?) where info.status == .idle || info.status == .blank || info.status == .suspended:
            state.withLock { held in
                switch held.phase {
                case .capturing:
                    held.arrival = Arrival(sample: held.arrival?.sample, settled: true)
                    updates.continuation.yield(())
                case .ended: break
                }
            }
        default: break
        }
    }

    func stream(_: SCStream, didStopWithError error: any Error) {
        finishFrames(failing: (error as? SCStreamError)?.code == .userStopped ? .init(subject: subject, reason: .cancelled) : DomainError(subject: subject, error))
    }

    func recordingOutputDidStartRecording(_: SCRecordingOutput) { recordingStarted.store(true, ordering: .releasing) }

    func recordingOutputDidFinishRecording(_: SCRecordingOutput) {
        recordingDone.continuation.yield(.success(()))
        recordingDone.continuation.finish()
    }

    func recordingOutput(_: SCRecordingOutput, didFailWithError error: any Error) {
        let failure = DomainError<AutomationReason>(subject: subject, error)
        finishFrames(failing: failure)
        recordingDone.continuation.yield(.failure(failure))
        recordingDone.continuation.finish()
    }

    private func publish(_ buffer: CVReadOnlyPixelBuffer, info: ScreenFrameInfo, in bounds: CGRect) {
        let elapsed = info.displayTime.map { displayed in (CMClock.hostTimeClock.time - CMClock.convertSystemUnitsToHostTime(displayed)).seconds } ?? 0
        let at = Date(timeIntervalSinceNow: elapsed.isFinite ? -elapsed : 0)
        let density = info.scaleFactor ?? 1
        let raster = buffer.withUnsafeBuffer { pixels in CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels)) }
        let scaled = info.contentRect.map { $0.applying(CGAffineTransform(scaleX: density, y: density)).integral.intersection(raster) }
        let visible = scaled.flatMap { $0.isFiniteNonEmpty ? $0 : nil } ?? raster
        let placing = CGAffineTransform(translationX: bounds.minX, y: bounds.minY).scaledBy(x: bounds.width / visible.width, y: bounds.height / visible.height).translatedBy(
            x: -visible.minX, y: -visible.minY)
        let dirty = info.dirtyRects.map { $0.applying(placing).intersection(bounds) }.reduce(CGRect.null) { joint, rect in joint.union(rect) }
        state.withLock { held in
            switch held.phase {
            case .capturing:
                let previous = held.arrival?.sample
                let changed = (dirty.isEmpty ? bounds : dirty).union(previous?.changed ?? .null)
                held.arrival = Arrival(sample: Sample(buffer: buffer, at: at, bounds: bounds, pixels: visible, changed: changed), settled: held.arrival?.settled ?? false)
                updates.continuation.yield(())
            case .ended: break
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private struct RecordedFrame: Sendable {
    let image: CGImage
    let at: Date
    let bounds: CGRect
    let changed: CGRect?

    init(_ sample: CaptureStreamDelegate.Sample, subject: String) throws(DomainError<AutomationReason>) {
        let rendered = sample.buffer.withUnsafeBuffer { pixels -> CGImage? in
            var image: CGImage?
            return unsafe VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image) == noErr ? image : nil
        }
        let cropped = rendered.flatMap { image in
            let entire = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            return sample.pixels == entire ? image : image.cropping(to: sample.pixels)
        }
        let image = cropped.flatMap { image -> CGImage? in
            let nativeColor = image.colorSpace.flatMap { space in space.model == .rgb && space.supportsOutput ? space : nil }
            let color = nativeColor ?? CGColorSpace(name: CGColorSpace.sRGB)
            return color.flatMap { space in
                unsafe CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGBitmapInfo(alpha: .premultipliedLast))
            }.flatMap { canvas in
                canvas.setBlendMode(.copy)
                canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                return canvas.makeImage()
            }
        }
        switch image {
        case let image?:
            self.image = image
            at = sample.at
            bounds = sample.bounds
            changed = sample.changed.intersection(sample.bounds)
        case nil: throw .init(subject: subject, reason: .absent)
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

    mutating func take(_ arrival: CaptureStreamDelegate.Arrival, subject: String) throws(DomainError<AutomationReason>) {
        switch arrival.sample {
        case var sample?:
            sample.changed = sample.changed.union(pending?.changed ?? .null).intersection(sample.bounds)
            pending = sample
        case nil: break
        }
        let settled = arrival.settled ? pending.take() : nil
        try retain(settled, subject: subject)
    }

    mutating func retain(_ sample: CaptureStreamDelegate.Sample?, subject: String) throws(DomainError<AutomationReason>) {
        switch try sample.map({ sample throws(DomainError<AutomationReason>) in try RecordedFrame(sample, subject: subject) }) {
        case nil: break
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
            let dirty = (previous.changed ?? .null).union(next.changed ?? .null).intersection(next.bounds)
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
        _ options: Recording.Options, unrecorded: Recording.Unrecorded = .skip, run: @Sendable (@escaping @Sendable (Int) -> Void) async throws(DomainError<AutomationReason>) -> Value
    ) async -> (value: Result<Value, DomainError<AutomationReason>>, frames: Result<[Recording.KeyFrame], DomainError<AutomationReason>>, restored: DomainError<AutomationReason>?) {
        let ran = Mutex<Result<Value, DomainError<AutomationReason>>?>(nil)
        let pid = instance.process.pid
        let documents = self.documents()
        let recorded = await Result { () async throws(DomainError<AutomationReason>) in
            try requireOpen()
            try LoginSession.require("recording")
            return try await Capture.granted("record of \(instance.displayName)") { () async throws(DomainError<AutomationReason>) in
                try await presenting(options.source[case: \.element].map { ref in [ref] } ?? []) { _ async throws(DomainError<AutomationReason>) -> Result<Selection, DomainError<AutomationReason>> in
                    await Result { () async throws(DomainError<AutomationReason>) -> Selection in
                        let content = try await CapturePlan.shareable()
                        let plans = try await capturePlan(options.source, showing: false, content: content).map { plan throws(DomainError<AutomationReason>) in try plan.get() }
                        let area = plans.map(\.frame).reduce(CGRect.null) { joint, frame in joint.union(frame) }
                        let subject = "\(SCStream.self) of \(plans.map(\.subject).formatted(.list(type: .and)))"
                        let windows = Array(plans.flatMap(\.windows).uniqued())
                        let wanted = Set(windows)
                        let selected = content.windows.filter { window in wanted.contains(window.windowID) && window.owningApplication?.processID == pid }
                        let displays = content.displays.filter { display in display.frame.intersects(area) }
                        let (filter, shown, origin): (SCContentFilter, CGRect, CGPoint?) =
                            switch (selected.first, selected.count == wanted.count, options.source[case: \.windows] != nil && plans.count == 1 && wanted.count == 1, displays.first, displays.count) {
                            case (nil, _, _, _, _), (_, false, _, _, _): throw .init(subject: subject, reason: .absent)
                            case (let window?, true, true, _, _): (SCContentFilter(desktopIndependentWindow: window), window.frame, nil)
                            case (_, true, false, nil, _): throw .init(subject: subject, reason: .outsideDisplays)
                            case (_, true, false, let display?, 1): (SCContentFilter(display: display, including: selected), area.intersection(display.frame), display.frame.origin)
                            case (_, true, false, .some, _): throw .init(subject: subject, reason: .spansDisplays)
                            }
                        let size = fittedPixelSize(for: shown, at: CGFloat(filter.pointPixelScale), longestSide: options.longestSide?.rawValue)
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
                        let output = CaptureStreamDelegate(showing: shown, followsWindow: origin == nil, subject: subject)
                        let recorder = try options.movie.map { url throws(DomainError<AutomationReason>) in
                            let file = SCRecordingOutputConfiguration()
                            let type = UTType(filenameExtension: url.pathExtension)
                            file.outputURL = url
                            file.outputFileType =
                                switch file.availableOutputFileTypes.first(where: { available in UTType(available.rawValue) == type }) {
                                case let available?: available
                                case nil:
                                    throw .init(
                                        file: url, reason: .noEncoder(extensions: file.availableOutputFileTypes.compactMap { available in UTType(available.rawValue)?.preferredFilenameExtension }))
                                }
                            return SCRecordingOutput(configuration: file, delegate: output)
                        }
                        return try await SCStream(filter: filter, configuration: configuration, delegate: output).capturing(
                            output, recording: recorder, within: policy.messagingTimeout * 2, subject: subject
                        ) { opening async throws(DomainError<AutomationReason>) -> Selection in
                            try await Task.race(
                                { () async throws(DomainError<AutomationReason>) -> Selection in
                                    try DomainError<AutomationReason>.catching(subject: subject, Task.checkCancellation)
                                    let events = self.live.stream().compactMap(\.event).filter(\.isPushed)
                                    async let _ = events.forEach { event in output.mark(.event(event)) }
                                    async let selected = Result { () async throws(DomainError<AutomationReason>) -> Selection in
                                        let first = RecordedFrame(image: opening.image, at: opening.at, bounds: opening.bounds, changed: nil)
                                        let initial = Selection(windows: windows, document: windows.firstNonNil { documents[$0] }, limit: options.keyFrameLimit.rawValue, kept: [first])
                                        do throws(DomainError<AutomationReason>) {
                                            return try await DomainError<AutomationReason>.catching {
                                                try await output.arrivals.reduce(into: initial) { selection, arrival in try selection.take(arrival, subject: subject) }
                                            }
                                        } catch {
                                            output.finishFrames(failing: error)
                                            throw error
                                        }
                                    }
                                    try DomainError<AutomationReason>.catching(subject: subject, Task.checkCancellation)
                                    let outcome = await Result { () async throws(DomainError<AutomationReason>) -> Value in
                                        try await run { [weak receiver = output] index in receiver?.mark(.step(index: index, at: .now)) }
                                    }
                                    ran.withLock { held in held = outcome }
                                    output.finishFrames()
                                    var selection = try await selected.get()
                                    selection.markers = output.markers
                                    let pending = selection.pending.take()
                                    try selection.retain(pending, subject: subject)
                                    return selection
                                }, until: { await output.waitForFailure().map(Result.failure) })
                        }
                    }
                }
            }
        }
        let (frames, restored): (Result<[Recording.KeyFrame], DomainError<AutomationReason>>, DomainError<AutomationReason>?) =
            switch recorded {
            case .success(let recording): (recording.value.map { selection in selection.frames(activation: recording.activation) }, recording.restored)
            case .failure(let failure): (.failure(failure), nil)
            }
        let attempted: Result<Value, DomainError<AutomationReason>>? =
            switch (ran.withLock({ held in held }), unrecorded) {
            case (let outcome?, _): outcome
            case (nil, .run) where !Task.isCancelled && frames.error?.reason != .cancelled: await Result { () async throws(DomainError<AutomationReason>) -> Value in try await run { _ in } }
            case (nil, _): nil
            }
        let value: Result<Value, DomainError<AutomationReason>> =
            switch (attempted, frames) {
            case (.failure(let failure), .failure(let streamFailure)): .failure(.init(subject: "recording", reason: .attempts([failure, streamFailure])))
            case (let outcome?, _): outcome
            case (nil, .failure(let failure)): .failure(failure)
            case (nil, .success): .failure(.init(subject: "recording", reason: .absent))
            }
        return (value, frames, restored)
    }
}

extension SCStream {
    fileprivate func capturing<Value: Sendable>(
        _ output: CaptureStreamDelegate, recording recorder: SCRecordingOutput?, within bound: Duration, subject: String,
        _ body: @Sendable (RecordedFrame) async throws(DomainError<AutomationReason>) -> Value
    ) async throws(DomainError<AutomationReason>) -> Value {
        let activity = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: subject)
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let expired = DomainError<AutomationReason>(subject: subject, reason: .unanswered)
        let cancelled = DomainError<AutomationReason>(subject: subject, reason: .cancelled)
        let attached = Result { () throws(DomainError<AutomationReason>) in
            try DomainError<AutomationReason>.catching(subject: subject) {
                try Task.checkCancellation()
                try addStreamOutput(output, type: .screen, sampleHandlerQueue: DispatchQueue(label: subject, qos: .userInteractive))
            }
        }
        let recording = attached.flatMap { _ in
            Result { () throws(DomainError<AutomationReason>) in try DomainError<AutomationReason>.catching(subject: subject) { try recorder.map(addRecordingOutput) } }
        }
        let started = await Result { () async throws(DomainError<AutomationReason>) in
            _ = try recording.get()
            try await DomainError<AutomationReason>.catching(subject: subject) {
                try Task.checkCancellation()
                try await startCapture()
            }
        }
        let ran = await Result { () async throws(DomainError<AutomationReason>) -> Value? in
            try started.get()
            try DomainError<AutomationReason>.catching(subject: subject, Task.checkCancellation)
            let opening = try await Task.withTimeout(bound, expired: expired) { () async throws(DomainError<AutomationReason>) -> RecordedFrame? in
                switch await output.arrivals.compactMap(\.sample).first(where: { _ in true }) {
                case let sample?: try RecordedFrame(sample, subject: subject)
                case nil: nil
                }
            }
            return switch opening {
            case let opening?: try await body(opening)
            case nil where output.failure != nil: nil
            case nil: throw cancelled
            }
        }
        let teardown: [DomainError<AutomationReason>] = await withTaskCancellationShield { () async -> [DomainError<AutomationReason>] in
            output.finishFrames()
            let recorded: SCRecordingOutput? = recording.error == nil ? recorder : nil
            let wasCapturing = isCapturing
            let stopped =
                wasCapturing
                ? await Result { () async throws(DomainError<AutomationReason>) in
                    try await DomainError<AutomationReason>.catching(subject: subject) {
                        do { try await self.stopCapture() } catch let error as SCStreamError where error.code == .attemptToStopStreamState && !self.isCapturing {}
                    }
                }.error : nil
            let began = started.error == nil || output.recordingStarted.load(ordering: .acquiring)
            let stillAttached = (stopped != nil && isCapturing || !wasCapturing && !began) ? recorded : nil
            let removed = stillAttached.flatMap { recorder in
                Result { () throws(DomainError<AutomationReason>) in try DomainError<AutomationReason>.catching(subject: subject) { try self.removeRecordingOutput(recorder) } }.error
            }
            let finished =
                recorded != nil && began
                ? await Result { () async throws(DomainError<AutomationReason>) in
                    try await Task.withTimeout(bound, expired: expired) { () async throws(DomainError<AutomationReason>) in
                        try (await output.recordingDone.stream.first { _ in true } ?? .failure(cancelled)).get()
                    }
                }.error : nil
            let detached = attached.flatMap { _ in
                Result { () throws(DomainError<AutomationReason>) in try DomainError<AutomationReason>.catching(subject: subject) { try self.removeStreamOutput(output, type: .screen) } }
            }.error
            return [stopped, removed, finished, detached, output.failure].compactMap(\.self)
        }
        let failures = [ran.error].compactMap(\.self) + teardown
        let distinct = failures.enumerated().compactMap { index, failure in failures[..<index].contains(failure) ? nil : failure }
        return switch (ran, DomainError<AutomationReason>.joined(distinct, subject: subject)) {
        case (_, let failure?): throw failure
        case (.success(let value?), nil): value
        case (.success(nil), nil), (.failure, nil): throw cancelled
        }
    }
}
