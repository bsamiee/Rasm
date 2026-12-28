internal import AVFoundation
internal import AsyncAlgorithms
internal import Concurrency
@unsafe @preconcurrency internal import CoreImage
internal import CoreMedia
@unsafe @preconcurrency internal import CoreVideo
public import Foundation
public import Rendering
internal import Synchronization

// --- [VALUES] --------------------------------------------------------------------------

private let lead: Duration = .milliseconds(500)
private let longestSkip: Duration = .seconds(2)
private let rounding: Duration = .microseconds(1)

// --- [TYPES] ---------------------------------------------------------------------------

public actor ClipDecoder {
    public enum Ending: Sendable {
        case hold
        case loop
    }

    public struct Frame: Sendable {
        public let picture: ImageTexture
        public let time: Duration
    }

    private struct Sample: Sendable {
        let image: CVReadOnlyPixelBuffer
        let time: Duration
    }

    private struct Run {
        let reader: AVAssetReader
        let samples: AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>
        let start: Duration
        let shown: Sample
        let next: Sample?

        func reaches(_ place: Duration) -> Bool { start <= place && (next.map { next in place < next.time || place - start <= longestSkip } ?? true) }

        func advanced(onto sample: Sample, before next: Sample?) -> Self { Self(reader: reader, samples: samples, start: sample.time, shown: sample, next: next) }
    }

    private enum Position: Hashable, Sendable {
        case live
        case exact
    }

    private struct Live: Sendable {
        var latest: Result<Frame, RenderingError>?
        var wanted: Duration?
        var isReading = false

        mutating func follow(_ time: Duration) -> Bool {
            wanted = time
            return !exchange(&isReading, with: true)
        }

        mutating func next() -> Duration? {
            isReading = wanted != nil
            return wanted.take()
        }
    }

    public nonisolated let length: Duration
    public nonisolated let width: Int
    public nonisolated let height: Int
    public nonisolated let framesPerSecond: Double
    private nonisolated let ending: Ending
    private nonisolated let url: URL
    private let asset: AVURLAsset
    private let track: AVAssetTrack
    private let format: OSType
    private let size: CGSize
    private let turn: CGAffineTransform
    private let longestSide: Int?
    private let queue: ImagingQueue
    private let order = AsyncLock(keyedBy: Position.self)
    private nonisolated let live = Mutex(Live())
    private var runs: [Position: Run] = [:]
    private var drawn: [Position: (sample: Duration, picture: ImageTexture)] = [:]

    public init(_ url: URL, ending: Ending = .loop, longestSide: Int? = nil, using queue: ImagingQueue, within memory: PixelBudget = .memory) async throws(RenderingError) {
        let asset = AVURLAsset(url: url)
        let refusal: (NSError) -> RenderingError = { _ in Task.isCancelled ? .cancelled : .unreadable(url, as: "a clip") }
        let (track, range, size, turn, description, rate) = try await RenderingError.bridging(as: refusal) {
            let track =
                switch try await asset.shownVideoTrack() {
                case let track?: track
                case nil: throw RenderingError.unreadable(url, as: "a clip")
                }
            let (range, size, turn, descriptions, rate) = try await track.load(.timeRange, .naturalSize, .preferredTransform, .formatDescriptions, .nominalFrameRate)
            return (track, range, size, turn, descriptions.first, Double(rate))
        }
        try RenderingError.require(range.end.isNumeric && range.end > .zero && size.width > 0 && size.height > 0, .region)
        let (width, height) = try CGRect(origin: .zero, size: size).applying(turn).size.fittedPixels(longestSide: longestSide ?? .max)
        try memory.admit(width: width, height: height, bytesPerPixel: MemoryLayout<SIMD4<Float16>>.stride)
        self.url = url
        self.asset = asset
        self.track = track
        self.size = size
        self.turn = turn
        self.ending = ending
        self.longestSide = longestSide
        self.queue = queue
        (self.width, self.height) = (width, height)
        framesPerSecond = rate > 0 ? rate : 30
        length = .seconds(range.end.seconds)
        format = description?.holdsBytes == true ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_64RGBAHalf
    }

    public nonisolated var timeline: ImageTimeline { .range(.zero..<length, framesPerSecond: framesPerSecond) }

    public nonisolated var sound: ClipSound { ClipSound(url, loop: ending == .loop ? length : nil) }

    // --- [FRAMES]

    public nonisolated func frame(at time: Duration) throws(RenderingError) -> Frame? {
        let (latest, starts) = live.withLock { held in (held.latest, held.follow(time)) }
        switch starts {
        case true: Task { await follow() }
        case false: ()
        }
        return try latest?.get()
    }

    public func exactFrame(at time: Duration) async throws(RenderingError) -> Frame { try await frame(at: time, from: .exact) }

    private func frame(at time: Duration, from position: Position) async throws(RenderingError) -> Frame {
        try await order.withLock(for: position) { () async throws(RenderingError) in
            let moment = time + rounding
            let rest = Duration(attoseconds: moment.attoseconds % length.attoseconds)
            let (place, passed): (Duration, Duration) =
                switch ending {
                case .hold: (max(moment, rounding), .zero)
                case .loop where rest < .zero: (rest + length, moment - rest - length)
                case .loop: (rest, moment - rest)
                }
            let sample = try await sample(at: place, from: position)
            let picture = try await picture(of: sample, for: position)
            return Frame(picture: picture, time: passed + sample.time)
        }
    }

    private func follow() async {
        while let time = live.withLock({ held in held.next() }) {
            let read = await Result { () async throws(RenderingError) in try await frame(at: time, from: .live) }
            live.withLock { held in held.latest = read }
        }
    }

    // --- [READING]

    private func sample(at place: Duration, from position: Position) async throws(RenderingError) -> Sample {
        let start =
            switch runs.removeValue(forKey: position) {
            case let held? where held.reaches(place): held
            default: try await opened(at: place)
            }
        let reached = try await advanced(start, to: place)
        runs[position] = reached
        return reached.shown
    }

    private func advanced(_ run: Run, to place: Duration) async throws(RenderingError) -> Run {
        switch run.next {
        case let next? where next.time <= place: try await advanced(run.advanced(onto: next, before: read(run.samples)), to: place)
        default: run
        }
    }

    private func opened(at place: Duration) async throws(RenderingError) -> Run {
        let start = max(min(place, length) - lead, .zero)
        let (reader, samples) = try RenderingError.bridging(as: refusal) {
            let reader = try AVAssetReader(asset: asset)
            reader.timeRange = CMTimeRange(start: CMTime(start), duration: .positiveInfinity)
            let settings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: format, kCVPixelBufferMetalCompatibilityKey as String: true, AVVideoAllowWideColorKey: true]
            let samples = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: settings))
            try reader.start()
            return (reader, samples)
        }
        return switch try await read(samples) {
        case let first?: Run(reader: reader, samples: samples, start: start, shown: first, next: try await read(samples))
        case nil: throw .unreadable(url, as: "a clip")
        }
    }

    private func read(_ samples: AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>) async throws(RenderingError) -> Sample? {
        let buffer = try await RenderingError.bridging(as: refusal) { try await samples.next() }
        return switch (buffer?.content, buffer?.presentationTimeStamp) {
        case (.pixelBuffer(let image)?, let time?) where time.isNumeric: Sample(image: image, time: .seconds(time.seconds))
        case (.some, _): try await read(samples)
        case (nil, _): nil
        }
    }

    private func refusal(_: NSError) -> RenderingError { Task.isCancelled ? .cancelled : .unreadable(url, as: "a clip") }

    // --- [DRAWING]

    private func picture(of sample: Sample, for position: Position) async throws(RenderingError) -> ImageTexture {
        switch drawn[position] {
        case let drawn? where drawn.sample == sample.time: return drawn.picture
        default:
            let coded = sample.image.withUnsafeBuffer { buffer in CIImage(cvPixelBuffer: buffer) }
            let shown = CGAffineTransform(scaleX: size.width / coded.extent.width, y: -size.height / coded.extent.height).concatenating(CGAffineTransform(translationX: 0, y: size.height))
                .concatenating(turn).concatenating(CGAffineTransform(scaleX: 1, y: -1))
            let (image, width, height) = try coded.transformed(by: shown).fitted(longestSide: longestSide ?? .max)
            let texture = try queue.makeTexture(width: width, height: height)
            try await queue.render(image, to: texture)
            let picture = try queue.picture(rendered: texture)
            drawn[position] = (sample.time, picture)
            return picture
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AVAsset { func shownVideoTrack() async throws(any Error) -> AVAssetTrack? { try await loadTracks(withMediaType: .video).async.first { track in try await track.load(.isEnabled) } } }

extension CMTime { init(_ time: Duration) { self.init(seconds: time / .seconds(1), preferredTimescale: CMTimeScale(NSEC_PER_SEC)) } }

extension CMFormatDescription {
    fileprivate var holdsBytes: Bool {
        let bits = extensions[.bitsPerComponent]?.propertyListRepresentation as? Int
        return bits.map { bits in bits <= UInt8.bitWidth } ?? (mediaSubType == .h264)
    }
}
