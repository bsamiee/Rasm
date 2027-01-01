internal import AVFoundation
internal import Algorithms
internal import Applications
internal import CasePathsCore
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CoreMedia
internal import CoreVideo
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
        public var showsCursor: Bool? = nil
        public var showMouseClicks: Bool? = nil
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
        let opened = try await Task.withDeadline(in: bound, clock: clock) { () async throws(AutomationError) -> KeyFrameSelection in
            try await seed.opening(with: AutomationError.require(first(), or: .cancelled))
        }
        try AutomationError.checkCancellation()
        let opening = try AutomationError.require(opened, or: .unanswered)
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
                try await selection.settle()
                selection.markers = markers ?? []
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

    static func result<Value: Sendable>(
        _ frames: Result<[KeyFrame], AutomationError>, restored: AutomationError?, attempted: Result<Value, AutomationError>?, unrecorded: Unrecorded,
        run: @escaping @Sendable (@escaping @Sendable (Int) -> Void) async throws(AutomationError) -> Value
    ) async -> (value: Result<Value, AutomationError>, frames: Result<[KeyFrame], AutomationError>, restored: AutomationError?) {
        let failure = frames.failure
        let outcome: Result<Value, AutomationError>? =
            switch (attempted, failure) {
            case (nil, let failure?) where unrecorded == .run && !Task.isCancelled && !failure.errors.contains(.cancelled):
                await Result { () async throws(AutomationError) in
                    try AutomationError.checkCancellation()
                    return try await run { _ in }
                }
            default: attempted
            }
        return (outcome?.mapError { $0.adding([failure]) } ?? .failure(failure ?? .absent), frames, restored)
    }
}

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
    var changed: CGRect?
}

extension RecordedFrame {
    init(_ sample: WindowFrameSample, viewport: CGRect?, longestSide: PositiveInteger?, using context: CIContext) async throws(AutomationError) {
        defer { extendLifetime(sample.frame) }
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
            kept[index].changed = dirty.isEmpty ? nil : dirty
        }
    }

    func frames(activation: ApplicationSession.ActivationState?) -> [Recording.KeyFrame] {
        var remaining = markers[...]
        return kept.indexed().map { index, shown in
            let next = index + 1
            let last = next == kept.endIndex
            let assigned = last ? remaining : remaining.prefix { $0.shown < kept[next].at }
            remaining = remaining[assigned.endIndex...]
            let change = last ? nil : shown.changed
            let (image, frame) = change.flatMap { shown.image.captureCrop($0, in: shown.bounds) } ?? (shown.image, shown.bounds)
            return Recording.KeyFrame(
                at: shown.at, changed: shown.changed, screenshot: Capture(image: image, frame: frame, windows: windows, document: document, activation: index == kept.startIndex ? activation : nil),
                markers: assigned.map(\.marker))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    public func record<Value: Sendable>(
        _ options: Recording.Options, unrecorded: Recording.Unrecorded = .skip, run: @escaping @Sendable (@escaping @Sendable (Int) -> Void) async throws(AutomationError) -> Value
    ) async -> (value: Result<Value, AutomationError>, frames: Result<[Recording.KeyFrame], AutomationError>, restored: AutomationError?) {
        let ran = Mutex<Result<Value, AutomationError>?>(nil)
        let frames: Result<[Recording.KeyFrame], AutomationError>
        let restored: AutomationError?
        do throws(AutomationError) {
            try await requireCaptureAccess()
            let recording = try await withCaptureSource(options.source) {
                await Result { () async throws(AutomationError) in try await select(options, completed: { outcome in ran.withLock { held in held = outcome } }, run: run) }
            }
            frames = recording.value.map { $0.frames(activation: recording.activation) }
            restored = recording.restored
        } catch { (frames, restored) = (.failure(error), nil) }
        return await Recording.result(frames, restored: restored, attempted: ran.withLock(\.self), unrecorded: unrecorded, run: run)
    }

    private func select<Value: Sendable>(
        _ options: Recording.Options, completed: @escaping @Sendable (Result<Value, AutomationError>) -> Void,
        run: @escaping @Sendable (@escaping @Sendable (Int) -> Void) async throws(AutomationError) -> Value
    ) async throws(AutomationError) -> KeyFrameSelection {
        let documents = documents()
        let source = try await recordingSource(options)
        let movie = try options.movie.map(movie)
        let (process, windows, bound) = (instance.process, source.windows.map(\.windowID), policy.timing.recording)
        let seed = KeyFrameSelection(
            windows: windows, document: windows.firstNonNil { number in documents[number] }, limit: options.keyFrameLimit.rawValue, time: RecordingClock(), viewport: source.viewport,
            longestSide: options.longestSide, context: CapturePlan.imageContext)
        let label = "\(SCStream.self) of \(windows.map { number in "window \(number)" }.formatted(.list(type: .and)))"
        return try await ProcessInfo.processInfo.withActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: label) { () async throws(AutomationError) in
            var consumed: Result<KeyFrameSelection, AutomationError>?
            let streamed = await Result { () async throws(WindowServerError) in
                try await CaptureService.stream(
                    .filter(source.filter, requiring: source.windows), configuration: source.configuration, recording: movie,
                    prepare: { _ in try WindowServerError.require(process.presence() == .living, .noSuchProcess) }
                ) { stream async throws(WindowServerError) in
                    let remaining = Mutex(Disconnected(Optional(stream.changes.makeAsyncIterator())))
                    consumed = await Result { () async throws(AutomationError) in
                        try await Recording.consume(
                            into: seed, within: bound,
                            opening: { () async throws(AutomationError) -> StreamedWindowFrame? in
                                var changes = remaining.withLock { $0.exchange(newValue: nil) }
                                do throws(WindowServerError) {
                                    let frame = try await changes?.next(isolation: nil)?.frame
                                    var rest = Disconnected(changes)
                                    remaining.withLock { held in swap(&held, &rest) }
                                    return frame
                                } catch { throw AutomationError(error) }
                            },
                            folding: { opening async throws(AutomationError) -> KeyFrameSelection in
                                try await AutomationError.catching {
                                    var selection = opening
                                    var changes = remaining.withLock { $0.exchange(newValue: nil) }
                                    while let change = try await changes?.next(isolation: nil) { try await selection.take(change) }
                                    return selection
                                }
                            }, finish: { stream.finish() }, register: { id, sink async throws(AutomationError) in try await self.register(id, receiving: sink) },
                            unregister: { id in await self.unregister(id) }, completed: completed, run: run)
                    }
                }
            }
            let ended = streamed.failure.map { AutomationError($0) }
            let outcome = try AutomationError.require(consumed, or: ended ?? .cancelled)
            let reported = outcome.failure?.errors ?? []
            let additional = ended?.errors.filter { !reported.contains($0) } ?? []
            return try outcome.joined(with: AutomationError(additional))
        }
    }

    private func recordingSource(_ options: Recording.Options) async throws(AutomationError) -> (filter: SCContentFilter, configuration: SCStreamConfiguration, windows: [SCWindow], viewport: CGRect?)
    {
        let pid = instance.process.pid
        let requested = options.source.windows.map { numbers in Array(numbers.uniqued()) }
        let isWindowBound = requested.map { $0.count == 1 } ?? (options.source.element != nil || options.source.region?.window != nil)
        let content = try await CaptureService.Screen(CapturePlan.shareable(onScreenWindowsOnly: !isWindowBound))
        let plan: CapturePlan? =
            switch requested {
            case .some: nil
            case nil: try await capturePlan(options.source, showing: true, content: content).first?.get()
            }
        let windows: [CGWindowID] = requested ?? plan?.windows ?? []
        let owner = plan?.ownerPID ?? pid
        let selected = try windows.map { number throws(AutomationError) -> SCWindow in
            let matched = try AutomationError.catching { try content.window(number, ownedBy: owner) }
            return try AutomationError.require(matched, or: .absent)
        }
        let window = try AutomationError.require(selected.first, or: .absent)
        let area = plan?.frame ?? selected.reduce(CGRect.null) { joint, window in joint.union(window.frame) }
        let displays = content.displays.filter { display in display.frame.intersects(area) }
        let framing = try Recording.Framing(
            Set(windows), over: area, on: displays.map(\.frame), among: InstanceState.Window.listed(in: connection, reading: []) { row in row.owner == pid || row.owner == owner })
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
        let configuration = try AutomationError.catching { try filter.streamConfiguration(for: shown, longestSide: viewport == nil ? options.longestSide?.rawValue : nil) }
        configuration.showsCursor = options.showsCursor ?? false
        configuration.showMouseClicks = options.showMouseClicks ?? configuration.showMouseClicks
        configuration.pixelFormat = configuration.showMouseClicks ? kCVPixelFormatType_32BGRA : configuration.pixelFormat
        (configuration.includeChildWindows, configuration.ignoreGlobalClipSingleWindow) = (false, true)
        (configuration.ignoreShadowsSingleWindow, configuration.ignoreShadowsDisplay) = (true, true)
        configuration.sourceRect = display.map { shown.offsetBy(dx: -$0.frame.minX, dy: -$0.frame.minY) } ?? .zero
        return (filter, configuration, selected, viewport)
    }

    private func movie(to url: URL) throws(AutomationError) -> CaptureStream.Recording {
        let file = SCRecordingOutputConfiguration()
        let type = UTType(filenameExtension: url.pathExtension)
        let supported = file.availableOutputFileTypes.compactMap { file in UTType(file.rawValue).map { (file: file, type: $0) } }
        file.outputURL = url
        file.outputFileType = try AutomationError.require(supported.first { $0.type == type }?.file, or: .noEncoder(url, supportedTypes: supported.map(\.type)))
        return CaptureStream.Recording(configuration: file, finishTimeout: policy.timing.recording)
    }
}
