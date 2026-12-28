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
internal import Imaging
internal import MemberwiseInit
internal import Processes
internal import Rendering
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import Synchronization
internal import UniformTypeIdentifiers
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RECORDING]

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
            let sole = wanted.count == 1 ? wanted.first : nil
            let first = sole.flatMap { number in stack.firstIndex { row in row.onScreen && row.number == number } }
            let intersecting = displays.lazy.filter(area.intersects).prefix(2)
            self =
                switch sole {
                case let number? where first == nil || intersecting.count != 1 || intersecting.first?.contains(area) != true: .window(number)
                default: stack[..<(first ?? stack.endIndex)].contains { row in row.onScreen && !wanted.contains(row.number) && row.frame.intersects(area) } ? .windows : .application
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

// --- [FRAME_SELECTION]

private struct RecordingClock: Sendable {
    private let anchor = (date: Date.now, time: CMClock.hostTimeClock.time)

    var now: Date { date(of: CMClock.hostTimeClock.time) }

    func date(of frame: StreamedWindowFrame) -> Date { frame.info.displayTime.map { time in date(of: CMClock.convertSystemUnitsToHostTime(time)) } ?? now }

    private func date(of time: CMTime) -> Date {
        let elapsed = (time - anchor.time).seconds
        return anchor.date.addingTimeInterval(elapsed.isFinite ? elapsed : 0)
    }
}

private struct WindowFrameSample: Sendable {
    let frame: StreamedWindowFrame
    let at: Date
    let changed: CGRect
}

private struct RecordedFrame: Sendable {
    let image: CGImage
    let at: Date
    let bounds: CGRect
    let changed: CGRect?
}

extension RecordedFrame {
    init(_ sample: WindowFrameSample, viewport: CGRect?, longestSide: Capture.LongestSide?) async throws(AutomationError) {
        let raster = sample.frame.image
        let space = raster.colorSpace.flatMap { space in space.model == .rgb && space.supportsOutput ? space : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)
        let source = sample.frame.bounds
        let region = viewport?.offsetBy(dx: source.minX, dy: source.minY) ?? source
        let extent = raster.extent
        let crop =
            switch region.capturePixels(in: source, size: extent.size, aligning: .alignAllEdgesInward) {
            case let crop?: crop
            case nil: throw AutomationError.outsideWindow
            }
        let pixels = crop.pixels.flippedTopLeft(in: CGRect(origin: .zero, size: extent.size)).offsetBy(dx: extent.minX, dy: extent.minY)
        let image = try await AutomationError.catching {
            let clipped = raster.cropped(to: pixels)
            let result = try longestSide.map { try clipped.fitted(longestSide: $0.rawValue).image } ?? clipped
            return try await CapturePlan.imageContext.cgImage(of: result, in: result.extent, format: .RGBA8, colorSpace: space)
        }
        let dirty = sample.changed.intersection(crop.frame)
        self.init(image: image, at: sample.at, bounds: crop.frame, changed: dirty.isEmpty ? nil : dirty)
    }
}

private struct KeyFrameSelection: Sendable {
    let windows: [CGWindowID]
    let document: URL?
    let limit: Int
    let time: RecordingClock
    let viewport: CGRect?
    let longestSide: Capture.LongestSide?
    var kept: [RecordedFrame]
    var lastBounds: CGRect
    var pending: WindowFrameSample?
    var markers: [Recording.KeyFrame.Marker] = []

    mutating func take(_ change: CaptureStream.Change) async throws(AutomationError) {
        pending =
            change.frame.flatMap { frame -> WindowFrameSample? in
                let bounds = frame.bounds
                let visible = viewport?.offsetBy(dx: bounds.minX, dy: bounds.minY) ?? bounds
                let dirty =
                    switch change.changed {
                    case let region? where (pending?.frame.bounds ?? lastBounds) == bounds: region.intersection(visible).union(pending?.changed ?? .null)
                    default: bounds
                    }
                let shown = time.date(of: frame)
                return dirty.isEmpty ? nil : WindowFrameSample(frame: frame, at: max(shown, pending?.at ?? kept.last?.at ?? shown), changed: dirty)
            } ?? pending
        switch change.isSettled {
        case true: try await settle()
        case false: ()
        }
    }

    mutating func settle() async throws(AutomationError) {
        switch pending.take() {
        case nil: return
        case let sample?:
            kept.append(try await RecordedFrame(sample, viewport: viewport, longestSide: longestSide))
            lastBounds = sample.frame.bounds
        }
        switch kept.count {
        case ...limit: return
        default:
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
            let change = index == kept.indices.last ? nil : shown.changed
            let (image, frame) = change.flatMap { shown.image.captureCrop($0, in: shown.bounds) } ?? (shown.image, shown.bounds)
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
        let process = instance.process
        let pid = process.pid
        let documents = self.documents()
        let recorded = await Result { () async throws(AutomationError) in
            try requireOpen()
            try await LoginSession.require()
            return try await Capture.granted { () async throws(AutomationError) in
                try await withCaptureSource(options.source) { () async -> Result<KeyFrameSelection, AutomationError> in
                    await Result { () async throws(AutomationError) -> KeyFrameSelection in
                        let requested = options.source.windows.map { numbers in Array(numbers.uniqued()) }
                        let content = try await CapturePlan.shareable(onScreenWindowsOnly: requested.map { $0.count != 1 } ?? (options.source.element == nil && options.source.region?.window == nil))
                        let plans: [CapturePlan] =
                            switch requested {
                            case .some: []
                            case nil: try await capturePlan(options.source, showing: true, content: content).map { plan throws(AutomationError) in try plan.get() }
                            }
                        let windows = requested ?? Array(plans.flatMap(\.windows).uniqued())
                        let label = "\(SCStream.self) of \(windows.map { number in "window \(number)" }.formatted(.list(type: .and)))"
                        let wanted = Set(windows)
                        let owners = Dictionary(plans.flatMap { plan in plan.windows.map { number in (number, plan.ownerPID) } }) { first, _ in first }
                        let recorded = Set(owners.values).union([pid])
                        let selected = content.windows.filter { window in wanted.contains(window.windowID) && window.owningApplication?.processID == (owners[window.windowID] ?? pid) }
                        let frames = requested.map { _ in selected.map(\.frame) } ?? plans.map(\.frame)
                        let area = frames.reduce(CGRect.null) { joint, frame in joint.union(frame) }
                        let displays = content.displays.filter { display in display.frame.intersects(area) }
                        let framing = try Recording.Framing(
                            wanted, over: area, on: displays.map(\.frame), among: InstanceState.Window.listed(in: connection, reading: []) { row in recorded.contains(row.owner) })
                        let (filter, display, viewport): (SCContentFilter, SCDisplay?, CGRect?) =
                            switch (selected.first, selected.count == wanted.count, framing, displays.first, displays.count) {
                            case (nil, _, _, _, _), (_, false, _, _, _): throw .absent
                            case (let window?, true, .window, _, _) where requested == nil:
                                switch (options.movie, displays.count) {
                                case (.some, 2...): throw .spansDisplays
                                case (.some, _) where displays.first?.frame.contains(area) != true: throw .outsideDisplays
                                case (.some, _): throw .noBackingStore
                                case (nil, _): (SCContentFilter(desktopIndependentWindow: window), nil, area.offsetBy(dx: -window.frame.minX, dy: -window.frame.minY))
                                }
                            case (let window?, true, .window, _, _): (SCContentFilter(desktopIndependentWindow: window), nil, nil)
                            case (_, true, _, nil, _): throw .outsideDisplays
                            case (let window?, true, .application, let display?, 1) where requested != nil:
                                switch window.owningApplication {
                                case let owner?: (SCContentFilter(display: display, including: [owner], exceptingWindows: []), display, nil)
                                case nil: throw .absent
                                }
                            case (_, true, _, let display?, 1): (SCContentFilter(display: display, including: selected), display, nil)
                            case (_, true, _, .some, _): throw .spansDisplays
                            }
                        let shown = display.map { area.intersection($0.frame) } ?? selected.first?.frame ?? filter.contentRect
                        let size =
                            switch fittedPixelSize(for: shown, at: CGFloat(filter.pointPixelScale), longestSide: viewport == nil ? options.longestSide?.rawValue : nil) {
                            case let size?: size
                            case nil: throw AutomationError(CGError.illegalArgument)
                            }
                        let configuration = SCStreamConfiguration()
                        configuration.width = size.width
                        configuration.height = size.height
                        configuration.showsCursor = false
                        configuration.includeChildWindows = false
                        configuration.ignoreGlobalClipSingleWindow = true
                        configuration.ignoreShadowsSingleWindow = true
                        configuration.ignoreShadowsDisplay = true
                        configuration.sourceRect = display.map { shown.offsetBy(dx: -$0.frame.minX, dy: -$0.frame.minY) } ?? .zero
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
                        let time = RecordingClock()
                        let marks = Mutex<[Recording.KeyFrame.Marker]>([])
                        let bound = policy.recordingTimeout
                        var consumed = Result<KeyFrameSelection, AutomationError>.failure(.cancelled)
                        let streamed = await Result { () async throws(WindowServerError) in
                            try await CaptureService.stream(
                                filter, configuration: configuration, recording: movie,
                                prepare: { _ in
                                    switch try process.presence() {
                                    case .living: ()
                                    case .gone, .replaced, .zombie: throw WindowServerError.noSuchProcess
                                    }
                                }
                            ) { stream async throws(WindowServerError) in
                                consumed = await Result { () async throws(AutomationError) -> KeyFrameSelection in
                                    let opening = try await Task.withDeadline(in: bound) { () async throws(AutomationError) -> (RecordedFrame, CGRect)? in
                                        let shown = try await AutomationError.catching { try await stream.changes.first { change in change.frame != nil }?.frame }
                                        switch shown {
                                        case let frame?:
                                            return (
                                                try await RecordedFrame(
                                                    WindowFrameSample(frame: frame, at: time.date(of: frame), changed: .null), viewport: viewport, longestSide: options.longestSide), frame.bounds
                                            )
                                        case nil: return nil
                                        }
                                    }
                                    let (first, initialBounds): (RecordedFrame, CGRect) =
                                        switch opening {
                                        case let frame??: frame
                                        case .some(nil): throw .cancelled
                                        case nil: throw .unanswered
                                        }
                                    let selection = KeyFrameSelection(
                                        windows: windows, document: windows.firstNonNil { number in documents[number] }, limit: options.keyFrameLimit.rawValue, time: time, viewport: viewport,
                                        longestSide: options.longestSide, kept: [first], lastBounds: initialBounds)
                                    let folded = Deferred<KeyFrameSelection, AutomationError>()
                                    return try await Task.race(
                                        { () async throws(AutomationError) -> KeyFrameSelection in
                                            try await self.requireOpen()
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
                                            try await selection.settle()
                                            return selection
                                        },
                                        against: {
                                            let read = await Result { () async throws(AutomationError) -> KeyFrameSelection in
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
