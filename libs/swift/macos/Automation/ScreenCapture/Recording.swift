internal import Algorithms
internal import Applications
internal import AsyncAlgorithms
internal import AVFoundation
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import CoreMedia
internal import CoreVideo
internal import Encoding
package import Errors
internal import Foundation
internal import Processes
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import Synchronization
internal import UniformTypeIdentifiers
@unsafe @preconcurrency internal import VideoToolbox
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

package enum Recording {
    // --- [OPTIONS]

    package enum Unrecorded: Sendable {
        case run
        case skip
    }

    package struct KeyFrameLimit: Decodable, Sendable {
        let count: Int

        package init(from decoder: any Decoder) throws { count = try decoder.decode(within: 1...Int.max) }
    }

    package struct Options: Decodable, Sendable {
        let source: Capture.Source
        let longestSide: Capture.LongestSide?
        let keyFrameLimit: KeyFrameLimit
        let movie: URL?
    }

    // --- [KEY_FRAME]

    package struct KeyFrame: Encodable, Sendable {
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

        let at: Date
        var changed: CGRect?
        var screenshot: Capture
        var markers: [Marker] = []

        fileprivate var cropped: Self {
            let shot = screenshot
            let pixel = CGAffineTransform(scaleX: CGFloat(shot.image.width) / shot.frame.width, y: CGFloat(shot.image.height) / shot.frame.height).translatedBy(
                x: -shot.frame.minX, y: -shot.frame.minY)
            let region: CGRect = changed.map { change in change.applying(pixel).integral.intersection(CGRect(x: 0, y: 0, width: shot.image.width, height: shot.image.height)) } ?? .null
            return shot.image.cropping(to: region).map { image in Self(at: at, changed: changed, screenshot: shot.showing(image, in: region.applying(pixel.inverted())), markers: markers) } ?? self
        }

        package func encode(to encoder: any Encoder) throws {
            try screenshot.encode(to: encoder)
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(at, forKey: .at)
            try fields.encodeIfPresent(changed, forKey: .changed)
            try fields.encode(markers, forKey: .markers)
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

final class CaptureStreamDelegate: NSObject, SCStreamDelegate, SCStreamOutput, SCRecordingOutputDelegate, Sendable {
    // --- [TYPES]

    enum Arrival: Sendable {
        case drawn(CGImage, at: Date, dirty: [CGRect])
        case settled
        case marked(Recording.KeyFrame.Marker)
    }

    // --- [STATE]

    let arrivals = AsyncStream<Arrival>.makeStream()
    let recordingDone = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
    private let area: CGRect
    private let subject: String
    private let failed = Mutex<[DomainError<AutomationReason>]>([])
    private let started = Atomic(false)

    var failures: [DomainError<AutomationReason>] { failed.withLock { $0 } }
    var recordingStarted: Bool { started.load(ordering: .acquiring) }
    var opening: (image: CGImage, at: Date)? {
        get async {
            await arrivals.stream.compactMap { (arrival: Arrival) -> (image: CGImage, at: Date)? in
                switch arrival {
                case .drawn(let image, let at, _): (image, at)
                case .settled, .marked: nil
                }
            }.first { _ in true }
        }
    }

    // --- [INITIALIZATION]

    init(showing area: CGRect, subject: String) {
        self.area = area
        self.subject = subject
    }

    // --- [DELEGATE]

    func stream(_: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of _: SCStreamOutputType) {
        switch arrival(of: sample) {
        case let arrival?: arrivals.continuation.yield(arrival)
        case nil: fail(DomainError(subject: subject, reason: .absent))
        }
    }

    func stream(_: SCStream, didStopWithError error: any Error) { fail(DomainError(subject: subject, error)) }

    func recordingOutputDidStartRecording(_: SCRecordingOutput) { started.store(true, ordering: .releasing) }

    func recordingOutputDidFinishRecording(_: SCRecordingOutput) { finishRecording(failing: nil) }

    func recordingOutput(_: SCRecordingOutput, didFailWithError error: any Error) { finishRecording(failing: DomainError(subject: subject, error)) }

    private func arrival(of sample: CMSampleBuffer) -> Arrival? {
        let info: [SCStreamFrameInfo: Any] = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first ?? [:]
        let status: SCFrameStatus = (info[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:)) ?? .complete
        return switch (status, sample.imageBuffer) {
        case (.complete, let pixels?), (.started, let pixels?): drawn(pixels, info)
        case (.complete, nil), (.started, nil), (.idle, _), (.blank, _), (.suspended, _), (.stopped, _): .settled
        @unknown default: .settled
        }
    }

    private func drawn(_ pixels: CVPixelBuffer, _ info: [SCStreamFrameInfo: Any]) -> Arrival? {
        let rect = { (value: Any?) -> CGRect? in (value as? CGRect) ?? (value as? [String: Any]).flatMap { fields in CGRect(dictionaryRepresentation: fields as CFDictionary) } }
        let placing: CGAffineTransform? =
            switch (rect(info[.contentRect]), info[.scaleFactor] as? CGFloat, info[.contentScale] as? CGFloat) {
            case let (content?, scale?, shrink?) where scale > 0 && shrink > 0:
                CGAffineTransform(translationX: area.minX, y: area.minY).scaledBy(x: 1 / (scale * shrink), y: 1 / (scale * shrink)).translatedBy(x: -content.minX * scale, y: -content.minY * scale)
            case (_, _, _): nil
            }
        let listed: [Any] = info[.dirtyRects] as? [Any] ?? []
        let dirty: [CGRect] =
            placing.map { placing in listed.compactMap { value in rect(value) }.map { region in region.applying(placing).intersection(area) }.filter { region in !region.isEmpty } } ?? []
        let elapsed: TimeInterval = (info[.displayTime] as? UInt64).map { displayed in (CMClock.hostTimeClock.time - CMClock.convertSystemUnitsToHostTime(displayed)).seconds } ?? 0
        var image: CGImage?
        return (unsafe VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image) == noErr ? image : nil).map { image in
            Arrival.drawn(image, at: Date(timeIntervalSinceNow: elapsed.isFinite ? -elapsed : 0), dirty: dirty)
        }
    }

    private func fail(_ failure: DomainError<AutomationReason>) {
        failed.withLock { held in held.append(failure) }
        arrivals.continuation.finish()
    }

    private func finishRecording(failing failure: DomainError<AutomationReason>?) {
        _ = failure.map(fail)
        recordingDone.continuation.yield(())
        recordingDone.continuation.finish()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private struct Selection {
    var kept: [Recording.KeyFrame]
    let limit: Int
    var pending: (image: CGImage, at: Date, changed: CGRect)?

    mutating func take(_ arrival: CaptureStreamDelegate.Arrival) {
        switch arrival {
        case .drawn(let image, let at, let dirty):
            let changed = dirty.reduce(pending?.changed ?? .null) { joint, region in joint.union(region) }
            pending = changed.isEmpty ? nil : (image, at, changed)
        case .settled: _ = pending.take().map { shown in keep(shown) }
        case .marked(let marker): mark(marker)
        }
    }

    private mutating func mark(_ marker: Recording.KeyFrame.Marker) {
        let index = max(kept.partitioningIndex { frame in frame.at > marker.at } - 1, kept.startIndex)
        kept[index].markers.insert(marker, at: kept[index].markers.partitioningIndex { held in held.at > marker.at })
    }

    private mutating func keep(_ shown: (image: CGImage, at: Date, changed: CGRect)) {
        let last = kept.index(before: kept.endIndex)
        let split = kept[last].markers.partitioningIndex { held in held.at >= shown.at }
        kept.append(Recording.KeyFrame(at: shown.at, changed: shown.changed, screenshot: kept[last].screenshot.showing(shown.image), markers: Array(kept[last].markers[split...])))
        kept[last].markers.removeSubrange(split...)
        kept.indices.dropFirst(limit).forEach { _ in drop() }
    }

    private mutating func drop() {
        let areas: [CGFloat] = kept.map { frame in frame.changed.map { change in change.width * change.height } ?? 0 }
        let index = kept.indices.dropFirst(min(limit - 1, 1)).dropLast().min { first, second in areas[first] < areas[second] } ?? kept.startIndex
        let dropped = kept.remove(at: index)
        let into = max(index - 1, kept.startIndex)
        kept[into].markers.insert(contentsOf: dropped.markers, at: index > into ? kept[into].markers.endIndex : kept[into].markers.startIndex)
        kept[index].changed = dropped.changed.flatMap { change in kept[index].changed?.union(change) }
    }
}

extension Capture { fileprivate func showing(_ image: CGImage, in frame: CGRect? = nil) -> Self { Self(image: image, frame: frame ?? self.frame, windows: windows, document: document) } }

extension ApplicationSession {
    package func record<Value: Sendable>(
        _ options: Recording.Options, unrecorded: Recording.Unrecorded = .skip, run: @escaping @Sendable (@escaping @Sendable (Int) -> Void) async throws(DomainError<AutomationReason>) -> Value
    ) async -> (value: Result<Value, DomainError<AutomationReason>>, frames: Result<[Recording.KeyFrame], DomainError<AutomationReason>>, restored: DomainError<AutomationReason>?) {
        let ran = Mutex<Result<Value, DomainError<AutomationReason>>?>(nil)
        let documents = self.documents()
        let recorded = await Result { () async throws(DomainError<AutomationReason>) in
            try await stream(options.source, longestSide: options.longestSide, movie: options.movie) { windows, area, opening, output in
                let screenshot = Capture(image: opening.image, frame: area, windows: windows, document: windows.firstNonNil { number in documents[number] })
                let events = self.live.stream().compactMap(\.event).filter(\.isPushed)
                async let _ = events.reduce(into: ()) { _, event in output.arrivals.continuation.yield(.marked(.event(event))) }
                async let selected: [Recording.KeyFrame] = chain(output.arrivals.stream, [CaptureStreamDelegate.Arrival.settled].async).reduce(
                    into: Selection(kept: [Recording.KeyFrame(at: opening.at, screenshot: screenshot)], limit: options.keyFrameLimit.count)
                ) { selection, arrival in selection.take(arrival) }.kept
                let outcome = await Result { () async throws(DomainError<AutomationReason>) -> Value in
                    try await run { index in output.arrivals.continuation.yield(.marked(.step(index: index, at: .now))) }
                }
                ran.withLock { held in held = outcome }
                output.arrivals.continuation.finish()
                let kept = await selected
                return kept.dropLast().map(\.cropped) + kept.suffix(1)
            }
        }
        let (frames, restored): (Result<[Recording.KeyFrame], DomainError<AutomationReason>>, DomainError<AutomationReason>?) =
            switch recorded {
            case .success(let recording):
                (recording.value.map { frames in frames.indices.prefix(1).reduce(into: frames) { shown, first in shown[first].screenshot.activation = recording.activation } }, recording.restored)
            case .failure(let failure): (.failure(failure), nil)
            }
        let attempted: Result<Value, DomainError<AutomationReason>>? =
            switch (ran.withLock({ held in held }), unrecorded) {
            case (let outcome?, _): outcome
            case (nil, .run): await Result { () async throws(DomainError<AutomationReason>) -> Value in try await run { _ in } }
            case (nil, .skip): nil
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

extension ApplicationSession {
    private func stream<Value: Sendable>(
        _ source: Capture.Source, longestSide: Capture.LongestSide?, movie: URL?,
        run: @escaping @Sendable ([CGWindowID], CGRect, (image: CGImage, at: Date), CaptureStreamDelegate) async throws(DomainError<AutomationReason>) -> Value
    ) async throws(DomainError<AutomationReason>) -> (value: Result<Value, DomainError<AutomationReason>>, activation: ActivationState?, restored: DomainError<AutomationReason>?) {
        try await Capture.granted("record of \(instance.displayName)") { () async throws(DomainError<AutomationReason>) in
            try await presenting(source[case: \.element].map { ref in [ref] } ?? []) { _ async throws(DomainError<AutomationReason>) -> Result<Value, DomainError<AutomationReason>> in
                await Result { () async throws(DomainError<AutomationReason>) -> Value in
                    let pid = instance.process.pid
                    let content = try await CapturePlan.shareable()
                    let plans = try await capturePlan(source, showing: true, content: content).map { plan throws(DomainError<AutomationReason>) in try plan.get() }
                    let area = plans.map(\.frame).reduce(CGRect.null) { joint, frame in joint.union(frame) }
                    let subject = "\(SCStream.self) of \(plans.map(\.subject).formatted(.list(type: .and)))"
                    let displays = content.displays.filter { display in display.frame.intersects(area) }
                    let (display, application) =
                        switch (plans.first, displays.first, displays.dropFirst().first, content.applications.first(where: { application in application.processID == pid })) {
                        case (nil, _, _, _): throw .init(subject: "window", reason: .absent)
                        case (_, nil, _, _): throw .init(subject: subject, reason: .outsideDisplays)
                        case (_, let display?, nil, let application?): (display, application)
                        case (_, .some, nil, nil): throw .init(subject: subject, reason: .absent)
                        case (_, .some, .some, _): throw .init(subject: subject, reason: .spansDisplays)
                        }
                    let shown = area.intersection(display.frame)
                    let filter = SCContentFilter(display: display, including: [application], exceptingWindows: [])
                    let size = fittedPixelSize(for: shown, at: CGFloat(filter.pointPixelScale), longestSide: longestSide?.rawValue)
                    let configuration = SCStreamConfiguration()
                    configuration.width = size.width
                    configuration.height = size.height
                    configuration.sourceRect = shown.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
                    configuration.showsCursor = false
                    configuration.ignoreShadowsSingleWindow = true
                    let output = CaptureStreamDelegate(showing: shown, subject: subject)
                    let recorder = try movie.map { url throws(DomainError<AutomationReason>) in
                        let file = SCRecordingOutputConfiguration()
                        let type = UTType(filenameExtension: url.pathExtension)?.identifier
                        file.outputURL = url
                        file.outputFileType =
                            switch file.availableOutputFileTypes.first(where: { available in available.rawValue == type }) {
                            case let available?: available
                            case nil:
                                throw .init(file: url, reason: .noEncoder(extensions: file.availableOutputFileTypes.compactMap { available in UTType(available.rawValue)?.preferredFilenameExtension }))
                            }
                        return SCRecordingOutput(configuration: file, delegate: output)
                    }
                    let windows = Array(
                        (plans.flatMap(\.windows) + content.windows.filter { window in window.owningApplication?.processID == pid && window.frame.intersects(shown) }.map(\.windowID)).uniqued())
                    return try await SCStream(filter: filter, configuration: configuration, delegate: output).capturing(
                        output, recording: recorder, within: policy.messagingTimeout * 2, subject: subject
                    ) { opening async throws(DomainError<AutomationReason>) in try await run(windows, shown, opening, output) }
                }
            }
        }
    }
}

extension SCStream {
    fileprivate func capturing<Value: Sendable>(
        _ output: CaptureStreamDelegate, recording recorder: SCRecordingOutput?, within bound: Duration, subject: String,
        _ body: @Sendable ((image: CGImage, at: Date)) async throws(DomainError<AutomationReason>) -> Value
    ) async throws(DomainError<AutomationReason>) -> Value {
        let activity = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: subject)
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let expired = DomainError<AutomationReason>(subject: subject, reason: .unanswered)
        let cancelled = DomainError<AutomationReason>(subject: subject, reason: .cancelled)
        let attached = Result { () throws(DomainError<AutomationReason>) in
            try DomainError<AutomationReason>.catching(subject: subject) { try addStreamOutput(output, type: .screen, sampleHandlerQueue: nil) }
        }
        let recording = attached.flatMap { _ in
            Result { () throws(DomainError<AutomationReason>) -> SCRecordingOutput? in
                try DomainError<AutomationReason>.catching(subject: subject) {
                    try recorder.map { recorder in
                        try addRecordingOutput(recorder)
                        return recorder
                    }
                }
            }
        }
        let started = await Result { () async throws(DomainError<AutomationReason>) in
            _ = try recording.get()
            try await DomainError<AutomationReason>.catching(subject: subject) { try await startCapture() }
        }
        let ran = await Result { () async throws(DomainError<AutomationReason>) -> Value? in
            try started.get()
            let opening = try await Task.withTimeout(bound, expired: expired) { () async throws(DomainError<AutomationReason>) -> (image: CGImage, at: Date)? in await output.opening }
            return switch opening {
            case let opening?: try await body(opening)
            case nil where !output.failures.isEmpty: nil
            case nil: throw cancelled
            }
        }
        let teardown: [DomainError<AutomationReason>] = await withTaskCancellationShield { () async -> [DomainError<AutomationReason>] in
            output.arrivals.continuation.finish()
            let recorded = try? recording.get()
            let stop: () async throws(DomainError<AutomationReason>) -> Void = { () async throws(DomainError<AutomationReason>) in
                try await Task.withTimeout(bound, expired: expired, cancelled: cancelled) { (completion: @escaping @Sendable (Result<Void, DomainError<AutomationReason>>) -> Void) in
                    self.stopCapture { error in completion(error.map { error in .failure(DomainError<AutomationReason>(subject: subject, error)) } ?? .success(())) }
                }
            }
            let finish = { () async throws(DomainError<AutomationReason>) in
                try await Task.withTimeout(bound, expired: expired) { () async throws(DomainError<AutomationReason>) in
                    try ((await output.recordingDone.stream.first { _ in true }).map(Result.success) ?? .failure(cancelled)).get()
                }
            }
            let steps: [(() async throws(DomainError<AutomationReason>) -> Void)?] = [
                isCapturing ? stop : nil,
                recorded.map { recorder in
                    { () async throws(DomainError<AutomationReason>) in try DomainError<AutomationReason>.catching(subject: subject) { try self.removeRecordingOutput(recorder) } }
                }, started.error == nil || output.recordingStarted ? recorded.map { _ in finish } : nil,
                attached.error == nil
                    ? { () async throws(DomainError<AutomationReason>) in try DomainError<AutomationReason>.catching(subject: subject) { try self.removeStreamOutput(output, type: .screen) } } : nil
            ]
            return await Array(steps.compactMap(\.self).async.compactMap { step in await Result(catching: step).error }) + output.failures
        }
        return switch (ran, DomainError<AutomationReason>.joined([ran.error].compactMap(\.self) + teardown, subject: subject)) {
        case (_, let failure?): throw failure
        case (.success(let value?), nil): value
        case (.success(nil), nil), (.failure, nil): throw cancelled
        }
    }
}
