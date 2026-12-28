internal import AVFoundation
internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
internal import Containers
@unsafe @preconcurrency internal import CoreImage
internal import CoreImage.CIFilterBuiltins
internal import CoreMedia
@unsafe @preconcurrency internal import CoreVideo
public import Foundation
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
public import Rendering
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
        case mixed(Float)
        case moved(Float, Imaging_flow)
        case flowing(from: Int, Imaging_flow)
    }

    struct Look: Hashable, Sendable {
        let index: Int
        let reading: ClipEdit.Reading
        var eye: ImageFrame.Eye? = nil
        var step: Step = .still
    }

    private struct Sample: Sendable {
        let index: Int
        let images: [CVReadOnlyPixelBuffer]
    }

    private struct Run {
        let samples: ClipSamples
        var held: [Sample] = []
        var isOver = false

        var last: Int { held.last?.index ?? -1 }

        func holds(_ index: Int) -> Bool { index <= last && held.contains { sample in sample.index <= index } }

        func reaches(_ index: Int, from start: Int) -> Bool { holds(index) || !held.isEmpty && last < index && start <= last + ClipDecoder.opening }
    }

    private static let opening = 8
    private static let mostRuns = 4

    public nonisolated let url: URL
    public nonisolated let width: Int
    public nonisolated let height: Int
    public nonisolated let timeline: ImageTimeline
    public nonisolated let encoding: ClipEncoding
    public nonisolated let headroom: Float
    nonisolated let isReduced: Bool
    nonisolated let queue: ImagingQueue
    private nonisolated let looks: Mutex<(made: BoundedCache<Look, ImageTexture>, latest: [ClipEdit.Reading: ImageTexture])>
    private nonisolated let making = SharedTasks<Look, ImageTexture, RenderingError>()
    private let starts: [Int]
    private let asset: AVURLAsset
    private let track: AVAssetTrack
    private let size: CGSize
    private let turn: CGAffineTransform
    private let longestSide: Int?
    private let room: Int
    private var runs: [Run] = []
    private var earlier: (index: Int, read: Task<Void, Never>)?

    public init(_ url: URL, longestSide: Int? = nil, using queue: ImagingQueue, within memory: PixelBudget = .memory) async throws(RenderingError) {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let (track, size, turn, description, frames, timeline) = try await RenderingError.bridging(as: Self.refusal(of: url)) {
            let track =
                switch try await asset.shownVideoTrack() {
                case let track?: track
                case nil: throw RenderingError.unreadable(url, as: "a clip")
                }
            let (range, size, turn, descriptions) = try await track.load(.timeRange, .naturalSize, .preferredTransform, .formatDescriptions)
            let end = range.end.duration ?? .zero
            let frames = try await Self.frames(of: track, in: asset).filter { frame in frame.time < end }
            return (track, size, turn, descriptions.first, frames, ImageTimeline.frames(at: frames.map(\.time), until: end))
        }
        try timeline.requireFrames()
        try RenderingError.require(size.width > 0 && size.height > 0, .region)
        let (width, height) = try CGRect(origin: .zero, size: size).applying(turn).size.fittedPixels(longestSide: longestSide ?? .max)
        isReduced = longestSide.map { side in CGFloat(side) < max(size.width, size.height) } ?? false
        let picture = try memory.admit(width: width, height: height, bytesPerPixel: MemoryLayout<SIMD4<Float16>>.stride)
        (self.url, self.asset, self.track, self.size, self.turn, self.longestSide, self.queue) = (url, asset, track, size, turn, longestSide, queue)
        (self.width, self.height, self.timeline) = (width, height, timeline)
        encoding = description?.clipEncoding ?? ClipEncoding()
        headroom = description?.clipHeadroom ?? 1
        starts = frames.indices.filter { index in index == 0 || frames[index].isWhole }
        room = max(2, min(memory.bytes / 8 / (Int(size.width * size.height) * 4), 120))
        looks = Mutex((made: BoundedCache(costLimit: max(memory.bytes / 8, 8 * picture)) { _, picture in (cost: picture.texture.allocatedSize, pinned: false) }, latest: [:]))
    }

    private static func frames(of track: AVAssetTrack, in asset: AVURLAsset) async throws(any Error) -> [(time: Duration, isWhole: Bool)] {
        let references = try ClipSamples(AVAssetReaderSampleReferenceOutput(track: track), of: asset)
        var frames: [(time: Duration, isWhole: Bool)] = []
        while let buffer = try await references.next() {
            frames.append(contentsOf: buffer.sampleProperties.compactMap { sample in sample.timing.presentationTimeStamp.duration.map { time in (time, !sample.attachments.isNotSync) } })
        }
        return frames.filter { frame in frame.time >= .zero }.sorted { left, right in left.time < right.time }.uniqued(on: \.time)
    }

    private static func refusal(of url: URL) -> (NSError) -> RenderingError { { _ in Task.isCancelled ? .cancelled : .unreadable(url, as: "a clip") } }

    // --- [FRAMES]

    public nonisolated var length: Duration { timeline.start + timeline.span }

    public nonisolated var sound: ClipSound { ClipSound(url) }

    public nonisolated func index(at time: Duration) -> Int { timeline.index(at: time + ClipEdit.rounding) }

    public nonisolated func frame(at time: Duration, eye: ImageFrame.Eye? = nil) async throws(RenderingError) -> Frame {
        let index = index(at: time)
        return Frame(picture: try await look(Look(index: index, reading: .picture, eye: eye)), index: index, time: timeline.time(of: index))
    }

    // --- [LOOKS]

    nonisolated func made(_ look: Look) -> ImageTexture? { looks.withLock { looks in looks.made[look] } }

    nonisolated func latest(_ reading: ClipEdit.Reading) -> ImageTexture? { looks.withLock { looks in looks.latest[reading] } }

    nonisolated func look(_ look: Look, backward: Bool = false) async throws(RenderingError) -> ImageTexture {
        switch made(look) {
        case let made?: made
        case nil:
            try await making.value(for: look) { [self] () async throws(RenderingError) in
                let made = try await make(look, backward: backward)
                looks.withLock { looks in (looks.made[look], looks.latest[look.reading]) = (made, made) }
                return made
            }
        }
    }

    private nonisolated func make(_ look: Look, backward: Bool) async throws(RenderingError) -> ImageTexture {
        func still(_ index: Int, as reading: ClipEdit.Reading) async throws(RenderingError) -> ImageTexture {
            try await self.look(Look(index: index, reading: reading, eye: look.eye), backward: backward)
        }
        switch look.step {
        case .still: return try await drawn(sample(look.index, backward: backward), as: look.reading, eye: look.eye)
        case .mixed(let share):
            let (first, second) = (try await still(look.index, as: look.reading), try await still(look.index + 1, as: look.reading))
            let mix = CIFilter.dissolveTransition()
            (mix.inputImage, mix.targetImage, mix.time) = (try first.image(), try second.image(), share)
            return switch mix.outputImage {
            case let mixed?: try await drawn(mixed, as: look.reading)
            case nil: throw .renderFailed(nil)
            }
        case .moved(let share, let flow):
            let (first, second) = (try await still(look.index, as: look.reading), try await still(look.index + 1, as: look.reading))
            let seconds = (timeline.time(of: look.index + 1) - timeline.time(of: look.index)) / .seconds(1)
            let texture = try queue.makeTexture(width: width, height: height)
            try await run(Imaging_frame_between(at: share, of: Float(seconds), flow: flow).plan(between: first.texture, and: second.texture, into: texture))
            return ImageTexture(texture, colorSpace: first.colorSpace, orientation: first.orientation, alpha: first.alpha)
        case .flowing(let before, let flow):
            let (first, second) = (try await still(before, as: .light), try await still(look.index, as: .light))
            let texture = try queue.makeTexture(width: width, height: height, pixelFormat: .rgba32Float)
            try await run(flow.plan(from: first.texture, to: second.texture, forward: texture))
            return ImageTexture(texture, colorSpace: nil, orientation: .downMirrored, alpha: .opaque)
        }
    }

    private nonisolated func run(_ plan: Pass.Plan) async throws(RenderingError) {
        _ = try await queue.ring.submit(label: "Imaging.Clip") { graph throws(RenderingError) in try graph.encode([.plan(plan)]) }.completion()
    }

    private nonisolated func drawn(_ image: CIImage, as reading: ClipEdit.Reading) async throws(RenderingError) -> ImageTexture {
        let texture = try queue.makeTexture(width: width, height: height)
        switch reading {
        case .picture:
            try await queue.render(image, to: texture)
            return try queue.picture(rendered: texture)
        case .light, .motion:
            let space = PixelColorSpace.extendedLinearSRGB.cgColorSpace
            try await queue.ciContext.render(image, to: texture, bounds: nil, on: queue.commandQueue) { destination in
                (destination.isFlipped, destination.alphaMode, destination.colorSpace) = (true, .unpremultiplied, space)
            }
            return ImageTexture(texture, colorSpace: space, orientation: .downMirrored, alpha: .straight)
        }
    }

    private func drawn(_ sample: Sample, as reading: ClipEdit.Reading, eye: ImageFrame.Eye?) async throws(RenderingError) -> ImageTexture {
        let coded = sample.images[min(eye?.rawValue ?? 0, sample.images.count - 1)].withUnsafeBuffer { buffer in CIImage(cvPixelBuffer: buffer) }
        let shown = CGAffineTransform(scaleX: size.width / coded.extent.width, y: -size.height / coded.extent.height).concatenating(CGAffineTransform(translationX: 0, y: size.height))
            .concatenating(turn).concatenating(CGAffineTransform(scaleX: 1, y: -1))
        return try await drawn(coded.transformed(by: shown).fitted(longestSide: longestSide ?? .max).image, as: reading)
    }

    // --- [READING]

    private func sample(_ index: Int, backward: Bool) async throws(RenderingError) -> Sample {
        await (earlier?.index == index ? earlier.take() : nil)?.read.value
        let run = try await read(to: index, backward: backward)
        let before = (run.held.first?.index ?? 0) - 1
        let isAsked = backward && before >= 0 && earlier?.index != before && !runs.contains { run in run.holds(before) }
        earlier = isAsked ? (before, Task { _ = await Result { () async throws(RenderingError) in try await read(to: before, backward: true) } }) : earlier
        switch run.held.last(where: { sample in sample.index <= index }) ?? run.held.first {
        case let sample?: return sample
        case nil: throw .unreadable(url, as: "a clip")
        }
    }

    private func read(to index: Int, backward: Bool) async throws(RenderingError) -> Run {
        let start = starts[max(0, starts.partitioningIndex { start in start > index } - 1)]
        var run =
            switch runs.lastIndex(where: { run in run.reaches(index, from: start) }) {
            case let place?: runs.remove(at: place)
            case nil: try opened(at: backward ? max(index - room + 1, start) : index)
            }
        while !run.isOver && run.last < index {
            switch try await next(from: run.samples) {
            case let sample?: run.held = run.held.suffix((backward ? room : 2) - 1) + [sample]
            case nil: run.isOver = true
            }
        }
        runs = runs.suffix(Self.mostRuns - 1) + [run]
        return run
    }

    private func opened(at index: Int) throws(RenderingError) -> Run {
        var settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: encoding.pixelFormat, kCVPixelBufferMetalCompatibilityKey as String: true, AVVideoAllowWideColorKey: true
        ]
        settings[AVVideoDecompressionPropertiesKey] = encoding.stereo.map { _ in [kVTDecompressionPropertyKey_RequestedMVHEVCVideoLayerIDs as String: ImageFrame.Eye.allCases.map(\.rawValue)] }
        let range = CMTimeRange(start: CMTime(timeline.time(of: index)), duration: .positiveInfinity)
        return Run(samples: try RenderingError.bridging(as: Self.refusal(of: url)) { try ClipSamples(AVAssetReaderTrackOutput(track: track, outputSettings: settings), of: asset, in: range) })
    }

    private func next(from samples: ClipSamples) async throws(RenderingError) -> Sample? {
        let buffer = try await RenderingError.bridging(as: Self.refusal(of: url)) { try await samples.next() }
        return switch (buffer?.content, buffer?.presentationTimeStamp.duration) {
        case (.pixelBuffer(let image)?, let time?): Sample(index: index(at: time), images: [image])
        case (.taggedBuffers(let buffers)?, let time?): Sample(index: index(at: time), images: buffers.eyes)
        case (.some, _): try await next(from: samples)
        case (nil, _): nil
        }
    }
}

struct ClipSamples {
    private let reader: AVAssetReader
    private let provider: AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>

    init(_ output: AVAssetReaderOutput, of asset: AVAsset, in range: CMTimeRange = CMTimeRange(start: .zero, duration: .positiveInfinity)) throws(any Error) {
        reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        provider = reader.outputProvider(for: output)
        try reader.start()
    }

    func next() async throws(any Error) -> CMReadySampleBuffer<CMSampleBuffer.DynamicContent>? { try await provider.next() }

    func cancel() { reader.cancelReading() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ClipDecoder: Hashable {
    public static func == (left: ClipDecoder, right: ClipDecoder) -> Bool { left === right }

    public nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

extension AVAsset { func shownVideoTrack() async throws(any Error) -> AVAssetTrack? { try await loadTracks(withMediaType: .video).async.first { track in try await track.load(.isEnabled) } } }

extension [CMTaggedDynamicBuffer] {
    fileprivate var eyes: [CVReadOnlyPixelBuffer] {
        sorted { left, right in left.isLeft && !right.isLeft }.compactMap { buffer in
            switch buffer.content {
            case .pixelBuffer(let image): image
            case .pixelSampleBuffer(let sample): sample.content
            case .dataSampleBuffer: nil
            @unknown default: nil
            }
        }
    }
}

extension CMTaggedDynamicBuffer { fileprivate var isLeft: Bool { tags.firstValue(matchingCategory: .stereoView)?.contains(.leftEye) == true } }

extension CMTime {
    init(_ time: Duration) { self.init(seconds: time / .seconds(1), preferredTimescale: CMTimeScale(NSEC_PER_SEC)) }

    var duration: Duration? { isNumeric && timescale > 0 ? Duration.seconds(1) * value / Int64(timescale) : nil }
}

