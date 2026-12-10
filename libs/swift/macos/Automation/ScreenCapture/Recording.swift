import AVFoundation
import AsyncAlgorithms
import CasePathsCore
import Concurrency
package import CoreGraphics
import CoreMedia
import Encoding
package import Foundation
import Logging
import Privacy
@unsafe @preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers
@unsafe @preconcurrency import VideoToolbox

// --- [MODELS] --------------------------------------------------------------------------

package enum Recording {
    // --- [OPTIONS]

    package struct Options: Decodable, Sendable {
        let source: Capture.Source
        let longestSide: Capture.LongestSide?
        let keyFrameLimit: KeyFrameLimit
    }

    package struct KeyFrameLimit: RawRepresentable, Decodable, Sendable {
        package let rawValue: Int

        package init?(rawValue: Int) {
            guard rawValue >= 1 else { return nil }
            self.rawValue = rawValue
        }
    }

    // --- [KEY_FRAME]

    package struct KeyFrame: Encodable, Sendable {
        enum Marker: Sendable {
            case event(InstanceEvent)
            case step(index: Int, at: Date)

            var at: Date {
                switch self {
                    case .event(let event): event.at
                    case .step(_, let at): at
                }
            }
        }

        private enum Arrival: Sendable {
            case drawn(CaptureStreamDelegate.Frame)
            case marked(Marker)
        }

        private enum CodingKeys: CodingKey {
            case at, changed, cropped, frame, markers
        }

        private struct SelectionState: Sendable {
            var kept: [KeyFrame]
            var pending: (image: CGImage, at: Date, changed: CGRect)?

            func appendingMarker(_ marker: Marker) -> Self {
                guard let last = kept.indices.last else { return self }
                var next = kept
                next[last] = next[last].appendingMarker(marker)
                return Self(kept: next, pending: pending)
            }

            func flushing(screenshotBase: Capture, limit: KeyFrameLimit) -> Self {
                guard let completed = pending, let last = kept.indices.last else { return self }
                let split = kept[last].markers.firstIndex { marker in marker.at >= completed.at } ?? kept[last].markers.endIndex
                let retained = Array(kept[last].markers[..<split])
                let following = Array(kept[last].markers[split...])
                let screenshot = Capture(
                    image: completed.image,
                    frame: screenshotBase.frame,
                    windows: screenshotBase.windows,
                    backingStore: false,
                    document: screenshotBase.document,
                    activation: nil,
                    recognized: nil,
                )
                var next = kept
                next[last] = next[last].withMarkers(retained)
                next.append(KeyFrame(at: completed.at, changed: completed.changed, screenshot: screenshot, markers: following))
                guard next.count > limit.rawValue else { return Self(kept: next, pending: nil) }
                if limit.rawValue == 1 {
                    let dropped = next.removeFirst()
                    next[0] = next[0].prependingMarkers(dropped.markers)
                    return Self(kept: next, pending: nil)
                }
                let areas: [CGFloat] = next.map { frame in frame.changed.map { rect in rect.width * rect.height } ?? 0 }
                guard let dropped = next.indices.dropFirst().dropLast().min(by: { first, second in areas[first] < areas[second] }) else {
                    return Self(kept: next, pending: nil)
                }
                let merged = next.remove(at: dropped)
                next[dropped - 1] = next[dropped - 1].appendingMarkers(merged.markers)
                let combinedChanged = [merged.changed, next[dropped].changed].compactMap(\.self).reduce(CGRect.null) { joint, region in joint.union(region) }
                next[dropped] = next[dropped].withChanged(combinedChanged)
                return Self(kept: next, pending: nil)
            }

            func applying(_ arrival: Arrival, screenshotBase: Capture, limit: KeyFrameLimit) -> Self {
                switch arrival {
                    case .marked(let marker):
                        return appendingMarker(marker)
                    case .drawn(let frame):
                        let flushed = frame.dirty.isEmpty ? self : flushing(screenshotBase: screenshotBase, limit: limit)
                        let changed = frame.dirty.reduce(flushed.pending?.changed ?? CGRect.null) { joint, region in joint.union(region) }
                        guard !changed.isNull, !changed.isEmpty else {
                            return Self(kept: flushed.kept, pending: flushed.pending)
                        }
                        let image = frame.image ?? flushed.pending?.image
                        let updatedPending = image.map { resolved in (image: resolved, at: flushed.pending?.at ?? frame.at, changed: changed) } ?? flushed.pending
                        return Self(kept: flushed.kept, pending: updatedPending)
                }
            }
        }

        let at: Date
        let changed: CGRect?
        let screenshot: Capture
        let markers: [Marker]

        init(at: Date, changed: CGRect?, screenshot: Capture, markers: [Marker] = []) {
            self.at = at
            self.changed = changed
            self.screenshot = screenshot
            self.markers = markers
        }

        private func withMarkers(_ updated: [Marker]) -> Self {
            Self(at: at, changed: changed, screenshot: screenshot, markers: updated)
        }

        private func appendingMarker(_ marker: Marker) -> Self {
            withMarkers(markers + CollectionOfOne(marker))
        }

        private func appendingMarkers(_ extra: [Marker]) -> Self {
            withMarkers(markers + extra)
        }

        private func prependingMarkers(_ prefix: [Marker]) -> Self {
            withMarkers(prefix + markers)
        }

        private func withChanged(_ updated: CGRect?) -> Self {
            Self(at: at, changed: updated, screenshot: screenshot, markers: markers)
        }

        package func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(at, forKey: .at)
            try fields.encodeIfPresent(changed, forKey: .changed)
            try fields.encodeIfPresent(changed.map { _ in true }, forKey: .cropped)
            try fields.encode(screenshot, forKey: .frame)
            if !markers.isEmpty {
                try fields.encode(markers, forKey: .markers)
            }
        }

        static func select(
            from start: Self,
            frames: AsyncStream<CaptureStreamDelegate.Frame>,
            markers: some AsyncSequence<Marker, Never> & Sendable,
            limit: KeyFrameLimit,
            settledAt: Date = Date(),
        ) async -> [Self] {
            let settling = CaptureStreamDelegate.Frame(status: .idle, at: settledAt, dirty: [], image: nil)
            let drawn = chain(frames.map { frame -> Arrival? in .drawn(frame) }, [Arrival?.some(.drawn(settling)), nil].async)
            let arrivals = merge(drawn, markers.map { marker -> Arrival? in .marked(marker) })
            var state = SelectionState(kept: [start], pending: nil)
            for await arrival in arrivals.prefix(while: { arrival in arrival != nil }).compactMap(\.self) {
                state = state.applying(arrival, screenshotBase: start.screenshot, limit: limit)
            }
            let shown = state.kept.suffix(limit.rawValue)
            return shown.indices.map { index in
                let frame = shown[index]
                let changed: CGRect? = index == shown.startIndex ? nil : frame.changed
                let shot = frame.screenshot
                let cropped: Capture? = (index < shown.endIndex - 1 ? changed : nil).flatMap { change in
                    guard shot.image.width > 0, shot.image.height > 0, shot.frame.width > 0, shot.frame.height > 0 else { return nil }
                    let scale = CGAffineTransform(scaleX: CGFloat(shot.image.width) / shot.frame.width, y: CGFloat(shot.image.height) / shot.frame.height)
                    let whole = CGRect(x: 0, y: 0, width: shot.image.width, height: shot.image.height)
                    let pixels = change.offsetBy(dx: -shot.frame.minX, dy: -shot.frame.minY).applying(scale).integral.intersection(whole)
                    return pixels.isEmpty
                        ? nil
                        : shot.image.cropping(to: pixels).map { image in
                            let area = pixels.applying(scale.inverted()).offsetBy(dx: shot.frame.minX, dy: shot.frame.minY)
                            return Capture(image: image, frame: area, windows: shot.windows, backingStore: false, document: shot.document, activation: nil, recognized: nil)
                        }
                }
                return Self(at: frame.at, changed: changed, screenshot: cropped ?? shot, markers: frame.markers)
            }
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

final class CaptureStreamDelegate: NSObject, SCStreamDelegate, SCStreamOutput, SCRecordingOutputDelegate, Sendable {
    // --- [TYPES]

    struct Frame: Sendable {
        let status: SCFrameStatus
        let at: Date
        let dirty: [CGRect]
        let image: CGImage?
    }

    // --- [STATE]

    let first = AsyncStream<Result<Frame, AutomationError>>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let outcomes = AsyncStream<Result<Void, AutomationError>>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let subject: String
    private let area: CGRect
    private let delivered = AsyncStream<Frame>.makeStream()

    // --- [INITIALIZATION]

    init(showing area: CGRect, subject: String) {
        self.area = area
        self.subject = subject
    }

    // --- [STREAMS]

    func frames() -> AsyncStream<Frame> {
        delivered.stream
    }

    func finish() {
        delivered.continuation.finish()
    }

    func close() {
        first.continuation.finish()
        outcomes.continuation.finish()
        delivered.continuation.finish()
    }

    // --- [DELEGATE]

    func stream(_: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of _: SCStreamOutputType) {
        let info: [SCStreamFrameInfo: Any]? = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        let status: SCFrameStatus = (info?[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:)) ?? .complete
        let content: CGRect? = (info?[.contentRect] as? [String: Any]).flatMap { fields in CGRect(dictionaryRepresentation: fields as CFDictionary) }
        let scale: CGFloat? = info?[.scaleFactor] as? CGFloat
        let shrink: CGFloat? = info?[.contentScale] as? CGFloat
        let placing: CGAffineTransform? =
            switch (content, scale, shrink) {
                case (.some(let content), .some(let scale), .some(let shrink)) where scale > 0 && shrink > 0:
                    CGAffineTransform(translationX: area.minX, y: area.minY)
                        .scaledBy(x: 1 / (scale * shrink), y: 1 / (scale * shrink))
                        .translatedBy(x: -content.minX * scale, y: -content.minY * scale)
                default:
                    nil
            }
        let listed: [Any] = info?[.dirtyRects] as? [Any] ?? []
        let rects: [CGRect] = listed.compactMap { entry in
            CGRect(dictionaryRepresentation: entry as CFTypeRef as? CFDictionary ?? [:] as CFDictionary)
        }
        let drawn: [CGRect] = rects.filter { rect in !rect.isEmpty }
        let dirty: [CGRect] = placing.map { placing in drawn.map { rect in rect.applying(placing) } } ?? []
        let pixels: CVPixelBuffer? = status == .complete ? sampleBuffer.imageBuffer : nil
        let image: CGImage? = pixels.flatMap { buffer in
            var converted: CGImage?
            return unsafe VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &converted) == noErr ? converted : nil
        }
        guard pixels == nil || image != nil else {
            fail(.absent)
            return
        }
        let displayed = info?[.displayTime] as? UInt64
        let elapsed: TimeInterval =
            displayed
            .map { displayed in (CMClock.hostTimeClock.time - CMClock.convertSystemUnitsToHostTime(displayed)).seconds }
            .flatMap { seconds in seconds.isFinite ? seconds : nil } ?? 0
        let timestamp = Date(timeIntervalSinceNow: -elapsed)
        let frame = Frame(status: status, at: timestamp, dirty: dirty, image: image)
        if image != nil {
            first.continuation.yield(.success(frame))
            first.continuation.finish()
        }
        delivered.continuation.yield(frame)
    }

    func stream(_: SCStream, didStopWithError error: any Error) {
        fail(.foundation(error as NSError))
    }

    func recordingOutputDidFinishRecording(_: SCRecordingOutput) {
        outcomes.continuation.yield(.success(()))
        outcomes.continuation.finish()
    }

    func recordingOutput(_: SCRecordingOutput, didFailWithError error: any Error) {
        fail(.foundation(error as NSError))
    }

    private func fail(_ reason: AutomationError.Reason) {
        let failure = AutomationError(subject: subject, reason: reason)
        first.continuation.yield(.failure(failure))
        outcomes.continuation.yield(.failure(failure))
        first.continuation.finish()
        outcomes.continuation.finish()
        delivered.continuation.finish()
    }
}

extension Recording.KeyFrame.Marker: Encodable {
    private enum CodingKeys: CodingKey {
        case at, event, step
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(at, forKey: .at)
        switch self {
            case .event(let event): try fields.encode(event, forKey: .event)
            case .step(let index, _): try fields.encode(index, forKey: .step)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    func stream<Value: Sendable>(
        _ source: Capture.Source,
        longestSide: Capture.LongestSide? = nil,
        movie: URL? = nil,
        run: @escaping @Sendable (CapturePlan, CGImage, CaptureStreamDelegate) async throws(AutomationError) -> Value,
    ) async throws(AutomationError) -> (value: Value, activation: ApplicationSession.ActivationState?, restored: AutomationError?) {
        if let missing = Permission.screenCapture.missing {
            throw AutomationError(subject: "record of \(instance.displayName)", reason: .privacy(missing))
        }
        return try await presenting(source.ref) { () async throws(AutomationError) -> Value in
            let initial = try await capturePlan(source, showing: true)
            let resolved: (plan: CapturePlan, content: SCShareableContent?) =
                if initial.plans.count == 1, let only = initial.plans.first {
                    (only, initial.content)
                } else {
                    let area = initial.plans.map(\.frame).reduce(CGRect.null) { joint, next in joint.union(next) }
                    guard !area.isNull, !area.isEmpty else { throw AutomationError(subject: "window", reason: .absent) }
                    let merged = try await capturePlan(.region(frame: area), showing: [], reusing: initial.content)
                    guard let only = merged.plans.first else { throw AutomationError(subject: "window", reason: .absent) }
                    (only, merged.content)
                }
            let joint = resolved.plan
            let subject = "\(SCStream.self) of \(joint.subject)"
            let unshown = AutomationError(subject: "window for \(subject)", reason: .absent)
            let content: SCShareableContent =
                if let cached = resolved.content {
                    cached
                } else {
                    try await CapturePlan.shareable()
                }
            guard let display = content.displays.first(where: { display in display.frame.intersects(joint.frame) }) else {
                throw unshown
            }
            let bound: Duration = messagingTimeout * 2
            let (expired, cancelled) = (AutomationError(subject: subject, reason: .unanswered), AutomationError(subject: subject, reason: .cancelled))
            let others: [SCRunningApplication] = content.applications.filter { running in running.processID != instance.process.pid }
            let filter = SCContentFilter(display: display, excludingApplications: others, exceptingWindows: [])
            let shown: CGRect = joint.frame.intersection(display.frame)
            let size: (width: Int, height: Int) = CapturePlan(content: joint.content, frame: shown, subject: joint.subject)
                .fit(at: CGFloat(filter.pointPixelScale), longestSide: longestSide)
            let configuration = SCStreamConfiguration()
            configuration.width = size.width
            configuration.height = size.height
            configuration.sourceRect = shown.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
            configuration.showsCursor = false
            configuration.ignoreShadowsSingleWindow = true
            let output = CaptureStreamDelegate(showing: shown, subject: subject)
            let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
            let file = SCRecordingOutputConfiguration()
            let type: AVFileType? = movie.flatMap { url in UTType(filenameExtension: url.pathExtension) }.map { utType in AVFileType(utType.identifier) }
            if let movie {
                guard let type, file.availableOutputFileTypes.contains(type) else {
                    let written: [String] = file.availableOutputFileTypes.compactMap { available in UTType(available.rawValue)?.preferredFilenameExtension }
                    throw AutomationError(subject: movie.path(percentEncoded: false), reason: .noEncoder(extensions: written))
                }
                file.outputURL = movie
                file.outputFileType = type
            }
            let recorder: SCRecordingOutput? = movie.map { _ in SCRecordingOutput(configuration: file, delegate: output) }
            let activity = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: subject)
            defer { ProcessInfo.processInfo.endActivity(activity) }
            try Result { () throws -> Void in
                try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: nil)
                if let recorder {
                    try stream.addRecordingOutput(recorder)
                }
            }
            .mapError { error in AutomationError(subject: subject, reason: .foundation(error as NSError)) }
            .get()
            let ran: Result<Value, AutomationError> = await Result { () async throws(AutomationError) -> Value in
                try await Result { () async throws -> Void in
                    try await stream.startCapture()
                }
                .mapError { error in
                    error is CancellationError ? cancelled : AutomationError(subject: subject, reason: .foundation(error as NSError))
                }
                .get()
                let start: CaptureStreamDelegate.Frame = try await Task.withTimeout(bound, expired: expired) { () async throws(AutomationError) -> CaptureStreamDelegate.Frame in
                    let first: Result<CaptureStreamDelegate.Frame, AutomationError> = await output.first.stream.first { _ in true } ?? .failure(cancelled)
                    return try first.get()
                }
                guard let initial = start.image else { throw unshown }
                return try await run(joint, initial, output)
            }
            let stopping: Result<Void, AutomationError> = await withTaskCancellationShield {
                await Result { () async throws(AutomationError) in
                    output.finish()
                    guard stream.isCapturing else { return }
                    try await Task.withTimeout(bound, expired: expired) { () async throws(AutomationError) in
                        do {
                            try await stream.stopCapture()
                        } catch is CancellationError {
                            throw cancelled
                        } catch {
                            throw AutomationError(subject: subject, reason: .foundation(error as NSError))
                        }
                    }
                }
            }
            let ended: Result<Void, AutomationError> = await withTaskCancellationShield {
                guard recorder != nil else { return .success(()) }
                return await Task.withTimeout(bound, expired: expired) { () async throws(AutomationError) in
                    let outcome: Result<Void, AutomationError> = await output.outcomes.stream.first { _ in true } ?? .failure(cancelled)
                    try outcome.get()
                }
            }
            let detachErrors: [AutomationError] = [
                recorder.flatMap { active in
                    Result { try stream.removeRecordingOutput(active) }.failure.map { error in AutomationError(subject: subject, cause: error) }
                },
                Result { try stream.removeStreamOutput(output, type: .screen) }.failure.map { error in AutomationError(subject: subject, cause: error) },
            ].compactMap(\.self)
            output.close()
            let value: Value = try ran.get()
            try stopping.get()
            try ended.get()
            if let detachError = detachErrors.count > 1 ? AutomationError(subject: subject, reason: .attempts(detachErrors)) : detachErrors.first {
                throw detachError
            }
            return value
        }
    }

    package func record<Value: Sendable>(
        _ source: Capture.Source,
        keyFrames limit: Recording.KeyFrameLimit,
        longestSide: Capture.LongestSide? = nil,
        movie: URL? = nil,
        runBodyOnStreamFailure: Bool = false,
        run: @escaping @Sendable (@escaping @Sendable (Int) -> Void) async throws(AutomationError) -> Value,
    ) async -> (value: Result<Value, AutomationError>, frames: Result<[Recording.KeyFrame], AutomationError>, restored: AutomationError?) {
        let state = Mutex<(ran: Result<Value, AutomationError>?, unrestored: AutomationError?)>((nil, nil))
        let frames: Result<[Recording.KeyFrame], AutomationError> = await Result { () async throws(AutomationError) -> [Recording.KeyFrame] in
            let documents: [CGWindowID: URL] = await self.documents()
            let (keyFrames, activation, unrestored) = try await stream(source, longestSide: longestSide, movie: movie) { shown, image, output in
                let document: URL? = shown.windows.lazy.compactMap { number in documents[number] }.first
                let screenshot = Capture(image: image, frame: shown.frame, windows: shown.windows, backingStore: false, document: document, activation: nil, recognized: nil)
                let (steps, stepping) = AsyncStream<Recording.KeyFrame.Marker>.makeStream()
                let events = await self.messages().compactMap { message in message[case: \.event] }
                let markers = merge(events.filter { event in event.isPushed && !event.change.is(\.started) }.map(Recording.KeyFrame.Marker.event), steps)
                let drawn: AsyncStream<CaptureStreamDelegate.Frame> = output.frames()
                let start = Recording.KeyFrame(at: Date(), changed: nil, screenshot: screenshot)
                let selecting = Task {
                    await Recording.KeyFrame.select(from: start, frames: drawn, markers: markers, limit: limit)
                }
                let ran: Result<Value, AutomationError> = await Result { () async throws(AutomationError) -> Value in
                    try await run { index in stepping.yield(.step(index: index, at: Date())) }
                }
                stepping.finish()
                state.withLock { held in held.ran = ran }
                return await selecting.value
            }
            state.withLock { held in held.unrestored = unrestored }
            if let first = keyFrames.first {
                let withActivation = Capture(
                    image: first.screenshot.image,
                    frame: first.screenshot.frame,
                    windows: first.screenshot.windows,
                    backingStore: first.screenshot.backingStore,
                    document: first.screenshot.document,
                    activation: activation,
                    recognized: first.screenshot.recognized,
                )
                return [Recording.KeyFrame(at: first.at, changed: first.changed, screenshot: withActivation, markers: first.markers)] + keyFrames.dropFirst()
            }
            return keyFrames
        }
        let snapshot = state.withLock { held in held }
        let value: Result<Value, AutomationError> =
            if let ran = snapshot.ran {
                ran
            } else if runBodyOnStreamFailure {
                await Result { () async throws(AutomationError) -> Value in
                    try await run { _ in }
                }
            } else {
                frames.flatMap { _ in .failure(AutomationError(subject: "recording", reason: .absent)) }
            }
        return (value: value, frames: frames, restored: snapshot.unrestored)
    }
}
