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
internal import Host
internal import Imaging
internal import MemberwiseInit
internal import Processes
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
        public let keyFrameLimit: PositiveInteger
        public var longestSide: PositiveInteger? = nil
        public var movie: URL? = nil
    }

    public struct KeyFrame: Encodable, Sendable {
        @TaggedEncodable public enum Marker: Sendable {
            case step(index: Int, at: Date)
            case event(InstanceEvent)

            public var at: Date {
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
        public let markers: [Marker]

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

struct RecordingClock: Sendable {
    private let anchor: (date: Date, time: CMTime)
    private let host: @Sendable () -> CMTime

    init(date: Date = .now, host: @escaping @Sendable () -> CMTime = { CMClock.hostTimeClock.time }) { (anchor, self.host) = ((date, host()), host) }

    var now: Date { date(of: host()) }

    func date(of frame: StreamedWindowFrame) -> Date { frame.info.displayTime.map { time in date(of: CMClock.convertSystemUnitsToHostTime(time)) } ?? now }

    private func date(of time: CMTime) -> Date {
        let elapsed = (time - anchor.time).seconds
        return anchor.date.addingTimeInterval(elapsed.isFinite ? elapsed : 0)
    }
}

struct WindowFrameSample: Sendable {
    let frame: StreamedWindowFrame
    let at: Date
    let changed: CGRect
}

struct RecordedFrame: Sendable {
    let image: CGImage
    let at: Date
    let bounds: CGRect
    let changed: CGRect?
}

extension RecordedFrame {
    init(_ sample: WindowFrameSample, viewport: CGRect?, longestSide: PositiveInteger?, using context: CIContext) async throws(AutomationError) {
        let raster = sample.frame.image
        let space = raster.colorSpace.flatMap { space in space.model == .rgb && space.supportsOutput ? space : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)
        let source = sample.frame.bounds
        let region = viewport?.offsetBy(dx: source.minX, dy: source.minY) ?? source
        let extent = raster.extent
        let crop = try AutomationError.require(region.capturePixels(in: source, size: extent.size, aligning: .alignAllEdgesInward), or: .outsideWindow)
        let pixels = crop.pixels.flippedTopLeft(in: CGRect(origin: .zero, size: extent.size)).offsetBy(dx: extent.minX, dy: extent.minY)
        let image = try await AutomationError.catching {
            let clipped = raster.cropped(to: pixels)
            let result = try longestSide.map { try clipped.fitted(longestSide: $0.rawValue).image } ?? clipped
            return try await context.cgImage(of: result, in: result.extent, format: .RGBA8, colorSpace: space)
        }
        let dirty = sample.changed.intersection(crop.frame)
        self.init(image: image, at: sample.at, bounds: crop.frame, changed: dirty.isEmpty ? nil : dirty)
    }
}

struct KeyFrameSelection: Sendable {
    let windows: [CGWindowID]
    let document: URL?
    let limit: Int
    let time: RecordingClock
    let viewport: CGRect?
    let longestSide: PositiveInteger?
    let context: CIContext
    var kept: [RecordedFrame] = []
    var lastBounds: CGRect = .null
    var pending: WindowFrameSample?
    var markers: [(shown: Date, marker: Recording.KeyFrame.Marker)] = []

    func opening(with frame: StreamedWindowFrame) async throws(AutomationError) -> Self {
        var opened = self
        try await opened.retain(WindowFrameSample(frame: frame, at: time.date(of: frame), changed: .null))
        return opened
    }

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
        let ready = change.isSettled ? pending.take() : nil
        try await retain(ready)
    }

    mutating func settle() async throws(AutomationError) {
        let ready = pending.take()
        try await retain(ready)
    }

    private mutating func retain(_ sample: WindowFrameSample?) async throws(AutomationError) {
        switch sample {
        case nil: return
        case let sample?:
            kept.append(try await RecordedFrame(sample, viewport: viewport, longestSide: longestSide, using: context))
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
        let owners = Dictionary(grouping: markers) { mark in max(kept.partitioningIndex { frame in frame.at > mark.shown } - 1, kept.startIndex) }
        return kept.indexed().map { index, shown in
            let change = index == kept.indices.last ? nil : shown.changed
            let (image, frame) = change.flatMap { shown.image.captureCrop($0, in: shown.bounds) } ?? (shown.image, shown.bounds)
            return Recording.KeyFrame(
                at: shown.at, changed: shown.changed, screenshot: Capture(image: image, frame: frame, windows: windows, document: document, activation: index == kept.startIndex ? activation : nil),
                markers: owners[index]?.map(\.marker) ?? [])
        }
    }
}

extension Recording {
    static func consume<Value: Sendable>(
        into seed: KeyFrameSelection, within bound: Duration, clock: some Clock<Duration> = SuspendingClock(),
        opening first: @escaping @Sendable () async throws(AutomationError) -> StreamedWindowFrame?,
        folding fold: @escaping @Sendable (KeyFrameSelection) async throws(AutomationError) -> KeyFrameSelection, finish: @escaping @Sendable () -> Void,
        register: @escaping @Sendable (UUID, @escaping @Sendable (InstanceEvent) -> Void) async throws(AutomationError) -> Void, unregister: @escaping @Sendable (UUID) async -> Void,
        completed: @escaping @Sendable (Result<Value, AutomationError>) -> Void, run: @escaping @Sendable (@escaping @Sendable (Int) -> Void) async throws(AutomationError) -> Value
    ) async throws(AutomationError) -> KeyFrameSelection {
        let time = seed.time
        let marks = Mutex<[(shown: Date, marker: KeyFrame.Marker)]?>([])
        let opened = try await Task.withDeadline(in: bound, clock: clock) { () async throws(AutomationError) -> KeyFrameSelection? in
            switch try await first() {
            case let frame?: try await seed.opening(with: frame)
            case nil: nil
            }
        }
        let opening = try AutomationError.require(AutomationError.require(opened, or: .unanswered), or: .cancelled)
        let folded = Deferred<KeyFrameSelection, AutomationError>()
        return try await Task.race(
            { () async throws(AutomationError) -> KeyFrameSelection in
                let id = UUID()
                try await register(id) { event in marks.withLock { held in held?.append((time.now, .event(event))) } }
                defer { await unregister(id) }
                try AutomationError.checkCancellation()
                let outcome = await Result { () async throws(AutomationError) -> Value in
                    try await run { index in
                        marks.withLock { held in
                            let shown = time.now
                            held?.append((shown, .step(index: index, at: shown)))
                        }
                    }
                }
                let markers = marks.withLock { held in held.take() }
                completed(outcome)
                finish()
                var selection = try await folded.value()
                selection.markers = markers ?? []
                try await selection.settle()
                return selection
            },
            against: {
                let read = await Result { () async throws(AutomationError) -> KeyFrameSelection in try await fold(opening) }
                switch read {
                case .success(let selection) where marks.withLock({ held in held == nil }):
                    folded.resolve(selection)
                    return nil
                case .success: return .failure(.cancelled)
                case .failure(let failure): return .failure(failure)
                }
            })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    private struct RecordingSource {
        let filter: SCContentFilter
        let configuration: SCStreamConfiguration
        let windows: [CGWindowID]
        let viewport: CGRect?
    }

    public func record<Value: Sendable>(
        _ options: Recording.Options, unrecorded: Recording.Unrecorded = .skip, run: @escaping @Sendable (@escaping @Sendable (Int) -> Void) async throws(AutomationError) -> Value
    ) async -> (value: Result<Value, AutomationError>, frames: Result<[Recording.KeyFrame], AutomationError>, restored: AutomationError?) {
        let ran = Mutex<Result<Value, AutomationError>?>(nil)
        let recorded: Result<(value: Result<KeyFrameSelection, AutomationError>, activation: ActivationState?, restored: AutomationError?), AutomationError> = await Result {
            () async throws(AutomationError) in
            try requireOpen()
            _ = try await AutomationError.catching { try await LoginSession.require() }
            return try await Capture.granted { () async throws(AutomationError) in
                try await withCaptureSource(options.source) { () async -> Result<KeyFrameSelection, AutomationError> in
                    await Result { () async throws(AutomationError) in try await select(options, completed: { outcome in ran.withLock { held in held = outcome } }, run: run) }
                }
            }
        }
        let attempted: Result<Value, AutomationError>? = ran.withLock(\.self)
        let selected: Result<KeyFrameSelection, AutomationError> = recorded.flatMap { recording in recording.value }
        let activation: ActivationState? = recorded.success?.activation
        let frames: Result<[Recording.KeyFrame], AutomationError> = selected.map { selection in selection.frames(activation: activation) }
        let unread: AutomationError? = frames.failure
        let isPermitted = attempted == nil && unrecorded == .run && !Task.isCancelled && unread != .cancelled
        let late: Result<Value, AutomationError>? = isPermitted ? await Result { () async throws(AutomationError) -> Value in try await run { _ in } } : nil
        let outcome: Result<Value, AutomationError> = attempted ?? late ?? .failure(unread ?? .absent)
        let isRun = attempted != nil || late != nil
        let value = outcome.mapError { failure -> AutomationError in isRun ? failure.adding([unread]) : failure }
        return (value, frames, recorded.success?.restored)
    }

    private func select<Value: Sendable>(
        _ options: Recording.Options, completed: @escaping @Sendable (Result<Value, AutomationError>) -> Void,
        run: @escaping @Sendable (@escaping @Sendable (Int) -> Void) async throws(AutomationError) -> Value
    ) async throws(AutomationError) -> KeyFrameSelection {
        let documents = self.documents()
        let source = try await recordingSource(options)
        let movie = try options.movie.map(movie)
        let (process, windows, bound) = (instance.process, source.windows, policy.timing.recording)
        let seed = KeyFrameSelection(
            windows: windows, document: windows.firstNonNil { number in documents[number] }, limit: options.keyFrameLimit.rawValue, time: RecordingClock(), viewport: source.viewport,
            longestSide: options.longestSide, context: CapturePlan.imageContext)
        let label = "\(SCStream.self) of \(windows.map { number in "window \(number)" }.formatted(.list(type: .and)))"
        return try await ProcessInfo.processInfo.withActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: label) { () async throws(AutomationError) in
            var consumed = Result<KeyFrameSelection, AutomationError>.failure(.cancelled)
            let streamed = await Result { () async throws(WindowServerError) in
                try await CaptureService.stream(
                    .filter(source.filter), configuration: source.configuration, recording: movie, prepare: { _ in try WindowServerError.require(process.presence() == .living, .noSuchProcess) }
                ) { stream async throws(WindowServerError) in
                    consumed = await Result { () async throws(AutomationError) in
                        try await Recording.consume(
                            into: seed, within: bound,
                            opening: { () async throws(AutomationError) -> StreamedWindowFrame? in
                                try await AutomationError.catching { try await stream.changes.first { change in change.frame != nil }?.frame }
                            },
                            folding: { opening async throws(AutomationError) -> KeyFrameSelection in
                                try await AutomationError.catching { try await stream.changes.reduce(into: opening) { held, change in try await held.take(change) } }
                            }, finish: { stream.finish() },
                            register: { id, sink async throws(AutomationError) in try await self.register(id, receiving: sink) }, unregister: { id in await self.unregister(id) }, completed: completed,
                            run: run)
                    }
                }
            }
            switch (consumed, streamed.mapError { AutomationError($0) }.failure) {
            case (_, nil): return try consumed.get()
            case (.failure(let failure), let ended?) where failure != .cancelled && failure != ended: throw failure.adding([ended])
            case (_, let ended?): throw ended
            }
        }
    }

    private func movie(to url: URL) throws(AutomationError) -> CaptureStream.Recording {
        let file = SCRecordingOutputConfiguration()
        let type = UTType(filenameExtension: url.pathExtension)
        let supported = file.availableOutputFileTypes
        file.outputURL = url
        file.outputFileType = try AutomationError.require(
            supported.first { available in UTType(available.rawValue) == type }, or: .noEncoder(url, supportedTypes: supported.compactMap { available in UTType(available.rawValue) }))
        return CaptureStream.Recording(configuration: file, finishTimeout: policy.timing.recording)
    }

    private func recordingSource(_ options: Recording.Options) async throws(AutomationError) -> RecordingSource {
        let pid = instance.process.pid
        let requested = options.source.windows.map { numbers in Array(numbers.uniqued()) }
        let isWindowBound = requested.map { $0.count == 1 } ?? (options.source.element != nil || options.source.region?.window != nil)
        let content = try await CapturePlan.shareable(onScreenWindowsOnly: !isWindowBound)
        let plans = try await requested == nil ? capturePlan(options.source, showing: true, content: content).map { plan throws(AutomationError) in try plan.get() } : []
        let windows = requested ?? Array(plans.flatMap(\.windows).uniqued())
        let wanted = Set(windows)
        let owners = Dictionary(plans.flatMap { plan in plan.windows.map { number in (number, plan.ownerPID) } }) { first, _ in first }
        let recorded = Set(owners.values).union([pid])
        let selected = content.windows.filter { window in wanted.contains(window.windowID) && window.owningApplication?.processID == (owners[window.windowID] ?? pid) }
        let window = try AutomationError.require(selected.count == wanted.count ? selected.first : nil, or: .absent)
        let area = (requested.map { _ in selected.map(\.frame) } ?? plans.map(\.frame)).reduce(CGRect.null) { joint, frame in joint.union(frame) }
        let displays = content.displays.filter { display in display.frame.intersects(area) }
        let framing = try Recording.Framing(
            wanted, over: area, on: displays.map(\.frame), among: InstanceState.Window.listed(in: connection, reading: []) { row in recorded.contains(row.owner) })
        let (filter, display, viewport): (SCContentFilter, SCDisplay?, CGRect?) =
            switch (framing, displays.first, displays.count) {
            case (.window, _, _) where requested != nil: (SCContentFilter(desktopIndependentWindow: window), nil, nil)
            case (.window, _, 2...) where options.movie != nil: throw .spansDisplays
            case (.window, let display, _) where options.movie != nil: throw display?.frame.contains(area) == true ? .noBackingStore : .outsideDisplays
            case (.window, _, _): (SCContentFilter(desktopIndependentWindow: window), nil, area.offsetBy(dx: -window.frame.minX, dy: -window.frame.minY))
            case (_, nil, _): throw .outsideDisplays
            case (.application, let display?, 1) where requested != nil:
                (SCContentFilter(display: display, including: [try AutomationError.require(window.owningApplication, or: .absent)], exceptingWindows: []), display, nil)
            case (_, let display?, 1): (SCContentFilter(display: display, including: selected), display, nil)
            case (_, .some, _): throw .spansDisplays
            }
        let shown = display.map { area.intersection($0.frame) } ?? window.frame
        let size = try AutomationError.require(
            fittedPixelSize(for: shown, at: CGFloat(filter.pointPixelScale), longestSide: viewport == nil ? options.longestSide?.rawValue : nil), or: AutomationError(CGError.illegalArgument))
        let configuration = SCStreamConfiguration()
        (configuration.width, configuration.height) = (size.width, size.height)
        (configuration.showsCursor, configuration.includeChildWindows, configuration.ignoreGlobalClipSingleWindow) = (false, false, true)
        (configuration.ignoreShadowsSingleWindow, configuration.ignoreShadowsDisplay) = (true, true)
        configuration.sourceRect = display.map { shown.offsetBy(dx: -$0.frame.minX, dy: -$0.frame.minY) } ?? .zero
        return RecordingSource(filter: filter, configuration: configuration, windows: windows, viewport: viewport)
    }
}
