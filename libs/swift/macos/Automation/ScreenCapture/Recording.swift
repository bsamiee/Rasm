internal import Algorithms
internal import Applications
internal import AsyncAlgorithms
internal import AVFoundation
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import CoreMedia
internal import Encoding
internal import Errors
package import Foundation
internal import Processes
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import Synchronization
internal import UniformTypeIdentifiers
@unsafe @preconcurrency internal import VideoToolbox
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

package enum Recording {
    // --- [OPTIONS]

    enum Unrecorded: Sendable {
        case run
        case skip
    }

    package struct KeyFrameLimit: RawRepresentable, Decodable, Sendable {
        package let rawValue: Int

        package init?(rawValue: Int) { try? self.init(admitted: (1...Int.max).admitting(rawValue)) }

        private init(admitted: Int) { rawValue = admitted }
    }

    package struct Options: Decodable, Sendable {
        let source: Capture.Source
        let longestSide: Capture.LongestSide?
        let keyFrameLimit: KeyFrameLimit
        let movie: URL?

        package init(source: Capture.Source, keyFrameLimit: KeyFrameLimit, longestSide: Capture.LongestSide? = nil, movie: URL? = nil) {
            (self.source, self.keyFrameLimit, self.longestSide, self.movie) = (source, keyFrameLimit, longestSide, movie)
        }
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
        let changed: CGRect?
        let screenshot: Capture
        let markers: [Marker]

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

private final class CaptureStreamDelegate: NSObject, SCStreamDelegate, SCStreamOutput, SCRecordingOutputDelegate, Sendable {
    // --- [TYPES]

    enum Arrival: Sendable {
        case drawn(CGImage, at: Date, dirty: [CGRect])
        case settled
        case marked(Recording.KeyFrame.Marker)
    }

    // --- [STATE]

    let arrivals = AsyncStream<Arrival>.makeStream()
    let recordingDone = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let recordingStarted = Atomic(false)
    private let area: CGRect
    private let subject: String
    private let failed = Mutex<[DomainError<AutomationReason>]>([])

    var failures: [DomainError<AutomationReason>] { failed.withLock { $0 } }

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

    func recordingOutputDidStartRecording(_: SCRecordingOutput) { recordingStarted.store(true, ordering: .releasing) }

    func recordingOutputDidFinishRecording(_: SCRecordingOutput) { finishRecording(failing: nil) }

    func recordingOutput(_: SCRecordingOutput, didFailWithError error: any Error) { finishRecording(failing: DomainError(subject: subject, error)) }

    private static func rect(_ value: Any?) -> CGRect? {
        switch value {
        case let rect as CGRect: rect
        case let fields as [String: Any]: CGRect(dictionaryRepresentation: fields as CFDictionary)
        default: nil
        }
    }

    private func arrival(of sample: CMSampleBuffer) -> Arrival? {
        let info: [SCStreamFrameInfo: Any] = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first ?? [:]
        let status: SCFrameStatus = (info[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:)) ?? .complete
        let placing: CGAffineTransform? =
            switch (Self.rect(info[.contentRect]), info[.scaleFactor] as? CGFloat, info[.contentScale] as? CGFloat) {
            case let (content?, scale?, shrink?) where scale > 0 && shrink > 0:
                CGAffineTransform(translationX: area.minX, y: area.minY).scaledBy(x: 1 / (scale * shrink), y: 1 / (scale * shrink)).translatedBy(x: -content.minX * scale, y: -content.minY * scale)
            case (nil, _, _), (_, nil, _), (_, _, nil), (.some, .some, .some): nil
            }
        let dirty: [CGRect] =
            placing.map { placing in (info[.dirtyRects] as? [Any] ?? []).compactMap(Self.rect).map { region in region.applying(placing).intersection(area) }.filter { region in !region.isEmpty } }
            ?? []
        let elapsed: TimeInterval = (info[.displayTime] as? UInt64).map { displayed in (CMClock.hostTimeClock.time - CMClock.convertSystemUnitsToHostTime(displayed)).seconds } ?? 0
        var image: CGImage?
        return switch (status, sample.imageBuffer) {
        case (.complete, let pixels?), (.started, let pixels?):
            (unsafe VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image) == noErr ? image : nil).map { image in
                Arrival.drawn(image, at: Date(timeIntervalSinceNow: elapsed.isFinite ? -elapsed : 0), dirty: dirty)
            }
        case (.complete, nil), (.started, nil), (.idle, _), (.blank, _), (.suspended, _), (.stopped, _): .settled
        @unknown default: .settled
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

private struct Selection: Sendable {
    let shot: Capture
    let limit: Int
    var kept: [(image: CGImage, at: Date, changed: CGRect?)]
    var pending: (image: CGImage, at: Date, changed: CGRect?)?
    var markers: [Recording.KeyFrame.Marker] = []

    mutating func take(_ arrival: CaptureStreamDelegate.Arrival) {
        switch arrival {
        case .drawn(let image, let at, let dirty):
            let changed = dirty.reduce(pending?.changed ?? .null) { joint, region in joint.union(region) }
            pending = changed.isEmpty ? nil : (image, at, changed)
        case .settled:
            let grown = kept + (pending.take().map { shown in [shown] } ?? [])
            let areas: [CGFloat] = grown.map { shown in shown.changed.map { change in change.width * change.height } ?? 0 }
            let folded = Set(grown.indices.dropFirst(limit > 1 ? 1 : 0).dropLast().min(count: max(grown.count - limit, 0)) { first, second in areas[first] < areas[second] })
            kept = grown.indices.chunked { earlier, _ in folded.contains(earlier) }.compactMap { run in
                run.last.map { last in
                    (grown[last].image, grown[last].at, run.dropLast().reduce(grown[last].changed) { joint, earlier in joint.flatMap { whole in grown[earlier].changed?.union(whole) } })
                }
            }
        case .marked(let marker): markers.insert(marker, at: markers.partitioningIndex { held in held.at > marker.at })
        }
    }

    func frames(activation: ApplicationSession.ActivationState?) -> [Recording.KeyFrame] {
        let owners = Dictionary(grouping: markers) { marker in max(kept.partitioningIndex { shown in shown.at > marker.at } - 1, kept.startIndex) }
        return kept.indexed().map { index, shown in
            let pixel = CGAffineTransform(scaleX: CGFloat(shown.image.width) / shot.frame.width, y: CGFloat(shown.image.height) / shot.frame.height).translatedBy(
                x: -shot.frame.minX, y: -shot.frame.minY)
            let region: CGRect =
                (index == kept.indices.last ? nil : shown.changed).map { change in
                    change.applying(pixel).integral.intersection(CGRect(x: 0, y: 0, width: shown.image.width, height: shown.image.height))
                } ?? .null
            let (image, frame) = shown.image.cropping(to: region).map { image in (image, region.applying(pixel.inverted())) } ?? (shown.image, shot.frame)
            return Recording.KeyFrame(
                at: shown.at, changed: shown.changed,
                screenshot: Capture(image: image, frame: frame, windows: shot.windows, document: shot.document, activation: index == kept.startIndex ? activation : nil), markers: owners[index] ?? [])
        }
    }
}

extension ApplicationSession {
    func record<Value: Sendable>(
        _ options: Recording.Options, unrecorded: Recording.Unrecorded = .skip, run: @Sendable (@escaping @Sendable (Int) -> Void) async throws(DomainError<AutomationReason>) -> Value
    ) async -> (value: Result<Value, DomainError<AutomationReason>>, frames: Result<[Recording.KeyFrame], DomainError<AutomationReason>>, restored: DomainError<AutomationReason>?) {
        let ran = Mutex<Result<Value, DomainError<AutomationReason>>?>(nil)
        let pid = instance.process.pid
        let documents = self.documents()
        let recorded = await Result { () async throws(DomainError<AutomationReason>) in
            try await Capture.granted("record of \(instance.displayName)") { () async throws(DomainError<AutomationReason>) in
                try await presenting(options.source[case: \.element].map { ref in [ref] } ?? []) { _ async throws(DomainError<AutomationReason>) -> Result<Selection, DomainError<AutomationReason>> in
                    await Result { () async throws(DomainError<AutomationReason>) -> Selection in
                        let content = try await CapturePlan.shareable()
                        let plans = try await capturePlan(options.source, showing: true, content: content).map { plan throws(DomainError<AutomationReason>) in try plan.get() }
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
                        let size = fittedPixelSize(for: shown, at: CGFloat(filter.pointPixelScale), longestSide: options.longestSide?.rawValue)
                        let configuration = SCStreamConfiguration()
                        configuration.width = size.width
                        configuration.height = size.height
                        configuration.sourceRect = shown.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
                        configuration.showsCursor = false
                        configuration.ignoreShadowsSingleWindow = true
                        let output = CaptureStreamDelegate(showing: shown, subject: subject)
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
                        let windows = Array(
                            (plans.flatMap(\.windows) + content.windows.filter { window in window.owningApplication?.processID == pid && window.frame.intersects(shown) }.map(\.windowID)).uniqued())
                        return try await SCStream(filter: filter, configuration: configuration, delegate: output).capturing(
                            output, recording: recorder, within: policy.messagingTimeout * 2, subject: subject
                        ) { opening async throws(DomainError<AutomationReason>) -> Selection in
                            let screenshot = Capture(image: opening.image, frame: shown, windows: windows, document: windows.firstNonNil { number in documents[number] })
                            let events = self.live.stream().compactMap(\.event).filter(\.isPushed)
                            async let _ = events.reduce(into: ()) { _, event in output.arrivals.continuation.yield(.marked(.event(event))) }
                            async let selected: Selection = chain(output.arrivals.stream, [CaptureStreamDelegate.Arrival.settled].async).reduce(
                                into: Selection(shot: screenshot, limit: options.keyFrameLimit.rawValue, kept: [(opening.image, opening.at, nil)])
                            ) { selection, arrival in selection.take(arrival) }
                            let outcome = await Result { () async throws(DomainError<AutomationReason>) -> Value in
                                try await run { index in output.arrivals.continuation.yield(.marked(.step(index: index, at: .now))) }
                            }
                            ran.withLock { held in held = outcome }
                            output.arrivals.continuation.finish()
                            return await selected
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
            Result { () throws(DomainError<AutomationReason>) in try DomainError<AutomationReason>.catching(subject: subject) { try recorder.map(addRecordingOutput) } }
        }
        let started = await Result { () async throws(DomainError<AutomationReason>) in
            _ = try recording.get()
            try await DomainError<AutomationReason>.catching(subject: subject) { try await startCapture() }
        }
        let ran = await Result { () async throws(DomainError<AutomationReason>) -> Value? in
            try started.get()
            let opening = try await Task.withTimeout(bound, expired: expired) { () async throws(DomainError<AutomationReason>) -> (image: CGImage, at: Date)? in
                await output.arrivals.stream.compactMap { (arrival: CaptureStreamDelegate.Arrival) -> (image: CGImage, at: Date)? in
                    switch arrival {
                    case .drawn(let image, let at, _): (image, at)
                    case .settled, .marked: nil
                    }
                }.first { _ in true }
            }
            return switch opening {
            case let opening?: try await body(opening)
            case nil where !output.failures.isEmpty: nil
            case nil: throw cancelled
            }
        }
        let teardown: [DomainError<AutomationReason>] = await withTaskCancellationShield { () async -> [DomainError<AutomationReason>] in
            output.arrivals.continuation.finish()
            let recorded: SCRecordingOutput? = recording.error == nil ? recorder : nil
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
                }, started.error == nil || output.recordingStarted.load(ordering: .acquiring) ? recorded.map { _ in finish } : nil,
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
