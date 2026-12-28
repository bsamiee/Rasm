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

    enum Form: Hashable, Sendable {
        case working
        case light
    }

    enum Look: Hashable, Sendable {
        case frame(Int, form: Form, eye: ImageFrame.Eye?)
        case mixed(Int, share: Float, form: Form, eye: ImageFrame.Eye?)
        case moved(Int, share: Float, flow: Imaging_flow, form: Form, eye: ImageFrame.Eye?)
        case motion(from: Int, to: Int, flow: Imaging_flow)

        var form: Form? {
            switch self {
            case .frame(_, let form, _), .mixed(_, _, let form, _), .moved(_, _, _, let form, _): form
            case .motion: nil
            }
        }

        var isBetween: Bool {
            switch self {
            case .mixed, .moved: true
            case .frame, .motion: false
            }
        }
    }

    private struct Sample: Sendable {
        let index: Int
        let images: [CVReadOnlyPixelBuffer]
    }

    private struct Run {
        let reader: AVAssetReader
        let samples: AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>
        var held: [Sample] = []
        var isOver = false

        func taking(_ sample: Sample?, keeping room: Int) -> Self {
            Self(reader: reader, samples: samples, held: held.suffix(sample == nil ? room : room - 1) + [sample].compactMap(\.self), isOver: sample == nil)
        }

        func holds(_ index: Int) -> Bool { held.first.map { first in first.index <= index } == true && held.last.map { last in index <= last.index } == true }

        func reaches(_ index: Int, from start: Int) -> Bool { holds(index) || held.last.map { last in last.index < index && start <= last.index + ClipDecoder.opening } == true }
    }

    private struct Looks {
        var made: BoundedCache<Look, ImageTexture>
        var latest: [Form: ImageTexture] = [:]
    }

    private static let opening = 8
    private static let mostRuns = 4

    public nonisolated let url: URL
    public nonisolated let width: Int
    public nonisolated let height: Int
    public nonisolated let timeline: ImageTimeline
    public nonisolated let encoding: ClipEncoding
    public nonisolated let headroom: Float
    nonisolated let times: [Duration]
    nonisolated let isReduced: Bool
    nonisolated let queue: ImagingQueue
    private nonisolated let looks: Mutex<Looks>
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
        times = frames.map(\.time)
        starts = frames.indices.filter { index in index == 0 || frames[index].isWhole }
        room = max(2, min(memory.bytes / 8 / (Int(size.width * size.height) * 4), 120))
        looks = Mutex(Looks(made: BoundedCache(costLimit: max(memory.bytes / 8, 8 * picture)) { _, picture in (cost: picture.texture.allocatedSize, pinned: false) }))
    }

    private static func frames(of track: AVAssetTrack, in asset: AVURLAsset) async throws(any Error) -> [(time: Duration, isWhole: Bool)] {
        let reader = try AVAssetReader(asset: asset)
        let references = reader.outputProvider(for: AVAssetReaderSampleReferenceOutput(track: track))
        try reader.start()
        var frames: [(time: Duration, isWhole: Bool)] = []
        while let buffer = try await references.next() {
            frames.append(contentsOf: buffer.sampleProperties.compactMap { sample in sample.timing.presentationTimeStamp.duration.map { time in (time, !sample.attachments.isNotSync) } })
        }
        return frames.filter { frame in frame.time >= .zero }.sorted { left, right in left.time < right.time }.uniqued(on: \.time)
    }

    private static func refusal(of url: URL) -> (NSError) -> RenderingError { { _ in Task.isCancelled ? .cancelled : .unreadable(url, as: "a clip") } }

    // --- [FRAMES]

    public nonisolated var length: Duration { times[0] + timeline.span }

    public nonisolated var sound: ClipSound { ClipSound(url) }

    public nonisolated func index(at time: Duration) -> Int { index(of: time + ClipEdit.rounding) }

    nonisolated func index(of place: Duration) -> Int { max(0, times.partitioningIndex { start in start > place } - 1) }

    public nonisolated func frame(at time: Duration, eye: ImageFrame.Eye? = nil) async throws(RenderingError) -> Frame {
        let index = index(at: time)
        return Frame(picture: try await look(.frame(index, form: .working, eye: eye)), index: index, time: times[index])
    }

    // --- [LOOKS]

    nonisolated func made(_ look: Look) -> ImageTexture? { looks.withLock { looks in looks.made[look] } }

    nonisolated func latest(_ form: Form) -> ImageTexture? { looks.withLock { looks in looks.latest[form] } }

    nonisolated func look(_ look: Look, backward: Bool = false) async throws(RenderingError) -> ImageTexture {
        switch made(look) {
        case let made?: made
        case nil:
            try await making.value(for: look) { [self] () async throws(RenderingError) in
                let made = try await make(look, backward: backward)
                looks.withLock { looks in
                    looks.made[look] = made
                    switch look.form {
                    case let form?: looks.latest[form] = made
                    case nil: ()
                    }
                }
                return made
            }
        }
    }

    private nonisolated func make(_ look: Look, backward: Bool) async throws(RenderingError) -> ImageTexture {
        switch look {
        case .frame(let index, let form, let eye): return try await drawn(sample(index, backward: backward), as: form, eye: eye)
        case .mixed(let index, let share, let form, let eye):
            let (first, second) = try await neighbors(of: index, form: form, eye: eye, backward: backward)
            let mix = CIFilter.dissolveTransition()
            mix.inputImage = try first.image()
            mix.targetImage = try second.image()
            mix.time = share
            return switch mix.outputImage {
            case let mixed?: try await drawn(mixed, as: form)
            case nil: throw .renderFailed(nil)
            }
        case .moved(let index, let share, let flow, let form, let eye):
            let (first, second) = try await neighbors(of: index, form: form, eye: eye, backward: backward)
            let between = Imaging_frame_between(at: share, of: Float((times[index + 1] - times[index]) / .seconds(1)), flow: flow)
            let texture = try queue.makeTexture(width: width, height: height)
            try await run(between.plan(between: first.texture, and: second.texture, into: texture))
            return ImageTexture(texture, colorSpace: first.colorSpace, orientation: first.orientation, alpha: first.alpha)
        case .motion(let from, let to, let flow):
            let first = try await self.look(.frame(from, form: .light, eye: nil), backward: backward)
            let second = try await self.look(.frame(to, form: .light, eye: nil), backward: backward)
            let texture = try queue.makeTexture(width: width, height: height, pixelFormat: .rgba32Float)
            try await run(flow.plan(from: first.texture, to: second.texture, forward: texture))
            return ImageTexture(texture, colorSpace: nil, orientation: .downMirrored, alpha: .opaque)
        }
    }

    private nonisolated func neighbors(of index: Int, form: Form, eye: ImageFrame.Eye?, backward: Bool) async throws(RenderingError) -> (ImageTexture, ImageTexture) {
        let first = try await look(.frame(index, form: form, eye: eye), backward: backward)
        return (first, try await look(.frame(index + 1, form: form, eye: eye), backward: backward))
    }

    private nonisolated func run(_ plan: Pass.Plan) async throws(RenderingError) {
        _ = try await queue.ring.submit(label: "Imaging.Clip") { graph throws(RenderingError) in try graph.encode([.plan(plan)]) }.completion()
    }

    private nonisolated func drawn(_ image: CIImage, as form: Form) async throws(RenderingError) -> ImageTexture {
        let texture = try queue.makeTexture(width: width, height: height)
        switch form {
        case .working:
            try await queue.render(image, to: texture)
            return try queue.picture(rendered: texture)
        case .light:
            let space = PixelColorSpace.extendedLinearSRGB.cgColorSpace
            try await queue.ciContext.render(image, to: texture, bounds: nil, on: queue.commandQueue) { destination in
                (destination.isFlipped, destination.alphaMode, destination.colorSpace) = (true, .unpremultiplied, space)
            }
            return ImageTexture(texture, colorSpace: space, orientation: .downMirrored, alpha: .straight)
        }
    }

    private func drawn(_ sample: Sample, as form: Form, eye: ImageFrame.Eye?) async throws(RenderingError) -> ImageTexture {
        let coded = sample.images[min(eye?.rawValue ?? 0, sample.images.count - 1)].withUnsafeBuffer { buffer in CIImage(cvPixelBuffer: buffer) }
        let shown = CGAffineTransform(scaleX: size.width / coded.extent.width, y: -size.height / coded.extent.height).concatenating(CGAffineTransform(translationX: 0, y: size.height))
            .concatenating(turn).concatenating(CGAffineTransform(scaleX: 1, y: -1))
        return try await drawn(coded.transformed(by: shown).fitted(longestSide: longestSide ?? .max).image, as: form)
    }

    // --- [READING]

    private func start(of index: Int) -> Int { starts[max(0, starts.partitioningIndex { start in start > index } - 1)] }

    private func sample(_ index: Int, backward: Bool) async throws(RenderingError) -> Sample {
        let start = start(of: index)
        let place = runs.lastIndex { run in run.reaches(index, from: start) }
        switch (place, earlier) {
        case (nil, let earlier?) where earlier.index == index:
            await earlier.read.value
            self.earlier = nil
            return try await sample(index, backward: backward)
        default:
            let run = try await read(place.map { place in runs.remove(at: place) }, to: index, backward: backward)
            switch run.held.last(where: { sample in sample.index <= index }) ?? run.held.first {
            case let sample?:
                let before = run.held[0].index - 1
                let isAsked = backward && before >= 0 && earlier?.index != before && !runs.contains { run in run.holds(before) }
                earlier = isAsked ? (before, Task { _ = await Result { () async throws(RenderingError) in try await read(nil, to: before, backward: true) } }) : earlier
                return sample
            case nil: throw .unreadable(url, as: "a clip")
            }
        }
    }

    @discardableResult private func read(_ held: Run?, to index: Int, backward: Bool) async throws(RenderingError) -> Run {
        let started =
            switch held {
            case let held?: held
            case nil: try opened(at: backward ? max(index - room + 1, start(of: index)) : index)
            }
        let run = try await advanced(started, to: index, keeping: backward ? room : 2)
        runs = runs.suffix(Self.mostRuns - 1) + [run]
        return run
    }

    private func advanced(_ run: Run, to index: Int, keeping room: Int) async throws(RenderingError) -> Run {
        switch run.isOver || run.held.last.map({ last in last.index >= index }) == true {
        case true: run
        case false: try await advanced(run.taking(next(from: run.samples), keeping: room), to: index, keeping: room)
        }
    }

    private func opened(at index: Int) throws(RenderingError) -> Run {
        try RenderingError.bridging(as: Self.refusal(of: url)) {
            let reader = try AVAssetReader(asset: asset)
            reader.timeRange = CMTimeRange(start: CMTime(times[index]), duration: .positiveInfinity)
            var settings: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: encoding.pixelFormat, kCVPixelBufferMetalCompatibilityKey as String: true, AVVideoAllowWideColorKey: true
            ]
            settings[AVVideoDecompressionPropertiesKey] = encoding.stereo.map { _ in [kVTDecompressionPropertyKey_RequestedMVHEVCVideoLayerIDs as String: ImageFrame.Eye.allCases.map(\.rawValue)] }
            let samples = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: settings))
            try reader.start()
            return Run(reader: reader, samples: samples)
        }
    }

    private func next(from samples: AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>) async throws(RenderingError) -> Sample? {
        let buffer = try await RenderingError.bridging(as: Self.refusal(of: url)) { try await samples.next() }
        return switch (buffer?.content, buffer?.presentationTimeStamp.duration) {
        case (.pixelBuffer(let image)?, let time?): Sample(index: index(at: time), images: [image])
        case (.taggedBuffers(let buffers)?, let time?): Sample(index: index(at: time), images: buffers.eyes)
        case (.some, _): try await next(from: samples)
        case (nil, _): nil
        }
    }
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
            }
        }
    }
}

extension CMTaggedDynamicBuffer { fileprivate var isLeft: Bool { tags.firstValue(matchingCategory: .stereoView)?.contains(.leftEye) == true } }

extension CMTime {
    init(_ time: Duration) { self.init(seconds: time / .seconds(1), preferredTimescale: CMTimeScale(NSEC_PER_SEC)) }

    var duration: Duration? { isNumeric && timescale > 0 ? .seconds(1) * value / Int64(timescale) : nil }
}

