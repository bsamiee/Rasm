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
    private var earlier: (run: ClipRun, task: Task<Void, Never>)?
    private var retiring: Deferred<Void, RenderingError>?

    public init(_ url: URL, longestSide: Int? = nil, using queue: ImagingQueue, within memory: PixelBudget = .memory) async throws(RenderingError) {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let opening: (NSError) -> RenderingError = { _ in Task.isCancelled ? .cancelled : .unreadable(url, as: "a clip") }
        let track = try await RenderingError.bridging(as: opening) { try await RenderingError.require(asset.shownVideoTrack(), or: .unreadable(url, as: "a clip")) }
        let (range, natural, turn, descriptions) = try await RenderingError.bridging(as: opening) { try await track.load(.timeRange, .naturalSize, .preferredTransform, .formatDescriptions) }
        let frames = try await RenderingError.bridging(as: opening) { try await Self.frames(of: track, in: asset, within: range) }
        let times = try frames.map { frame throws(RenderingError) in try RenderingError.require(frame.stamp.duration, or: .unreadable(url, as: "a clip")) }
        let timeline = ImageTimeline.frames(at: times, until: try RenderingError.require(range.end.duration, or: .unreadable(url, as: "a clip")))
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
        stamps = frames.map(\.stamp)
        starts = frames.indices.filter { index in index == 0 || frames[index].isWhole }
        let available = memory.bytes - picture
        mostRuns = min(queue.ring.depth.rawValue + 1, max(1, available / max(1, decoded)))
        windowBytes = available / (mostRuns + 1)
        room = min(timeline.count, max(1, windowBytes / max(1, decoded)))
        looks = RasterCache(.init(bytes: available - mostRuns * windowBytes)) { picture in picture.texture.residentByteCount }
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
    nonisolated func show(_ shot: ClipEdit.Shot, on channel: ClipEdit.Channel) { _ = shown.withLock { shown in shown.updateValue(shot, forKey: channel) } }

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
        let view = sample.views[nil] ?? sample.views[channel.eye ?? encoding.stereo?.primary ?? .left]
        let coded = try RenderingError.require(view, or: .unreadable(url, as: "a clip")).withUnsafeBuffer { buffer in CIImage(cvPixelBuffer: buffer) }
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

    private func read(_ index: Int, backward: Bool) async throws(RenderingError) -> ClipSample {
        try RenderingError.checkCancellation()
        let start = start(of: index)
        let run: ClipRun
        switch runs.lastIndex(where: { run in run.serves(index, from: start) }) {
        case let found?: run = runs.remove(at: found)
        case nil where runs.count < mostRuns: run = try opened(at: backward ? max(index - room + 1, start) : index)
        case nil:
            try await retireOldest()
            return try await read(index, backward: backward)
        }
        runs.append(run)
        switch earlier {
        case let pending? where pending.run === run: earlier = nil
        case .some where !backward: earlier.take()?.task.cancel()
        default: break
        }
        let sample = try await run.sample(index, keeping: backward ? room : min(room, 2))
        try RenderingError.checkCancellation()
        switch sample {
        case let sample?:
            readEarlier(than: run, backward: backward)
            return sample
        case nil: return try await read(index, backward: backward)
        }
    }

    private func start(of index: Int) -> Int { starts[max(0, starts.partitioningIndex { start in start > index } - 1)] }

    private func retireOldest() async throws(RenderingError) {
        switch retiring {
        case let pending?: try await pending.value()
        case nil:
            let pending = Deferred<Void, RenderingError>()
            retiring = pending
            defer {
                retiring = nil
                pending.resolve()
            }
            let oldest = runs.first { run in !run.isLive } ?? runs.first { run in !run.isBusy } ?? runs[0]
            let displaced = earlier?.run === oldest ? earlier.take() : nil
            displaced?.task.cancel()
            try await oldest.retire()
            runs.removeAll { run in run === oldest }
        }
    }

    private func readEarlier(than run: ClipRun, backward: Bool) {
        switch run.first {
        case let first? where backward && first > 0 && retiring == nil && runs.count < mostRuns:
            let last = first - 1
            let start = start(of: last)
            let covered = runs.contains { other in other.serves(last, from: start) }
            let next = try? covered ? nil : opened(at: max(last - room + 1, start))
            earlier =
                next.map { ahead in
                    earlier?.task.cancel()
                    runs.append(ahead)
                    return (ahead, Task { [room] in _ = try? await ahead.sample(last, keeping: room) })
                } ?? earlier
        default: break
        }
    }

    private func opened(at index: Int) throws(RenderingError) -> ClipRun {
        var settings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: encoding.pixelFormat, kCVPixelBufferMetalCompatibilityKey as String: true, AVVideoAllowWideColorKey: true]
        let asked = layers.sorted { one, other in one.value.rawValue < other.value.rawValue }.map(\.key)
        settings[AVVideoDecompressionPropertiesKey] = encoding.stereo.map { _ in [kVTDecompressionPropertyKey_RequestedMVHEVCVideoLayerIDs as String: asked] }
        let range = CMTimeRange(start: stamps[index], duration: .positiveInfinity)
        let samples = try RenderingError.bridging(as: { _ in .unreadable(url, as: "a clip") }, { try AVAssetReaderTrackOutput(track: track, outputSettings: settings).samples(of: asset, in: range) })
        return ClipRun(samples, of: url, from: index, among: stamps, layers: layers, within: windowBytes)
    }

    private static func frames(of track: AVAssetTrack, in asset: AVURLAsset, within range: CMTimeRange) async throws(any Error) -> [(stamp: CMTime, isWhole: Bool)] {
        let references = try AVAssetReaderSampleReferenceOutput(track: track).samples(of: asset)
        var frames: [(stamp: CMTime, isWhole: Bool)] = []
        while let buffer = try await references.next() {
            try RenderingError.checkCancellation()
            frames.append(contentsOf: buffer.sampleProperties.map { sample in (sample.timing.presentationTimeStamp, !sample.attachments.isNotSync) })
        }
        let shown = frames.filter { frame in frame.stamp.isNumeric && range.containsTime(frame.stamp) }.sorted { left, right in left.stamp < right.stamp }
        return shown.chunked { left, right in left.stamp == right.stamp }.map { same in (same[same.startIndex].stamp, same.contains(where: \.isWhole)) }
    }
}

extension ClipDecoder: MemoryPressureResponder {
    public func applyMemoryPressure(_ level: MemoryPressure) {
        earlier.take()?.task.cancel()
        runs.removeAll { run in !run.isBusy }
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
    let views: [ImageFrame.Eye?: CVReadOnlyPixelBuffer]
    let bytes: Int

    init(index: Int, views: [ImageFrame.Eye?: CVReadOnlyPixelBuffer]) {
        (self.index, self.views) = (index, views)
        bytes = Int(clamping: views.values.reduce(Int128.zero) { total, view in total + view.planeProperties.byteCount })
    }
}

private final class ClipRun: Sendable {
    private struct State: Sendable {
        var reached: Int
        var held: Deque<ClipSample> = []
        var bytes: Int128 = 0
        var isBusy = false
        var isLive = true

        func sample(_ index: Int) -> ClipSample? {
            let place = held.partitioningIndex { sample in sample.index >= index }
            return place < held.endIndex && held[place].index == index ? held[place] : nil
        }

        mutating func trim(to room: Int, within limit: Int, keeping minimum: Int = 0) { while held.count > minimum, held.count > room || bytes > limit { bytes -= Int128(held.removeFirst().bytes) } }
    }

    private let samples: ClipSamples
    private let url: URL
    private let stamps: [CMTime]
    private let layers: [Int64: ImageFrame.Eye]
    private let limit: Int
    private let turn = AsyncLock<Never>()
    private let state: Mutex<State>

    init(_ samples: ClipSamples, of url: URL, from index: Int, among stamps: [CMTime], layers: [Int64: ImageFrame.Eye], within limit: Int) {
        (self.samples, self.url, self.stamps, self.layers, self.limit) = (samples, url, stamps, layers, limit)
        state = Mutex(State(reached: index - 1))
    }

    var first: Int? { state.withLock { state in state.held.first?.index } }
    var isBusy: Bool { state.withLock(\.isBusy) }
    var isLive: Bool { state.withLock(\.isLive) }

    func serves(_ index: Int, from start: Int) -> Bool { state.withLock { state in state.isLive && (state.reached < index ? start <= state.reached + 1 : state.sample(index) != nil) } }

    func sample(_ index: Int, keeping room: Int) async throws(RenderingError) -> ClipSample? {
        try await turn.withLock { () async throws(RenderingError) in
            let isAhead = state.withLock { state in
                state.isBusy = true
                return state.reached < index
            }
            defer {
                state.withLock { state in
                    state.isBusy = false
                    state.trim(to: room, within: limit)
                }
            }
            while state.withLock({ state in state.isLive && state.reached < index }) { try await advance(keeping: room) }
            let (found, isLive) = state.withLock { state in (state.sample(index), state.isLive) }
            try RenderingError.require(found != nil || !isLive || !isAhead, .unreadable(url, as: "a clip"))
            return found
        }
    }

    func retire() async throws(RenderingError) {
        state.withLock { state in (state.isLive, state.held, state.bytes) = (false, [], 0) }
        await samples.cancel()
        try await turn.withLock { () async throws(RenderingError) in () }
    }

    private func advance(keeping room: Int) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        switch await Result(catching: { () async throws(RenderingError) in try await samples.next() }) {
        case .success(let buffer?): try keep(buffer, within: room)
        case .success(nil): state.withLock { state in state.reached = .max }
        case .failure(let error):
            let wasLive = state.withLock { state in exchange(&state.isLive, with: false) }
            try (wasLive ? error : nil)?.raise()
        }
    }

    private func keep(_ buffer: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>, within room: Int) throws(RenderingError) {
        let stamp = buffer.presentationTimeStamp
        let place = stamps.partitioningIndex { other in other >= stamp }
        let advances = place < stamps.count && stamps[place] == stamp && state.withLock { state in state.isLive && place > state.reached }
        let sample = try advances ? buffer.sample(at: place, by: layers) : nil
        state.withLock { state in
            switch sample {
            case let sample? where state.isLive:
                state.bytes += Int128(sample.bytes)
                state.held.append(sample)
                state.trim(to: room, within: limit, keeping: 1)
                state.reached = place
            default: break
            }
        }
    }
}

actor ClipSamples {
    private let reader: AVAssetReader
    private let provider: AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>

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
        let done = Deferred<Void, Never>()
        async let watching: Void = done.onCancellation { await self.cancel() }
        let sample = await Result { () async throws(RenderingError) in try await RenderingError.bridging(as: RenderingError.interrupted) { try await provider.next() } }
        done.resolve()
        await watching
        try RenderingError.checkCancellation()
        return try sample.get()
    }
    func cancel() {
        switch reader.status {
        case .reading: reader.cancelReading()
        default: ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [CVPixelBufferPlaneProperties] { var byteCount: Int128 { reduce(Int128.zero) { total, plane in total + Int128(plane.bytesPerRow) * Int128(plane.size.height) } } }

extension AVURLAsset { func shownVideoTrack() async throws(any Error) -> AVAssetTrack? { try await loadTracks(withMediaType: .video).async.first { track in try await track.load(.isEnabled) } } }

extension AVAssetReaderOutput {
    func samples(of asset: AVAsset, in range: CMTimeRange = CMTimeRange(start: .zero, duration: .positiveInfinity)) throws(any Error) -> ClipSamples {
        nonisolated(unsafe) let output = self
        nonisolated(unsafe) let source = asset
        return try unsafe ClipSamples(output, of: source, in: range)
    }
}

extension Deferred<Void, Never> {
    func onCancellation(_ cancel: @Sendable () async -> Void) async {
        switch await outcome() {
        case .some: ()
        case nil: await cancel()
        }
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
            return ClipSample(index: index, views: [nil: image])
        case .taggedBuffers(let buffers):
            let views = try buffers.map { buffer throws(RenderingError) in try buffer.view(by: layers) }.compactMap(\.self)
            let isMono = layers.isEmpty && views.count == 1 && views[0].eye == nil
            let seen = Set(views.compactMap(\.eye))
            try RenderingError.require(
                isMono || seen.count == ImageFrame.Eye.allCases.count && views.count == seen.count, .malformed, stating: "A frame of a stereo clip names each eye once, and one of this clip does not")
            return ClipSample(index: index, views: Dictionary(uniqueKeysWithValues: views.map { view in (view.eye, view.image) }))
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
        return try image.map { image throws(RenderingError) in
            let (stated, layer) = try tags.view
            let recorded = layer.flatMap { id in layers[id] }
            try RenderingError.require(layer == nil || layers.isEmpty || recorded != nil, .malformed, stating: "The video layer has no matching eye")
            try RenderingError.require(stated == nil || recorded == nil || stated == recorded, .malformed, stating: "A frame of this clip names one eye by its view and the other by its layer")
            return (stated ?? recorded, image)
        }
    }
}

extension [CMTag] {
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
