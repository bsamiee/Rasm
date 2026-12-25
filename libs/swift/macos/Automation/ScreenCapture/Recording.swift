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
internal import MemberwiseInit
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

    @MemberwiseInit(.public) public struct Options: Decodable, Sendable {
        public let source: Capture.Source
        public let keyFrameLimit: KeyFrameLimit
        public var longestSide: Capture.LongestSide? = nil
        public var movie: URL? = nil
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

private struct HostTime: Sendable {
    private let anchor = (date: Date.now, time: CMClock.hostTimeClock.time)

    var now: Date { date(of: CMClock.hostTimeClock.time) }

    func date(of frame: StreamedWindowFrame) -> Date { frame.info.displayTime.map { time in date(of: CMClock.convertSystemUnitsToHostTime(time)) } ?? now }

    private func date(of time: CMTime) -> Date {
        let elapsed = (time - anchor.time).seconds
        return anchor.date.addingTimeInterval(elapsed.isFinite ? elapsed : 0)
    }
}

private struct Sample: Sendable {
    let frame: StreamedWindowFrame
    let at: Date
    var changed: CGRect
}

private struct RecordedFrame: Sendable {
    let image: CGImage
    let at: Date
    let bounds: CGRect
    let changed: CGRect?

    init(_ sample: Sample) async throws(AutomationError) {
        let raster = sample.frame.image
        let space = raster.colorSpace.flatMap { space in space.model == .rgb && space.supportsOutput ? space : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)
        let region = sample.changed.intersection(sample.frame.bounds)
        image = try await AutomationError.catching { try await CapturePlan.imageContext.cgImage(of: raster, in: raster.extent, format: .RGBA8, colorSpace: space) }
        at = sample.at
        bounds = sample.frame.bounds
        changed = region.isEmpty ? nil : region
    }

    init(image: CGImage, at: Date, bounds: CGRect, changed: CGRect?) { (self.image, self.at, self.bounds, self.changed) = (image, at, bounds, changed) }
}

private struct Selection: Sendable {
    let windows: [CGWindowID]
    let document: URL?
    let limit: Int
    let time: HostTime
    var kept: [RecordedFrame]
    var pending: Sample?
    var markers: [Recording.KeyFrame.Marker] = []

    mutating func take(_ change: CaptureStream.Change) async throws(AutomationError) {
        switch change.frame {
        case let frame?:
            let dirty = change.changed ?? frame.bounds
            let joint = pending.map { previous in previous.frame.bounds == frame.bounds ? dirty.union(previous.changed).intersection(frame.bounds) : frame.bounds }
            let shown = time.date(of: frame)
            pending = Sample(frame: frame, at: max(shown, pending?.at ?? kept.last?.at ?? shown), changed: joint ?? dirty)
        case nil: ()
        }
        let settled = change.isSettled ? pending.take() : nil
        try await retain(settled)
    }

    mutating func retain(_ sample: Sample?) async throws(AutomationError) {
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
            try await LoginSession.require()
            return try await Capture.granted { () async throws(AutomationError) in
                try await presenting(options.source.element.map { ref in [ref] } ?? [], foreground: nil) { _ async -> Result<Selection, AutomationError> in
                    await Result { () async throws(AutomationError) -> Selection in
                        let requested = options.source.windows.map { numbers in Array(numbers.uniqued()) }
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
                        let framing = try Recording.Framing(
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
                        let movie = try options.movie.map { url throws(AutomationError) in
                            let file = SCRecordingOutputConfiguration()
                            let type = UTType(filenameExtension: url.pathExtension)
                            file.outputURL = url
                            file.outputFileType =
                                switch file.availableOutputFileTypes.first(where: { available in UTType(available.rawValue) == type }) {
                                case let available?: available
                                case nil: throw .noEncoder(url, supportedTypes: file.availableOutputFileTypes.compactMap { available in UTType(available.rawValue) })
                                }
                            return CaptureStream.Recording(configuration: file, finishTimeout: policy.recordingTimeout)
                        }
                        let activity = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: label)
                        defer { ProcessInfo.processInfo.endActivity(activity) }
                        let time = HostTime()
                        let marks = Mutex<[Recording.KeyFrame.Marker]>([])
                        let bound = policy.recordingTimeout
                        var consumed = Result<Selection, AutomationError>.failure(.cancelled)
                        let streamed = await Result { () async throws(WindowServerError) in
                            try await CaptureService.stream(filter, configuration: configuration, recording: movie) { stream async throws(WindowServerError) in
                                consumed = await Result { () async throws(AutomationError) -> Selection in
                                    let opening = try await Task.withDeadline(in: bound) { () async throws(AutomationError) -> RecordedFrame? in
                                        let shown = try await AutomationError.catching { try await stream.changes.first { change in change.frame != nil }?.frame }
                                        switch shown {
                                        case let frame?: return try await RecordedFrame(Sample(frame: frame, at: time.date(of: frame), changed: frame.bounds))
                                        case nil: return nil
                                        }
                                    }
                                    let first: RecordedFrame =
                                        switch opening {
                                        case let frame??: RecordedFrame(image: frame.image, at: frame.at, bounds: frame.bounds, changed: nil)
                                        case .some(nil): throw .cancelled
                                        case nil: throw .unanswered
                                        }
                                    let selection = Selection(
                                        windows: windows, document: windows.firstNonNil { number in documents[number] }, limit: options.keyFrameLimit.rawValue, time: time, kept: [first])
                                    let folded = Deferred<Selection, AutomationError>()
                                    return try await Task.race(
                                        { () async throws(AutomationError) -> Selection in
                                            try AutomationError.checkCancellation()
                                            let events = self.live.stream().compactMap(\.event)
                                            async let _ = events.forEach { event in marks.withLock { held in held.append(.event(event)) } }
                                            try AutomationError.checkCancellation()
                                            let outcome = await Result { () async throws(AutomationError) -> Value in
                                                try await run { index in marks.withLock { held in held.append(.step(index: index, at: time.now)) } }
                                            }
                                            ran.withLock { held in held = outcome }
                                            let markers = marks.withLock(\.self)
                                            stream.finish()
                                            var selection = try await folded.value()
                                            selection.markers = markers
                                            let pending = selection.pending.take()
                                            try await selection.retain(pending)
                                            return selection
                                        },
                                        against: {
                                            let read = await Result { () async throws(AutomationError) -> Selection in
                                                try await AutomationError.catching { try await stream.changes.reduce(into: selection) { held, change in try await held.take(change) } }
                                            }
                                            switch (read, ran.withLock { held in held != nil }) {
                                            case (.success(let selection), true):
                                                folded.resolve(selection)
                                                return nil
                                            case (.success, false): return .failure(.cancelled)
                                            case (.failure(let failure), _): return .failure(failure)
                                            }
                                        })
                                }
                            }
                        }
                        switch (consumed, streamed) {
                        case (_, .success): return try consumed.get()
                        case (.failure(let failure), .failure(let ended)) where failure != .cancelled && failure != AutomationError(ended): throw failure.adding([AutomationError(ended)])
                        case (_, .failure(let ended)): throw AutomationError(ended)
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
