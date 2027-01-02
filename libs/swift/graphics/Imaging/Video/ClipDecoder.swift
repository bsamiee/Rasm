internal import AVFoundation
internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
@unsafe @preconcurrency internal import CoreImage
internal import CoreMedia
@unsafe @preconcurrency internal import CoreVideo
internal import DequeModule
internal import Encoding
public import Foundation
public import Host
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import SchedulingLayout
internal import ShadingLayout
internal import Synchronization
internal import VideoToolbox

// --- [TYPES] ---------------------------------------------------------------------------

public actor ClipDecoder {
    public struct Frame: Sendable {
        public let picture: ImageTexture
        public let index: Int
        public let time: Duration
    }

    enum Step: Hashable, Sendable {
        case still
        case between(Float, imaging_flow?)
        case flowing(from: Int, imaging_flow)
    }

    struct Look: Hashable, Sendable {
        let index: Int
        let channel: ClipEdit.Channel
        var step: Step = .still
    }

    public nonisolated let url: URL
    public nonisolated let width: Int
    public nonisolated let height: Int
    public nonisolated let timeline: ImageTimeline
    public nonisolated let encoding: ClipEncoding
    public nonisolated let headroom: Float
    nonisolated let isReduced: Bool
    nonisolated let queue: ImagingQueue
    private nonisolated let memory: PixelBudget
    public nonisolated let pressure = PressureSubscription()
    private nonisolated let looks: RasterCache<Look, ImageTexture>
    private nonisolated let shown = Mutex<[ClipEdit.Channel: ClipEdit.Shot]>([:])
    private nonisolated let pending = SharedTasks<Int, ClipSample, RenderingError>()
    private let stamps: [CMTime]
    private let starts: [Int]
    private let asset: AVURLAsset
    private let track: AVAssetTrack
    private let layers: [Int64: ImageFrame.Eye]
    private let aperture: CGRect
    private let size: CGSize
    private let turn: CGAffineTransform
    private let longestSide: Int?
    private let mostRuns: Int
    private let windowBytes: Int
    private let room: Int
    private var runs: [ClipRun] = []
    private var earlier: (index: Int, task: Task<Result<ClipSample, RenderingError>, Never>)?
    private var available: Deferred<Void, RenderingError>?

    public init(_ url: URL, longestSide: Int? = nil, using queue: ImagingQueue, within memory: PixelBudget = .memory) async throws(RenderingError) {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let opening: (NSError) -> RenderingError = { _ in Task.isCancelled ? .cancelled : .unreadable(url, as: "a clip") }
        let track = try await RenderingError.bridging(as: opening) { try await RenderingError.require(asset.shownVideoTrack(), or: .unreadable(url, as: "a clip")) }
        let (range, natural, turn, descriptions) = try await RenderingError.bridging(as: opening) { try await track.load(.timeRange, .naturalSize, .preferredTransform, .formatDescriptions) }
        let frames = try await RenderingError.bridging(as: opening) { try await Self.frames(of: track, in: asset, within: range) }
        let times = try frames.stamps.map { stamp throws(RenderingError) in
            try RenderingError.checkCancellation()
            return try RenderingError.require(stamp.duration, or: .unreadable(url, as: "a clip"))
        }
        let timeline = ImageTimeline.frames(at: times, until: try RenderingError.require(range.end.duration, or: .unreadable(url, as: "a clip")))
        try RenderingError.checkCancellation()
        try timeline.requireFrames()
        let description = descriptions.first
        let size = description?.presentationDimensions() ?? natural
        let coded: CGSize = description.map { format in CGSize(width: Int(format.dimensions.width), height: Int(format.dimensions.height)) } ?? natural
        let clean = description?.cleanAperture(originIsAtTopLeft: false) ?? CGRect(origin: .zero, size: natural)
        try RenderingError.require(size.width > 0 && size.height > 0 && coded.width > 0 && coded.height > 0 && !clean.isEmpty, .region)
        let visible = CGRect(origin: .zero, size: size).applying(turn).size
        let (width, height) = try visible.fittedPixels(longestSide: longestSide ?? .max)
        let picture = try memory.admit(width: width, height: height, bytesPerPixel: queue.colorContract.workingLayout.bytesPerPixel)
        let layers = try description?.eyes ?? [:]
        let (encoding, headroom) = description?.clipFormat(hasLayers: !layers.isEmpty) ?? (ClipEncoding(), 1)
        try RenderingError.require(encoding.stereo == nil || !layers.isEmpty, .malformed, stating: "A stereo clip needs a layer for each eye")
        let decoded = description.map { format in encoding.decodedBytes(at: format.dimensions) } ?? picture
        (self.url, self.asset, self.track, self.size, self.turn, self.longestSide, self.queue, self.memory) = (url, asset, track, size, turn, longestSide, queue, memory)
        (self.width, self.height, self.timeline, self.encoding, self.headroom) = (width, height, timeline, encoding, headroom)
        isReduced = longestSide.map { side in CGFloat(side) < max(visible.width, visible.height) } ?? false
        aperture = clean.applying(CGAffineTransform(scaleX: 1 / coded.width, y: 1 / coded.height))
        self.layers = layers
        (stamps, starts) = (frames.stamps, frames.starts)
        let available = memory.bytes - picture
        mostRuns = min(queue.ring.depth.rawValue + 1, max(1, available / max(1, decoded)))
        windowBytes = available / (mostRuns + 1)
        room = min(timeline.count, max(1, windowBytes / max(1, decoded)))
        looks = RasterCache(unobserved: .init(bytes: available - mostRuns * windowBytes), clock: ContinuousClock()) { picture in picture.texture.residentByteCount }
        observeSystemPressure()
    }

    deinit { earlier?.task.cancel() }

    // --- [FRAMES]

    public nonisolated var length: Duration { timeline.start + timeline.span }
    public nonisolated var sound: ClipSound { ClipSound(url) }

    public nonisolated func index(at time: Duration) -> Int { timeline.index(at: time) }

    public nonisolated func frame(at time: Duration, eye: ImageFrame.Eye? = nil) async throws(RenderingError) -> Frame {
        let index = index(at: time)
        return Frame(picture: try await look(.init(index: index, channel: .init(.picture, eye: eye))), index: index, time: timeline.time(of: index))
    }

    // --- [LOOKS]

    nonisolated func made(_ look: Look) -> ImageTexture? { looks[look] }

    nonisolated func latest(on channel: ClipEdit.Channel) -> ClipEdit.Shot? { shown.withLock { shown in shown[channel] } }
    nonisolated func show(_ shot: ClipEdit.Shot, on channel: ClipEdit.Channel) -> ClipEdit.Shot? { shown.withLock { shown in shown.updateValue(shot, forKey: channel) } }

    nonisolated func look(_ look: Look, backward: Bool = false) async throws(RenderingError) -> ImageTexture {
        try await looks.prepare(look) { [self] () async throws(RenderingError) in try await make(look, backward: backward) }
    }

    private nonisolated func make(_ look: Look, backward: Bool) async throws(RenderingError) -> ImageTexture {
        let working = queue.colorContract.workingLayout.bytesPerPixel
        func still(_ index: Int, on channel: ClipEdit.Channel) async throws(RenderingError) -> ImageTexture { try await self.look(.init(index: index, channel: channel), backward: backward) }
        func held(_ first: ImageTexture, _ second: ImageTexture) -> Int128 {
            Int128(first.texture.residentByteCount) + (first.texture === second.texture ? 0 : Int128(second.texture.residentByteCount))
        }
        func drawing(_ bytesPerPixel: Int, over inputs: Int128, _ draw: () async throws(RenderingError) -> ImageTexture) async throws(RenderingError) -> ImageTexture {
            let output = try memory.admit(width: width, height: height, bytesPerPixel: bytesPerPixel)
            let grant = try await memory.reserve(Int128(output) + inputs)
            defer { extendLifetime(grant) }
            return try await draw()
        }
        switch look.step {
        case .still:
            let sample = try await pending.value(for: look.index) { [self] () async throws(RenderingError) in try await read(look.index, backward: backward) }
            return try await drawing(working, over: Int128(sample.bytes)) { () async throws(RenderingError) in try await drawn(sample, on: look.channel) }
        case .between(let share, let flow):
            let (first, second) = (try await still(look.index, on: look.channel), try await still(look.index + 1, on: look.channel))
            let unmoved = shading_motion_field(across: .zero, down: .zero, span: 1, moment: 0, confident: 0, fit: .stretched)
            let seconds = Float((timeline.time(of: look.index + 1) - timeline.time(of: look.index)) / .seconds(1))
            let between = imaging_frame_between(at: share, of: seconds, flow: flow ?? .footage, forward: flow == nil ? unmoved : shading_motion_field())
            return try await drawing(working, over: held(first, second)) { () async throws(RenderingError) in
                let texture = try queue.makeTexture(width: width, height: height)
                _ = try await between.plan(between: first.texture, and: second.texture, forward: flow == nil ? first.texture : nil, into: texture).run(label: "Imaging.Clip", on: queue.ring)
                return ImageTexture(texture, colorSpace: first.colorSpace, orientation: first.orientation, alpha: first.alpha)
            }
        case .flowing(let before, let flow):
            let light = ClipEdit.Channel(.light, eye: look.channel.eye)
            let (first, second) = (try await still(before, on: light), try await still(look.index, on: light))
            return try await drawing(BitmapLayout.rgba32Float.bytesPerPixel, over: held(first, second)) { () async throws(RenderingError) in
                let texture = try queue.makeTexture(width: width, height: height, pixelFormat: BitmapLayout.rgba32Float.metalFormat)
                _ = try await flow.plan(from: first.texture, to: second.texture, forward: texture).run(label: "Imaging.Clip", on: queue.ring)
                return ImageTexture(texture, colorSpace: nil, orientation: .downMirrored, alpha: .opaque)
            }
        }
    }

    private nonisolated func drawn(_ sample: ClipSample, on channel: ClipEdit.Channel) async throws(RenderingError) -> ImageTexture {
        defer { extendLifetime(sample) }
        let view = sample.view(for: channel.eye ?? encoding.stereo?.primary ?? .left)
        let coded = view.withUnsafeBuffer { buffer in CIImage(cvPixelBuffer: buffer) }
        let whole = coded.extent
        let shown = aperture.applying(CGAffineTransform(scaleX: whole.width, y: whole.height))
        let fromTop = CGAffineTransform(translationX: -shown.minX, y: -shown.minY).concatenating(CGAffineTransform(scaleX: size.width / shown.width, y: -size.height / shown.height))
        let upright = fromTop.concatenating(CGAffineTransform(translationX: 0, y: size.height)).concatenating(turn).concatenating(CGAffineTransform(scaleX: 1, y: -1))
        let image = try coded.cropped(to: shown).transformed(by: upright).fitted(longestSide: longestSide ?? .max).image
        let texture = try queue.makeTexture(width: width, height: height)
        switch channel.reading {
        case .picture:
            try await queue.render(image, to: texture)
            return try queue.picture(rendered: texture)
        case .light, .motion:
            let space = PixelColorSpace.extendedLinearSRGB.cgColorSpace
            try await queue.render(image, to: texture, bounds: nil) { destination in destination.store(in: space, alpha: .unpremultiplied) }
            return ImageTexture(texture, colorSpace: space, orientation: .downMirrored, alpha: .straight)
        }
    }

    // --- [READING]

    private func read(_ index: Int, backward: Bool, anticipating: Bool = false) async throws(RenderingError) -> ClipSample {
        try RenderingError.checkCancellation()
        switch earlier {
        case let pending? where !anticipating && pending.index == index:
            earlier = nil
            let result = await withTaskCancellationHandler {
                await pending.task.value
            } onCancel: {
                pending.task.cancel()
            }
            try RenderingError.checkCancellation()
            switch result {
            case .success(let sample): return sample
            case .failure: break
            }
        case .some where !backward: earlier.take()?.task.cancel()
        default: break
        }
        let boundary = start(of: index)
        var match: Int? { runs.lastIndex { run in run.serves(index, from: boundary) } }
        while let conflict = try conflict(at: match) {
            switch conflict {
            case .busy(let signal): try await signal.value()
            case .displaced(let run):
                run.reading = true
                await run.samples.cancel()
                runs.removeAll { other in other === run }
                available.take()?.resolve()
            }
        }
        let run =
            switch match {
            case let slot?: runs.remove(at: slot)
            case nil: try opened(at: backward ? max(index - room + 1, boundary) : index)
            }
        run.reading = true
        runs.append(run)
        defer {
            run.reading = false
            available.take()?.resolve()
        }
        do {
            let sample = try await advance(run, to: index, keeping: backward ? room : min(room, 2))
            try RenderingError.checkCancellation()
            switch run.first {
            case let first? where backward && !anticipating && first > 0 && runs.count < mostRuns && earlier?.index != first - 1:
                let previous = first - 1
                let boundary = start(of: previous)
                switch runs.last(where: { other in other.serves(previous, from: boundary) }) {
                case .some: break
                case nil:
                    earlier?.task.cancel()
                    earlier = (
                        previous,
                        Task { [weak self] in
                            await Result { () async throws(RenderingError) in try await RenderingError.require(self, or: .cancelled).read(previous, backward: true, anticipating: true) }
                        }
                    )
                }
            default: break
            }
            return sample
        } catch {
            await run.samples.cancel()
            runs.removeAll { other in other === run }
            throw error
        }
    }

    private enum Conflict {
        case busy(Deferred<Void, RenderingError>)
        case displaced(ClipRun)
    }

    private func conflict(at match: Int?) throws(RenderingError) -> Conflict? {
        try RenderingError.checkCancellation()
        switch match {
        case let slot? where !runs[slot].reading: return nil
        case nil where runs.count < mostRuns: return nil
        case nil:
            switch runs.first(where: { run in !run.reading }) {
            case let idle?: return .displaced(idle)
            case nil: break
            }
        default: break
        }
        let signal = available ?? Deferred<Void, RenderingError>()
        available = signal
        return .busy(signal)
    }

    private func advance(_ run: ClipRun, to index: Int, keeping count: Int) async throws(RenderingError) -> ClipSample {
        while run.reached < index, let buffer = try await run.samples.next() {
            let stamp = buffer.presentationTimeStamp
            let next = run.reached + 1
            let place = stamps[next] >= stamp ? next : stamps[next...].partitioningIndex { other in other >= stamp }
            let sample = try place < stamps.count && stamps[place] == stamp ? buffer.sample(at: place, by: layers) : nil
            run.keep(sample, count: count, within: windowBytes)
        }
        defer { run.trim(to: count, within: windowBytes) }
        return try RenderingError.require(run.sample(index), or: .unreadable(url, as: "a clip"))
    }

    private func start(of index: Int) -> Int { starts[max(0, starts.partitioningIndex { start in start > index } - 1)] }

    private func opened(at index: Int) throws(RenderingError) -> ClipRun {
        var settings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: encoding.pixelFormat, kCVPixelBufferMetalCompatibilityKey as String: true, AVVideoAllowWideColorKey: true]
        settings[AVVideoDecompressionPropertiesKey] = encoding.stereo.map { _ in
            [kVTDecompressionPropertyKey_RequestedMVHEVCVideoLayerIDs as String: layers.sorted { one, other in one.value.rawValue < other.value.rawValue }.map(\.key)]
        }
        let range = CMTimeRange(start: stamps[index], duration: .positiveInfinity)
        let samples = try RenderingError.bridging(as: { _ in .unreadable(url, as: "a clip") }, { try AVAssetReaderTrackOutput(track: track, outputSettings: settings).samples(of: asset, in: range) })
        return ClipRun(samples, from: index)
    }

    private struct Frames {
        var stamps: [CMTime] = []
        var starts = [0]

        mutating func append(_ stamp: CMTime, sync: Bool) {
            switch stamps.last {
            case stamp?: break
            default: stamps.append(stamp)
            }
            let index = stamps.count - 1
            switch starts.last {
            case let last? where sync && last < index: starts.append(index)
            default: break
            }
        }
    }

    private static func frames(of track: AVAssetTrack, in asset: AVURLAsset, within range: CMTimeRange) async throws(any Error) -> Frames {
        try RenderingError.checkCancellation()
        let indexed = await Result { () async throws(any Error) -> Frames? in
            let (supported, segments) = try await track.load(.canProvideSampleCursors, .segments)
            try RenderingError.checkCancellation()
            let mapping = segments.first?.timeMapping
            let direct = supported && segments.count == 1 && mapping?.source == range && mapping?.target == range
            let cursor = direct ? track.makeSampleCursor(presentationTimeStamp: range.start) : nil
            return try cursor.map { cursor in
                _ = cursor.stepInPresentationOrder(byCount: -Int64.max)
                let samples = sequence(first: cursor) { sample in sample.stepInPresentationOrder(byCount: 1) == 1 ? sample : nil }
                return try samples.reduce(into: Frames()) { frames, sample in
                    try RenderingError.checkCancellation()
                    let stamp = sample.presentationTimeStamp
                    try RenderingError.require(stamp.isNumeric && range.containsTime(stamp) && stamp >= (frames.stamps.last ?? range.start), .unreadable(asset.url, as: "a clip"))
                    frames.append(stamp, sync: sample.currentSampleSyncInfo.sampleIsFullSync.boolValue)
                }
            }
        }
        switch indexed {
        case .success(let frames?): return frames
        default: return try await references(of: track, in: asset, within: range)
        }
    }

    private static func references(of track: AVAssetTrack, in asset: AVURLAsset, within range: CMTimeRange) async throws(any Error) -> Frames {
        try RenderingError.checkCancellation()
        let references = try AVAssetReaderSampleReferenceOutput(track: track).samples(of: asset)
        var records: [(stamp: CMTime, sync: Bool)] = []
        while let buffer = try await references.next() {
            records.append(
                contentsOf: buffer.sampleProperties.lazy.compactMap { sample in
                    let stamp = sample.timing.presentationTimeStamp
                    return stamp.isNumeric && range.containsTime(stamp) && !sample.attachments.doNotDisplay ? (stamp, !sample.attachments.isNotSync && !sample.attachments.isPartialSync) : nil
                })
        }
        records.sort { left, right in left.stamp < right.stamp }
        try RenderingError.checkCancellation()
        var frames = Frames()
        frames.stamps.reserveCapacity(records.count)
        records.forEach { stamp, sync in frames.append(stamp, sync: sync) }
        return frames
    }
}

extension ClipDecoder: MemoryPressureResponder {
    public func applyMemoryPressure(_ level: MemoryPressure) {
        looks.applyMemoryPressure(level)
        switch level {
        case .normal: return
        case .warning, .critical:
            earlier.take()?.task.cancel()
            runs.removeAll { run in !run.reading }
        }
        let released = level == .critical ? shown.withLock { shown in exchange(&shown, with: [:]) } : [:]
        extendLifetime(released)
    }
}

extension ClipDecoder: Hashable {
    public static func == (left: ClipDecoder, right: ClipDecoder) -> Bool { left === right }
    public nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

private struct ClipSample: Sendable {
    let index: Int
    private let first: CVReadOnlyPixelBuffer
    private let right: CVReadOnlyPixelBuffer?
    let bytes: Int

    init(index: Int, first: CVReadOnlyPixelBuffer, right: CVReadOnlyPixelBuffer? = nil) {
        (self.index, self.first, self.right) = (index, first, right)
        bytes = Int(clamping: first.allocatedBytes + (right?.allocatedBytes ?? 0))
    }

    func view(for eye: ImageFrame.Eye) -> CVReadOnlyPixelBuffer { eye == .right ? right ?? first : first }
}

private final class ClipRun {
    let samples: ClipSamples
    var reading = false
    private(set) var reached: Int
    private var held: Deque<(sample: ClipSample, offset: Int128)> = []

    init(_ samples: ClipSamples, from index: Int) { (self.samples, reached) = (samples, index - 1) }

    var first: Int? { held.first?.sample.index }
    private var end: Int128 { held.last.map { entry in entry.offset + Int128(entry.sample.bytes) } ?? 0 }

    func serves(_ index: Int, from start: Int) -> Bool { reached < index ? start <= reached + 1 : sample(index) != nil }

    func sample(_ index: Int) -> ClipSample? {
        let place = held.partitioningIndex { entry in entry.sample.index >= index }
        return place < held.endIndex && held[place].sample.index == index ? held[place].sample : nil
    }

    func keep(_ sample: ClipSample?, count: Int, within limit: Int) {
        switch sample {
        case let sample?:
            reached = sample.index
            let offset = end
            held.append((sample, offset))
            trim(to: count, within: limit, keeping: 1)
        case nil: break
        }
    }

    func trim(to room: Int, within limit: Int, keeping minimum: Int = 0) {
        let cutoff = end - Int128(limit)
        let first = (held.first?.offset ?? 0) < cutoff ? held.partitioningIndex { entry in entry.offset >= cutoff } : 0
        held.removeFirst(min(held.count - minimum, max(first, held.count - room)))
    }
}

actor ClipSamples {
    private var reader: AVAssetReader?
    private var provider: AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>?

    fileprivate init(_ output: AVAssetReaderOutput, of asset: AVAsset, in range: CMTimeRange) throws(any Error) {
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        try RenderingError.require(reader.canAdd(output), .unfit, stating: "The tracks of this file take no reader with these settings")
        let provider = reader.outputProvider(for: output)
        try reader.start()
        (self.reader, self.provider) = (reader, provider)
    }

    isolated deinit { cancel() }

    func next() async throws(RenderingError) -> CMReadySampleBuffer<CMSampleBuffer.DynamicContent>? {
        try RenderingError.checkCancellation()
        let owner = try RenderingError.require(reader, or: .cancelled)
        defer { extendLifetime(owner) }
        let active = try RenderingError.require(provider.take(), or: .cancelled)
        let finished = Deferred<Void, Never>()
        async let watching: Void = watch(finished)
        let result = await Result { () async throws(RenderingError) in try await RenderingError.bridging(as: RenderingError.interrupted) { try await active.next() } }
        finished.resolve()
        await watching
        switch reader {
        case .some where !Task.isCancelled:
            provider = active
            return try result.get()
        default:
            cancel()
            throw .cancelled
        }
    }

    private func watch(_ finished: Deferred<Void, Never>) async {
        switch await finished.outcome() {
        case .success?: break
        case nil: cancel()
        }
    }

    func cancel() {
        provider = nil
        switch reader.take() {
        case let reader? where reader.status == .reading: reader.cancelReading()
        default: break
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AVURLAsset { func shownVideoTrack() async throws(any Error) -> AVAssetTrack? { try await loadTracks(withMediaType: .video).async.first { track in try await track.load(.isEnabled) } } }

extension AVAssetReaderOutput {
    func samples(of asset: AVAsset, in range: CMTimeRange = CMTimeRange(start: .zero, duration: .positiveInfinity)) throws(any Error) -> ClipSamples {
        nonisolated(unsafe) let output = self
        nonisolated(unsafe) let source = asset
        return try unsafe ClipSamples(output, of: source, in: range)
    }
}

extension RenderingError { static func interrupted(_ error: NSError) -> Self { Task.isCancelled ? .cancelled : .operationFailed(.failed, error) } }

extension CMTime {
    init(_ time: Duration) { self.init(seconds: time / .seconds(1), preferredTimescale: CMTimeScale(NSEC_PER_SEC)) }

    var duration: Duration? { isNumeric && timescale > 0 ? Duration.seconds(1) * value / Int64(timescale) : nil }
}

extension CMReadySampleBuffer<CMSampleBuffer.DynamicContent> {
    fileprivate func sample(at index: Int, by layers: [Int64: ImageFrame.Eye]) throws(RenderingError) -> ClipSample? {
        switch content {
        case .pixelBuffer(let image):
            try RenderingError.require(layers.isEmpty, .malformed, stating: "A stereo frame contains only one picture")
            return ClipSample(index: index, first: image)
        case .taggedBuffers(let buffers):
            var mono: CVReadOnlyPixelBuffer?
            var left: CVReadOnlyPixelBuffer?
            var right: CVReadOnlyPixelBuffer?
            try buffers.forEach { buffer throws(RenderingError) in
                switch try buffer.view(by: layers) {
                case nil: break
                case (nil, let image)? where mono == nil: mono = image
                case (.left?, let image)? where left == nil: left = image
                case (.right?, let image)? where right == nil: right = image
                default: throw .refused(.init(.malformed, stating: "A frame names a view more than once"))
                }
            }
            return switch (mono, left, right) {
            case (let image?, nil, nil) where layers.isEmpty: ClipSample(index: index, first: image)
            case (nil, let left?, let right?): ClipSample(index: index, first: left, right: right)
            default: throw .refused(.init(.malformed, stating: "A stereo frame needs one picture for each eye"))
            }
        default: return nil
        }
    }
}

extension CMTaggedDynamicBuffer {
    fileprivate func view(by layers: [Int64: ImageFrame.Eye]) throws(RenderingError) -> (eye: ImageFrame.Eye?, image: CVReadOnlyPixelBuffer)? {
        let image: CVReadOnlyPixelBuffer? =
            switch content {
            case .pixelBuffer(let image): image
            case .pixelSampleBuffer(let sample): sample.content
            case .dataSampleBuffer: nil
            @unknown default: nil
            }
        return try image.map { image throws(RenderingError) in (try tags.eye(in: layers), image) }
    }
}

extension [CMTag] {
    func eye(in layers: [Int64: ImageFrame.Eye]) throws(RenderingError) -> ImageFrame.Eye? {
        let (stated, layer) = try view
        let recorded = layer.flatMap { id in layers[id] }
        try RenderingError.require(layers.isEmpty || (layer == nil ? stated : recorded) != nil, .malformed, stating: "The video layer has no matching eye")
        try RenderingError.require(stated == nil || recorded == nil || stated == recorded, .malformed, stating: "A frame of this clip names one eye by its view and the other by its layer")
        return stated ?? recorded
    }

    fileprivate var view: (ImageFrame.Eye?, Int64?) {
        get throws(RenderingError) {
            let views = filter(matchingCategory: .stereoView)
            let layers = filter(matchingCategory: .videoLayerID)
            try RenderingError.require(views.count <= 1 && layers.count <= 1, .malformed, stating: "A picture names more than one view or layer")
            return (views.first?.value.eye, layers.first?.value)
        }
    }
}

extension CMStereoViewComponents {
    fileprivate var eye: ImageFrame.Eye? {
        switch self {
        case .leftEye: .left
        case .rightEye: .right
        default: nil
        }
    }
}

extension CMFormatDescription {
    fileprivate var eyes: [Int64: ImageFrame.Eye] {
        get throws(RenderingError) {
            let named = try (tagCollections ?? []).map { tags throws(RenderingError) -> (Int64, ImageFrame.Eye)? in
                let (eye, layer) = try tags.view
                return eye.flatMap { eye in layer.map { layer in (layer, eye) } }
            }.compactMap(\.self)
            let count = ImageFrame.Eye.allCases.count
            try RenderingError.require(
                named.isEmpty || named.count == count && Set(named.map(\.0)).count == count && Set(named.map(\.1)).count == count, .malformed,
                stating: "A stereo clip needs a distinct layer for each eye")
            return Dictionary(uniqueKeysWithValues: named)
        }
    }
}
