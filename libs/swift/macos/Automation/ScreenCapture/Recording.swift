import AVFoundation
import AsyncAlgorithms
import CasePathsCore
import Concurrency
import CoreMedia
import Dispatch
import Encoding
package import Foundation
import Privacy
@unsafe @preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers
import VideoToolbox

// --- [MODELS] --------------------------------------------------------------------------

package enum Recording {
    package struct Options: Decodable, Sendable {
        let source: Capture.Source
        let longestSide: Capture.LongestSide?
        let keyFrameLimit: KeyFrameLimit
    }

    package struct KeyFrameLimit: RawRepresentable, Decodable, Sendable {
        package let rawValue: Int

        package init?(rawValue: Int) {
            guard rawValue > 0 else { return nil }
            self.rawValue = rawValue
        }
    }

    package struct KeyFrame: Encodable, Sendable {
        // --- [ENCODING]

        enum Marker: Encodable, Sendable {
            private enum CodingKeys: CodingKey {
                case index, at
            }

            case step(index: Int, at: Date)
            case event(InstanceEvent)

            var at: Date {
                switch self {
                    case .step(_, let at): at
                    case .event(let event): event.at
                }
            }

            func encode(to encoder: any Encoder) throws {
                switch self {
                    case .step(let index, let at):
                        var fields = try encoder.encodeTag("step", keyedBy: CodingKeys.self)
                        try fields.encode(index, forKey: .index)
                        try fields.encode(at, forKey: .at)
                    case .event(let event):
                        try encoder.encodeTag("event")
                        try event.encode(to: encoder)
                }
            }
        }

        private enum CodingKeys: CodingKey {
            case at, changed, markers
        }

        let at: Date
        var changed: CGRect?
        var screenshot: Capture
        var markers: [Marker] = []

        package func encode(to encoder: any Encoder) throws {
            try screenshot.encode(to: encoder)
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(at, forKey: .at)
            try fields.encodeIfPresent(changed, forKey: .changed)
            try fields.encode(markers, forKey: .markers)
        }

        // --- [SELECTION]

        private enum Arrival: Sendable {
            case drawn(CaptureStreamDelegate.Frame)
            case marked(Marker)
        }

        static func select(
            from frames: some AsyncSequence<CaptureStreamDelegate.Frame, Never> & Sendable,
            marking markers: some AsyncSequence<Marker, Never> & Sendable,
            after start: Self,
            keeping limit: KeyFrameLimit,
        ) async -> [Self] {
            let settling = CaptureStreamDelegate.Frame(status: .idle, at: .now, dirty: [], image: nil)
            let drawn = chain(frames.map { frame -> Arrival? in .drawn(frame) }, [Arrival?.some(.drawn(settling)), nil].async)
            let arrivals = merge(drawn, markers.map { marker -> Arrival? in .marked(marker) })
            var kept: [Self] = [start]
            var pending: (image: CGImage, at: Date, changed: CGRect)?
            for await arrival in arrivals.prefix(while: { arrival in arrival != nil }).compactMap(\.self) {
                let frame: CaptureStreamDelegate.Frame
                switch arrival {
                    case .marked(let marker):
                        kept[kept.count - 1].markers.append(marker)
                        continue
                    case .drawn(let drawn): frame = drawn
                }
                let changed: CGRect = frame.dirty.reduce(pending?.changed ?? CGRect.null) { joint, region in joint.union(region) }
                if frame.status == .complete, let image = frame.image { pending = (image, frame.at, changed) }
                guard frame.status == .idle, let completed = exchange(&pending, with: nil), !completed.changed.isNull else { continue }
                let last: Int = kept.count - 1
                let split: Int = kept[last].markers.firstIndex { marker in marker.at >= completed.at } ?? kept[last].markers.endIndex
                let following: [Marker] = Array(kept[last].markers[split...])
                kept[last].markers.removeSubrange(split...)
                let shot: Capture = start.screenshot
                let screenshot = Capture(image: completed.image, frame: shot.frame, windows: shot.windows, backingStore: false, document: shot.document, activation: nil, recognized: nil)
                kept.append(Self(at: completed.at, changed: completed.changed, screenshot: screenshot, markers: following))
                guard kept.count > limit.rawValue else { continue }
                if limit.rawValue == 1 {
                    let dropped = kept.removeFirst()
                    kept[0].markers = dropped.markers + kept[0].markers
                    continue
                }
                let areas: [CGFloat] = kept.map { frame in frame.changed.map { rect in rect.width * rect.height } ?? 0 }
                guard let dropped = kept.indices.dropFirst().dropLast().min(by: { first, second in areas[first] < areas[second] }) else { continue }
                let merged: Self = kept.remove(at: dropped)
                kept[dropped - 1].markers += merged.markers
                kept[dropped].changed = [merged.changed, kept[dropped].changed].compactMap(\.self).reduce(CGRect.null) { joint, region in joint.union(region) }
            }
            let shown: ArraySlice<Self> = kept.suffix(limit.rawValue)
            return shown.indices.map { index in
                let frame: Self = shown[index]
                let changed: CGRect? = index == shown.startIndex ? nil : frame.changed
                let shot: Capture = frame.screenshot
                let cropped: Capture? = (index < shown.endIndex - 1 ? changed : nil).flatMap { change in
                    guard shot.image.width > 0, shot.image.height > 0, shot.frame.width > 0, shot.frame.height > 0 else { return nil }
                    let scale = CGAffineTransform(scaleX: CGFloat(shot.image.width) / shot.frame.width, y: CGFloat(shot.image.height) / shot.frame.height)
                    let whole = CGRect(x: 0, y: 0, width: shot.image.width, height: shot.image.height)
                    let pixels: CGRect = change.offsetBy(dx: -shot.frame.minX, dy: -shot.frame.minY).applying(scale).integral.intersection(whole)
                    guard !pixels.isNull, !pixels.isEmpty else { return nil }
                    return shot.image.cropping(to: pixels).map { image in
                        let area: CGRect = pixels.applying(scale.inverted()).offsetBy(dx: shot.frame.minX, dy: shot.frame.minY)
                        return Capture(image: image, frame: area, windows: shot.windows, backingStore: shot.backingStore, document: shot.document, activation: shot.activation, recognized: nil)
                    }
                }
                return Self(at: frame.at, changed: changed, screenshot: cropped ?? shot, markers: frame.markers)
            }
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

final class CaptureStreamDelegate: NSObject, SCStreamOutput, SCStreamDelegate, SCRecordingOutputDelegate, Sendable {
    // --- [FRAMES]

    struct Frame: Sendable {
        let status: SCFrameStatus
        let at: Date
        let dirty: [CGRect]
        let image: CGImage?
    }

    let first = AsyncStream<Result<Frame, AutomationError>>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let outcomes = AsyncStream<Result<Void, AutomationError>>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let subject: String
    private let area: CGRect
    private let broadcast = Broadcast<Frame>()

    init(showing area: CGRect, subject: String) { (self.area, self.subject) = (area, subject) }

    func frames() -> AsyncStream<Frame> { broadcast.stream() }

    func finish() { broadcast.finish() }

    func close() {
        broadcast.finish()
        first.continuation.finish()
        outcomes.continuation.finish()
    }

    // --- [DELEGATE]

    func stream(_: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of _: SCStreamOutputType) {
        let info: [SCStreamFrameInfo: Any]? = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        guard let status = (info?[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:)) else { return }
        let content: CGRect? = (info?[.contentRect] as? [String: Any]).flatMap { fields in CGRect(dictionaryRepresentation: fields as CFDictionary) }
        let scale: CGFloat? = info?[.scaleFactor] as? CGFloat
        let shrink: CGFloat? = info?[.contentScale] as? CGFloat
        let placing: CGAffineTransform? =
            if let content, let scale, let shrink, scale > 0, shrink > 0 {
                CGAffineTransform(translationX: area.minX - content.minX / shrink, y: area.minY - content.minY / shrink).scaledBy(x: 1 / (scale * shrink), y: 1 / (scale * shrink))
            } else {
                nil
            }
        let listed: [Any] = info?[.dirtyRects] as? [Any] ?? []
        let rects: [CGRect] = listed.compactMap { entry in
            (entry as? NSValue)?.rectValue ?? (entry as? [String: Any]).flatMap { fields in CGRect(dictionaryRepresentation: fields as CFDictionary) }
        }
        let drawn: [CGRect] = rects.filter { rect in !rect.isEmpty }
        let dirty: [CGRect] = placing.map { placing in drawn.map { rect in rect.applying(placing) } } ?? []
        let pixels: CVPixelBuffer? = status == .complete ? sampleBuffer.imageBuffer : nil
        let image: CGImage?
        if let pixels {
            var converted: CGImage?
            let created = unsafe VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &converted)
            image = created == noErr ? converted : nil
        } else {
            image = nil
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
        broadcast.yield(frame)
    }

    func stream(_: SCStream, didStopWithError error: any Error) { fail(.foundation(error as NSError)) }

    func recordingOutputDidFinishRecording(_: SCRecordingOutput) {
        outcomes.continuation.yield(.success(()))
        outcomes.continuation.finish()
    }

    func recordingOutput(_: SCRecordingOutput, didFailWithError error: any Error) { fail(.foundation(error as NSError)) }

    private func fail(_ reason: AutomationError.Reason) {
        let failure = AutomationError(subject: subject, reason: reason)
        first.continuation.yield(.failure(failure))
        first.continuation.finish()
        outcomes.continuation.yield(.failure(failure))
        outcomes.continuation.finish()
        broadcast.finish()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    nonisolated func stream<Value>(
        _ source: Capture.Source,
        longestSide: Capture.LongestSide? = nil,
        movie: URL? = nil,
        while body: (_ output: CaptureStreamDelegate, _ start: CaptureStreamDelegate.Frame, _ shown: (frame: CGRect, windows: [CGWindowID])) async throws(AutomationError) -> Value,
    ) async throws(AutomationError) -> (value: Value, activation: ActivationState?, restored: AutomationError?) {
        if let missing = Permission.screenCapture.missing { throw AutomationError(subject: "recording", reason: .privacy(missing)) }
        return try await presenting(source.ref) { (menus: [Container]) async throws(AutomationError) -> Value in
            let initial = try await capturePlan(source, showing: menus)
            let planned: [CapturePlan] = try initial.plans.map { plan throws(AutomationError) in try plan.get() }
            let area: CGRect = planned.map(\.frame).reduce(CGRect.null) { area, next in area.union(next) }
            let resolved: (plan: CapturePlan, content: SCShareableContent?)
            if planned.count > 1 {
                let merged = try await capturePlan(.region(frame: area), showing: [], reusing: initial.content)
                guard let first = try merged.plans.first?.get() else { throw AutomationError(subject: "window for \(SCStream.self)", reason: .absent) }
                resolved = (first, merged.content)
            } else if let first = planned.first {
                resolved = (first, initial.content)
            } else {
                throw AutomationError(subject: "window for \(SCStream.self)", reason: .absent)
            }
            let joint = resolved.plan
            let subject = "\(SCStream.self) of \(joint.subject)"
            let unshown = AutomationError(subject: "window for \(subject)", reason: .absent)
            let (windows, display): ([SCWindow], SCDisplay) =
                switch joint.content {
                    case .composite(_, let windows, let displays) where displays.count == 1: (windows, displays[0])
                    case .composite(_, _, let displays) where displays.isEmpty: throw unshown
                    case .composite, .displays: throw AutomationError(subject: subject, reason: .spansDisplays)
                    case .region, .backingStore: throw unshown
                }
            guard let application = windows.first?.owningApplication else { throw unshown }
            let bound: Duration = messagingTimeout * 2
            let (expired, cancelled) = (AutomationError(subject: subject, reason: .unanswered), AutomationError(subject: subject, reason: .cancelled))
            let content: SCShareableContent = if let cached = resolved.content { cached } else { try await CapturePlan.shareable() }
            let others: [SCRunningApplication] = content.applications.filter { running in running.processID != application.processID }
            let filter = SCContentFilter(display: display, excludingApplications: others, exceptingWindows: [])
            let shown: CGRect = joint.frame.intersection(display.frame)
            guard !shown.isEmpty else { throw unshown }
            let size: (width: Int, height: Int) = CapturePlan(content: joint.content, frame: shown, subject: joint.subject).fit(at: CGFloat(filter.pointPixelScale), longestSide: longestSide)
            let configuration = SCStreamConfiguration()
            configuration.showsCursor = false
            configuration.showMouseClicks = movie != nil
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
            configuration.shouldBeOpaque = true
            configuration.ignoreShadowsDisplay = true
            configuration.width = size.width
            configuration.height = size.height
            configuration.sourceRect = shown.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
            let output = CaptureStreamDelegate(showing: shown, subject: subject)
            let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
            let file = SCRecordingOutputConfiguration()
            let type: AVFileType? = movie.flatMap { movie in UTType(filenameExtension: movie.pathExtension) }.map { type in AVFileType(type.identifier) }
            switch (movie, type) {
                case (.none, _): break
                case (.some(let movie), .some(let type)) where file.availableOutputFileTypes.contains(type): (file.outputURL, file.outputFileType) = (movie, type)
                case (.some(let movie), _):
                    let written: [String] = file.availableOutputFileTypes.compactMap { available in UTType(available.rawValue)?.preferredFilenameExtension }
                    throw AutomationError(subject: movie.path(percentEncoded: false), reason: .noEncoder(extensions: written))
            }
            let recorder: SCRecordingOutput? = movie.map { _ in SCRecordingOutput(configuration: file, delegate: output) }
            let activity = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: subject)
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let sampleQueue = DispatchQueue(label: "\(CaptureStreamDelegate.self).samples", qos: .userInitiated)
            var streamOutputAdded = false
            var recordingOutputAdded = false
            defer {
                if recordingOutputAdded, let recorder {
                    do { try stream.removeRecordingOutput(recorder) } catch {}
                }
                if streamOutputAdded {
                    do { try stream.removeStreamOutput(output, type: .screen) } catch {}
                }
                output.close()
            }
            do {
                try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: sampleQueue)
                streamOutputAdded = true
                if let recorder {
                    try stream.addRecordingOutput(recorder)
                    recordingOutputAdded = true
                }
            } catch {
                throw AutomationError(subject: subject, reason: .foundation(error as NSError))
            }
            let ran: Result<Value, AutomationError> = await Result { () async throws(AutomationError) -> Value in
                try await Task.withTimeout(bound, expired: expired) { () async throws(AutomationError) in
                    do { try await stream.startCapture() } catch is CancellationError { throw cancelled } catch {
                        throw AutomationError(subject: subject, reason: .foundation(error as NSError))
                    }
                }
                let start: CaptureStreamDelegate.Frame = try await Task.withTimeout(bound, expired: expired) { () async throws(AutomationError) -> CaptureStreamDelegate.Frame in
                    let first: Result<CaptureStreamDelegate.Frame, AutomationError> = await output.first.stream.first { _ in true } ?? .failure(cancelled)
                    return try first.get()
                }
                return try await body(output, start, (shown, joint.windows))
            }
            let wasCapturing: Bool = stream.isCapturing
            let stopping: Result<Void, AutomationError> = await withTaskCancellationShield {
                await Result { () async throws(AutomationError) in
                    guard wasCapturing else { return }
                    try await Task.withTimeout(bound, expired: expired) { () async throws(AutomationError) in
                        do { try await stream.stopCapture() } catch is CancellationError { throw cancelled } catch {
                            throw AutomationError(subject: subject, reason: .foundation(error as NSError))
                        }
                    }
                }
            }
            output.finish()
            switch (stopping, recorder != nil && wasCapturing) {
                case (.success, true): break
                case (.success, false), (.failure, _): output.outcomes.continuation.yield(stopping)
            }
            let ended: Result<Void, AutomationError> = await withTaskCancellationShield {
                await Result { () async throws(AutomationError) in
                    try await Task.withTimeout(bound, expired: expired) { () async throws(AutomationError) in
                        let outcome: Result<Void, AutomationError> = await output.outcomes.stream.first { _ in true } ?? .failure(cancelled)
                        try outcome.get()
                    }
                }
            }
            let value: Value = try ran.get()
            try ended.get()
            return value
        }
    }

    package nonisolated func record<Value>(
        _ source: Capture.Source,
        keyFrames limit: Recording.KeyFrameLimit,
        longestSide: Capture.LongestSide? = nil,
        movie: URL? = nil,
        runBodyOnStreamFailure: Bool = false,
        while body: (_ began: @escaping @Sendable (Int) -> Void) async throws(AutomationError) -> Value,
    ) async -> (value: Result<Value, AutomationError>, frames: Result<[Recording.KeyFrame], AutomationError>, restored: AutomationError?) {
        var ran: Result<Value, AutomationError>?
        var unrestored: AutomationError?
        let frames: Result<[Recording.KeyFrame], AutomationError> = await Result { () async throws(AutomationError) -> [Recording.KeyFrame] in
            let documents: [CGWindowID: URL] = await self.documents()
            let (keyFrames, activation, restored) = try await stream(source, longestSide: longestSide, movie: movie) {
                (output: CaptureStreamDelegate, start: CaptureStreamDelegate.Frame, shown: (frame: CGRect, windows: [CGWindowID])) async throws(AutomationError) -> [Recording.KeyFrame] in
                guard let image = start.image else { throw AutomationError(subject: "image of \(output.subject)", reason: .absent) }
                let document: URL? = shown.windows.lazy.compactMap { number in documents[number] }.first
                let screenshot = Capture(image: image, frame: shown.frame, windows: shown.windows, backingStore: false, document: document, activation: nil, recognized: nil)
                let (steps, stepping) = AsyncStream<Recording.KeyFrame.Marker>.makeStream()
                let events = await messages().compactMap { message in message[case: \.event] }
                let markers = merge(events.filter { event in event.isPushed && !event.change.is(\.started) }.map(Recording.KeyFrame.Marker.event), steps)
                let drawn: AsyncStream<CaptureStreamDelegate.Frame> = output.frames()
                async let keyFrames: [Recording.KeyFrame] = Recording.KeyFrame.select(
                    from: drawn,
                    marking: markers,
                    after: Recording.KeyFrame(at: start.at, changed: nil, screenshot: screenshot),
                    keeping: limit,
                )
                ran = await Result { () async throws(AutomationError) -> Value in try await body { index in stepping.yield(.step(index: index, at: .now)) } }
                stepping.finish()
                output.finish()
                return await keyFrames
            }
            unrestored = restored
            return keyFrames.map { keyFrame in
                var presented: Recording.KeyFrame = keyFrame
                presented.screenshot.activation = activation
                return presented
            }
        }
        let value: Result<Value, AutomationError>
        if let ran {
            value = ran
        } else if runBodyOnStreamFailure {
            value = await Result { () async throws(AutomationError) -> Value in try await body { _ in } }
        } else if case .failure(let failure) = frames {
            value = .failure(failure)
        } else {
            value = await Result { () async throws(AutomationError) -> Value in try await body { _ in } }
        }
        return (value, frames, unrestored)
    }
}
