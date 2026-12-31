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
        let reading: ClipEdit.Reading
        var eye: ImageFrame.Eye? = nil
        var step: Step = .still
    }

    private struct Fallback: Hashable, Sendable {
        let reading: ClipEdit.Reading
        let eye: ImageFrame.Eye?
    }

    private static let mostRuns = 4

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
    private nonisolated let shown = Mutex<[Fallback: ClipEdit.Shot]>([:])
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
    private let room: Int
    private var runs: [ClipRun] = []
    private var earlier: Task<Void, Never>?

    public init(_ url: URL, longestSide: Int? = nil, using queue: ImagingQueue, within memory: PixelBudget = .memory) async throws(RenderingError) {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let opening: (NSError) -> RenderingError = { _ in Task.isCancelled ? .cancelled : .unreadable(url, as: "a clip") }
        let track = try await RenderingError.bridging(as: opening) { try await RenderingError.require(asset.shownVideoTrack(), or: .unreadable(url, as: "a clip")) }
        let (range, natural, turn, descriptions) = try await RenderingError.bridging(as: opening) { try await track.load(.timeRange, .naturalSize, .preferredTransform, .formatDescriptions) }
        let frames = try await RenderingError.bridging(as: opening) { try await Self.frames(of: track, in: asset, within: range) }
        let timeline = ImageTimeline.frames(at: frames.compactMap(\.stamp.duration), until: range.end.duration ?? .zero)
        try timeline.requireFrames()
        let description = descriptions.first
        let size = description?.presentationDimensions() ?? natural
        let coded: CGSize = description.map { format in CGSize(width: Int(format.dimensions.width), height: Int(format.dimensions.height)) } ?? natural
        let clean = description?.cleanAperture(originIsAtTopLeft: false) ?? CGRect(origin: .zero, size: natural)
        try RenderingError.require(size.width > 0 && size.height > 0 && coded.width > 0 && coded.height > 0 && !clean.isEmpty, .region)
        let visible = CGRect(origin: .zero, size: size).applying(turn).size
        let (width, height) = try visible.fittedPixels(longestSide: longestSide ?? .max)
        let picture = try memory.admit(width: width, height: height, bytesPerPixel: queue.colorContract.workingLayout.bytesPerPixel)
        let (encoding, headroom) = description?.clipFormat ?? (ClipEncoding(), 1)
        let decoded = description.map { format in encoding.decodedBytes(at: format.dimensions) } ?? picture
        (self.url, self.asset, self.track, self.size, self.turn, self.longestSide, self.queue, self.memory) = (url, asset, track, size, turn, longestSide, queue, memory)
        (self.width, self.height, self.timeline, self.encoding, self.headroom) = (width, height, timeline, encoding, headroom)
        isReduced = longestSide.map { side in CGFloat(side) < max(visible.width, visible.height) } ?? false
        aperture = clean.applying(CGAffineTransform(scaleX: 1 / coded.width, y: 1 / coded.height))
        layers = description?.eyes ?? [:]
        stamps = frames.map(\.stamp)
        starts = frames.indices.filter { index in index == 0 || frames[index].isWhole }
        room = min(max(memory.bytes / 8 / max(1, decoded), 1), 120)
        looks = RasterCache(.init(bytes: memory.bytes / 8)) { picture in picture.texture.residentByteCount }
        observeSystemPressure()
    }

    deinit { earlier?.cancel() }

    private static func frames(of track: AVAssetTrack, in asset: AVURLAsset, within range: CMTimeRange) async throws(any Error) -> [(stamp: CMTime, isWhole: Bool)] {
        let references = try AVAssetReaderSampleReferenceOutput(track: track).samples(of: asset)
        var frames: [(stamp: CMTime, isWhole: Bool)] = []
        while let buffer = try await references.next() {
            frames.append(contentsOf: buffer.sampleProperties.map { sample in (sample.timing.presentationTimeStamp, !sample.attachments.isNotSync) })
        }
        let shown = frames.filter { frame in frame.stamp.isNumeric && range.containsTime(frame.stamp) }.sorted { left, right in left.stamp < right.stamp }
        return shown.chunked { left, right in left.stamp == right.stamp }.map { same in (same[same.startIndex].stamp, same.contains(where: \.isWhole)) }
    }

    // --- [FRAMES]

    public nonisolated var length: Duration { timeline.start + timeline.span }

    public nonisolated var sound: ClipSound { ClipSound(url) }

    public nonisolated func index(at time: Duration) -> Int { timeline.index(at: time) }

    public nonisolated func frame(at time: Duration, eye: ImageFrame.Eye? = nil) async throws(RenderingError) -> Frame {
        let index = index(at: time)
        return Frame(picture: try await look(Look(index: index, reading: .picture, eye: eye)), index: index, time: timeline.time(of: index))
    }

    // --- [LOOKS]

    nonisolated func made(_ look: Look) -> ImageTexture? { looks[look] }

    nonisolated func latest(_ reading: ClipEdit.Reading, eye: ImageFrame.Eye?) -> ClipEdit.Shot? { shown.withLock { shown in shown[Fallback(reading: reading, eye: eye)] } }

    nonisolated func show(_ shot: ClipEdit.Shot, for look: Look) { shown.withLock { shown in shown[Fallback(reading: look.reading, eye: look.eye)] = shot } }

    nonisolated func look(_ look: Look, backward: Bool = false) async throws(RenderingError) -> ImageTexture {
        try await looks.prepare(look) { [self] () async throws(RenderingError) in try await make(look, backward: backward) }
    }

    private nonisolated func make(_ look: Look, backward: Bool) async throws(RenderingError) -> ImageTexture {
        let working = queue.colorContract.workingLayout.bytesPerPixel
        func still(_ index: Int, as reading: ClipEdit.Reading) async throws(RenderingError) -> ImageTexture {
            try await self.look(Look(index: index, reading: reading, eye: look.eye), backward: backward)
        }
        func drawing(_ bytesPerPixel: Int, over inputs: Int, _ draw: () async throws(RenderingError) -> ImageTexture) async throws(RenderingError) -> ImageTexture {
            try memory.admit(width: width, height: height, bytesPerPixel: bytesPerPixel + inputs * working)
            return try await memory.holding(memory.admit(width: width, height: height, bytesPerPixel: bytesPerPixel), draw)
        }
        switch look.step {
        case .still:
            let sample = try await pending.value(for: look.index) { [self] () async throws(RenderingError) in try await read(look.index, backward: backward) }
            return try await drawing(working, over: 0) { () async throws(RenderingError) in try await drawn(sample, as: look.reading, eye: look.eye) }
        case .between(let share, let flow):
            let (first, second) = (try await still(look.index, as: look.reading), try await still(look.index + 1, as: look.reading))
            let unmoved = shading_motion_field(across: .zero, down: .zero, span: 1, moment: 0, confident: 0, fit: .stretched)
            let seconds = Float((timeline.time(of: look.index + 1) - timeline.time(of: look.index)) / .seconds(1))
            let between = imaging_frame_between(at: share, of: seconds, flow: flow ?? .footage, forward: flow == nil ? unmoved : shading_motion_field())
            return try await drawing(working, over: 2) { () async throws(RenderingError) in
                let texture = try queue.makeTexture(width: width, height: height)
                _ = try await between.plan(between: first.texture, and: second.texture, forward: flow == nil ? first.texture : nil, into: texture).run(label: "Imaging.Clip", on: queue.ring)
                return ImageTexture(texture, colorSpace: first.colorSpace, orientation: first.orientation, alpha: first.alpha)
            }
        case .flowing(let before, let flow):
            let (first, second) = (try await still(before, as: .light), try await still(look.index, as: .light))
            return try await drawing(BitmapLayout.rgba32Float.bytesPerPixel, over: 2) { () async throws(RenderingError) in
                let texture = try queue.makeTexture(width: width, height: height, pixelFormat: BitmapLayout.rgba32Float.metalFormat)
                _ = try await flow.plan(from: first.texture, to: second.texture, forward: texture).run(label: "Imaging.Clip", on: queue.ring)
                return ImageTexture(texture, colorSpace: nil, orientation: .downMirrored, alpha: .opaque)
            }
        }
    }

    private nonisolated func drawn(_ sample: ClipSample, as reading: ClipEdit.Reading, eye: ImageFrame.Eye?) async throws(RenderingError) -> ImageTexture {
        defer { extendLifetime(sample) }
        let view = sample.views[nil] ?? sample.views[eye ?? encoding.stereo?.primary ?? .left]
        let coded = try RenderingError.require(view, or: .unreadable(url, as: "a clip")).withUnsafeBuffer { buffer in CIImage(cvPixelBuffer: buffer) }
        let whole = coded.extent
        let shown = aperture.applying(CGAffineTransform(scaleX: whole.width, y: whole.height))
        let fromTop = CGAffineTransform(translationX: -shown.minX, y: -shown.minY).concatenating(CGAffineTransform(scaleX: size.width / shown.width, y: -size.height / shown.height))
        let upright = fromTop.concatenating(CGAffineTransform(translationX: 0, y: size.height)).concatenating(turn).concatenating(CGAffineTransform(scaleX: 1, y: -1))
        let image = try coded.cropped(to: shown).transformed(by: upright).fitted(longestSide: longestSide ?? .max).image
        let texture = try queue.makeTexture(width: width, height: height)
        switch reading {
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
        let run = try await run(to: index, backward: backward)
        let sample = try await run.sample(index, keeping: backward ? room : min(room, 2))
        readEarlier(than: run, backward: backward)
        return switch sample {
        case let sample?: sample
        case nil: try await read(index, backward: backward)
        }
    }

    private func start(of index: Int) -> Int { starts[max(0, starts.partitioningIndex { start in start > index } - 1)] }

    private func run(to index: Int, backward: Bool) async throws(RenderingError) -> ClipRun {
        let found = runs.last { run in run.serves(index, from: start(of: index)) }
        switch (found, runs.count < Self.mostRuns) {
        case (let run?, _):
            runs = runs.filter { other in other !== run } + [run]
            return run
        case (nil, true):
            let run = try opened(at: backward ? max(index - room + 1, start(of: index)) : index)
            runs.append(run)
            return run
        case (nil, false):
            let oldest = runs.first { run in !run.isLive } ?? runs.first { run in !run.isBusy } ?? runs[0]
            try await oldest.retire()
            runs.removeAll { run in run === oldest }
            return try await run(to: index, backward: backward)
        }
    }

    private func readEarlier(than run: ClipRun, backward: Bool) {
        let last = (run.first ?? 0) - 1
        let isAsked = backward && last >= 0 && !runs.contains { other in other.serves(last, from: start(of: last)) }
        let idle = runs.first { other in other !== run && !other.isBusy }
        let kept = runs.count < Self.mostRuns ? runs : runs.filter { other in other !== idle }
        let ahead = try? isAsked && kept.count < Self.mostRuns ? opened(at: max(last - room + 1, start(of: last))) : nil
        let replaced = backward && ahead == nil ? nil : earlier
        runs = ahead.map { ahead in kept + [ahead] } ?? runs
        earlier = ahead.map { [room] ahead in Task { _ = await Result { () async throws(RenderingError) in try await ahead.sample(last, keeping: room) } } } ?? (backward ? earlier : nil)
        replaced?.cancel()
    }

    private func opened(at index: Int) throws(RenderingError) -> ClipRun {
        var settings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: encoding.pixelFormat, kCVPixelBufferMetalCompatibilityKey as String: true, AVVideoAllowWideColorKey: true]
        let asked = layers.sorted { one, other in one.value.rawValue < other.value.rawValue }.map(\.key)
        settings[AVVideoDecompressionPropertiesKey] = encoding.stereo.map { _ in [kVTDecompressionPropertyKey_RequestedMVHEVCVideoLayerIDs as String: asked] }
        let range = CMTimeRange(start: stamps[index], duration: .positiveInfinity)
        let samples = try RenderingError.bridging(as: { _ in .unreadable(url, as: "a clip") }) { try AVAssetReaderTrackOutput(track: track, outputSettings: settings).samples(of: asset, in: range) }
        return ClipRun(samples, of: url, from: index, among: stamps, layers: layers)
    }
}

extension ClipDecoder: MemoryPressureResponder {
    public func applyMemoryPressure(_: MemoryPressure) {
        earlier.take()?.cancel()
        runs.removeAll { run in !run.isBusy }
    }
}

extension ClipDecoder: Hashable {
    public static func == (left: ClipDecoder, right: ClipDecoder) -> Bool { left === right }

    public nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

// --- [SAMPLES]

private struct ClipSample: Sendable {
    let index: Int
    let views: [ImageFrame.Eye?: CVReadOnlyPixelBuffer]
}

private final class ClipRun: Sendable {
    private struct State: Sendable {
        var reached: Int
        var held: Deque<ClipSample> = []
        var isBusy = false
        var isLive = true
    }

    private static let opening = 8

    private let samples: ClipSamples
    private let url: URL
    private let stamps: [CMTime]
    private let layers: [Int64: ImageFrame.Eye]
    private let turn = AsyncLock<Never>()
    private let state: Mutex<State>

    init(_ samples: ClipSamples, of url: URL, from index: Int, among stamps: [CMTime], layers: [Int64: ImageFrame.Eye]) {
        (self.samples, self.url, self.stamps, self.layers) = (samples, url, stamps, layers)
        state = Mutex(State(reached: index - 1))
    }

    var first: Int? { state.withLock { state in state.held.first?.index } }
    var isBusy: Bool { state.withLock(\.isBusy) }
    var isLive: Bool { state.withLock(\.isLive) }

    func serves(_ index: Int, from start: Int) -> Bool {
        state.withLock { state in
            state.isLive && (state.held.contains { sample in sample.index == index } || state.reached < index && start <= state.reached + Self.opening)
        }
    }

    func sample(_ index: Int, keeping room: Int) async throws(RenderingError) -> ClipSample? {
        try await turn.withLock { () async throws(RenderingError) in
            let isAhead = state.withLock { state in
                state.isBusy = true
                return state.reached < index
            }
            defer { state.withLock { state in state.isBusy = false } }
            while state.withLock({ state in state.isLive && state.reached < index }) { try await advance(keeping: room) }
            let (found, isLive) = state.withLock { state in (state.held.first { sample in sample.index == index }, state.isLive) }
            try RenderingError.require(found != nil || !isLive || !isAhead, .unreadable(url, as: "a clip"))
            return found
        }
    }

    func retire() async throws(RenderingError) {
        state.withLock { state in (state.isLive, state.held) = (false, []) }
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
        let views = try place < stamps.count && stamps[place] == stamp ? buffer.views(by: layers) : [:]
        state.withLock { state in
            let isNext = state.isLive && place > state.reached && !views.isEmpty
            state.held.append(contentsOf: isNext ? [ClipSample(index: place, views: views)] : [])
            state.held.removeFirst(max(state.held.count - room, 0))
            state.reached = isNext ? place : state.reached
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

    isolated deinit { reader.cancelReading() }

    func next() async throws(RenderingError) -> CMReadySampleBuffer<CMSampleBuffer.DynamicContent>? {
        try await RenderingError.bridging(as: RenderingError.interrupted) { try await provider.next() }
    }

    func cancel() { reader.cancelReading() }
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

extension CMReadySampleBuffer<CMSampleBuffer.DynamicContent> {
    fileprivate func views(by layers: [Int64: ImageFrame.Eye]) throws(RenderingError) -> [ImageFrame.Eye?: CVReadOnlyPixelBuffer] {
        switch content {
        case .pixelBuffer(let image): return [nil: image]
        case .taggedBuffers(let buffers):
            let views = try buffers.map { buffer throws(RenderingError) in try buffer.view(by: layers) }.compactMap(\.self)
            let isMono = layers.isEmpty && views.count == 1 && views[0].eye == nil
            let seen = Set(views.compactMap(\.eye))
            try RenderingError.require(
                isMono || seen.count == ImageFrame.Eye.allCases.count && views.count == seen.count, .malformed, stating: "A frame of a stereo clip names each eye once, and one of this clip does not")
            return Dictionary(uniqueKeysWithValues: views.map { view in (view.eye, view.image) })
        default: return [:]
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
        let (stated, recorded) = (tags.firstValue(matchingCategory: .stereoView)?.eye, tags.firstValue(matchingCategory: .videoLayerID).flatMap { layer in layers[layer] })
        try RenderingError.require(stated == nil || recorded == nil || stated == recorded, .malformed, stating: "A frame of this clip names one eye by its view and the other by its layer")
        return image.map { image in (stated ?? recorded, image) }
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
        let named = (tagCollections ?? []).compactMap { tags in
            tags.firstValue(matchingCategory: .videoLayerID).flatMap { layer in tags.firstValue(matchingCategory: .stereoView)?.eye.map { eye in (layer, eye) } }
        }
        return Dictionary(named) { first, _ in first }
    }
}

extension CMTime {
    init(_ time: Duration) { self.init(seconds: time / .seconds(1), preferredTimescale: CMTimeScale(NSEC_PER_SEC)) }

    var duration: Duration? { isNumeric && timescale > 0 ? Duration.seconds(1) * value / Int64(timescale) : nil }
}
