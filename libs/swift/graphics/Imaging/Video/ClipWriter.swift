internal import AVFoundation
internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
@unsafe @preconcurrency internal import CoreImage
internal import CoreMedia
@unsafe @preconcurrency internal import CoreVideo
internal import Dispatch
internal import Encoding
public import Foundation
internal import Host
@unsafe @preconcurrency internal import Metal
public import Rendering
public import SchedulingLayout
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

private protocol PictureReceiver {
    var pixelBufferPool: CVMutablePixelBuffer.Pool? { get }

    func append(_ views: [CodedView], at time: CMTime) async throws(any Error)
    func finish()
}

private actor ClipWriter {
    nonisolated let ending = Deferred<Void, RenderingError>()
    nonisolated let bytesPerGroup: Int
    private nonisolated let format: ClipEncoding.Format
    private nonisolated let queue: ImagingQueue
    private nonisolated let memory: PixelBudget
    private nonisolated let pool: CVMutablePixelBuffer.Pool
    private let writer: AVAssetWriter
    private let pictures: any PictureReceiver
    private let sound: (samples: ClipSamples, receiver: AVAssetWriterInput.SampleBufferReceiver)?
    private var finishing = false
    private var levels: SIMD2<Float>?

    init(_ format: ClipEncoding.Format, to file: URL, over timeline: ImageTimeline, sounds: [ClipSound], by queue: ImagingQueue, within memory: PixelBudget) async throws(RenderingError) {
        let encoding = format.encoding
        let settings = try format.settings(over: timeline)
        let mix = try await ClipSound.mix(sounds, over: timeline, in: file.deletingLastPathComponent())
        let writer = try RenderingError.bridging(as: RenderingError.unwritten) { try AVAssetWriter(outputURL: file, fileType: format.file) }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        (input.mediaTimeScale, writer.movieTimeScale) = (ImageTimeline.ticksPerSecond, ImageTimeline.ticksPerSecond)
        try RenderingError.require(
            writer.canApply(outputSettings: settings, forMediaType: .video) && writer.canAdd(input), .unfit, at: "codec",
            stating: "A \(file.pathExtension) file holds no \(encoding.codec) with these settings")
        var buffers = CVPixelBufferCreationAttributes(pixelFormatType: CVPixelFormatType(rawValue: encoding.pixelFormat), size: format.size, compatibility: .metalTexture)
        buffers.backing = .ioSurface
        let pictures: any PictureReceiver =
            switch encoding.stereo {
            case nil: writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: buffers)
            case .some: writer.inputTaggedPixelBufferGroupReceiver(for: input, pixelBufferAttributes: buffers)
            }
        let audio = try mix.map { mix throws(RenderingError) in
            let hearing = encoding.sound.settings(mix.format)
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: hearing)
            try RenderingError.require(
                writer.canApply(outputSettings: hearing, forMediaType: .audio) && writer.canAdd(input), .unfit, at: "sound", stating: "A \(file.pathExtension) file holds no sound with these settings")
            return (mix, writer.inputReceiver(for: input))
        }
        let (pool, bytes, sound) = try RenderingError.bridging(as: RenderingError.unwritten) {
            try writer.start()
            do {
                let pool = try RenderingError.require(pictures.pixelBufferPool, or: .unwritten(writer.error as NSError?))
                let bytes = try pool.makeMutablePixelBuffer().planeProperties.byteCount
                try RenderingError.checkCancellation()
                let sound = try audio.map { mix, receiver in (try mix.samples(until: timeline.shown(timeline.count)), receiver) }
                return (pool, bytes, sound)
            } catch {
                writer.cancelWriting()
                throw error
            }
        }
        writer.startSession(atSourceTime: .zero)
        self.sound = sound
        (self.format, self.queue, self.memory, self.pool, self.writer, self.pictures) = (format, queue, memory, pool, writer, pictures)
        let coded = CMVideoDimensions(width: Int32(format.size.width), height: Int32(format.size.height))
        bytesPerGroup = max(Int(clamping: bytes * Int128(encoding.eyes.count)), encoding.decodedBytes(at: coded))
    }

    // --- [SAMPLES]

    func append(_ frames: [ImageFrame], within remaining: Int) async throws(RenderingError) {
        let eyes = format.encoding.eyes
        let isGroup = frames.count == eyes.count && Set(frames.map(\.eye)) == Set(eyes) && frames.allSatisfy { frame in frame.index == frames[0].index && frame.timeline == frames[0].timeline }
        try RenderingError.require(isGroup, .parameters)
        try ending.requireWriting()
        let (views, grant) = try await converted(frames, within: remaining)
        defer { extendLifetime(grant) }
        try ending.requireWriting()
        try await answering { try await pictures.append(views, at: frames[0].timeline.shown(frames[0].index)) }
        levels = views.compactMap(\.levels).reduce(levels) { brightest, levels in pointwiseMax(brightest ?? levels, levels) }
    }

    private func converted(_ frames: [ImageFrame], within remaining: Int) async throws(RenderingError) -> ([CodedView], Reservation) {
        func group(charging bytes: Int) async throws(RenderingError) -> ([CodedView], Reservation) {
            let grant = try await memory.reserve(bytes)
            try ending.requireWriting()
            let views = try await frames.concurrentMap { [self] frame async throws(RenderingError) in try await coded(frame, within: bytes / frames.count, holding: grant) }
            return (views, grant)
        }
        do throws(RenderingError) { return try await group(charging: bytesPerGroup) } catch .unmet(.capacity(let required, let allowed))
            where allowed == bytesPerGroup / frames.count && required > allowed
        {
            let bytes = Int(clamping: Int128(required) * Int128(frames.count))
            try RenderingError.require(bytes <= remaining, .capacity(bytes, limit: remaining))
            return try await group(charging: bytes)
        }
    }

    private nonisolated func coded(_ frame: ImageFrame, within bytes: Int, holding grant: Reservation) async throws(RenderingError) -> CodedView {
        let picture = try queue.picture(rendered: frame.texture).image()
        let mapped = try format.encoding.highlights.map { mapping throws(RenderingError) in try queue.colorContract.mapHighlights(picture, using: mapping) } ?? picture
        let area = CGRect(origin: .zero, size: CGSize(format.size))
        let image = mapped.placed(in: area, fit: .stretched)
        let alpha: CIRenderDestinationAlphaMode =
            switch format.encoding.alpha {
            case .premultiplied: .premultiplied
            case .straight: .unpremultiplied
            case .opaque: .none
            }
        return try await ImageResources.bitmaps.run(on: .global(qos: .userInitiated)) { [format, pool, context = queue.ciContext] () throws(RenderingError) -> CodedView in
            defer { extendLifetime(grant) }
            return try RenderingError.bridging(as: RenderingError.renderFailed) {
                var buffer = try pool.makeMutablePixelBuffer()
                let actual = Int(clamping: buffer.planeProperties.byteCount)
                try RenderingError.require(actual <= bytes, .capacity(actual, limit: bytes))
                buffer.attachments.removeAll()
                buffer.attachments.update(from: format.tags)
                let levels = try buffer.withUnsafeBuffer { pixels -> SIMD2<Float>? in
                    let destination = CIRenderDestination(pixelBuffer: pixels)
                    (destination.isFlipped, destination.alphaMode, destination.isDithered) = (true, alpha, !format.encoding.codec.isDeep)
                    _ = try context.startTask(toRender: image, from: area, to: destination, at: .zero).waitUntilCompleted()
                    return try (format.range.isMeasured ? pixels : nil).map { pixels throws(RenderingError) in
                        context.calculateHDRStats(for: pixels)
                        let picture = CIImage(cvPixelBuffer: pixels)
                        try RenderingError.require(picture.contentHeadroom >= 1, .renderFailed(nil))
                        return SIMD2(picture.contentHeadroom, picture.contentAverageLightLevel) * referenceWhite
                    }
                }
                return CodedView(eye: frame.eye, pixels: CVReadOnlyPixelBuffer(buffer), levels: levels)
            }
        }
    }

    func play() async {
        do throws(RenderingError) {
            try await answering {
                while let sample = try await sound?.samples.next() {
                    try ending.requireWriting()
                    try await sound?.receiver.append(sample)
                }
                try ending.requireWriting()
                sound?.receiver.finish()
            }
        } catch { ending.resolve(with: .failure(error)) }
    }

    private func answering(_ body: () async throws(any Error) -> Void) async throws(RenderingError) {
        do { try await body() } catch {
            try ending.requireWriting()
            throw error as? RenderingError ?? .unwritten(error as NSError)
        }
        try ending.requireWriting()
    }

    // --- [ENDING]

    func close(after drawn: Result<Void, RenderingError>) {
        switch drawn {
        case .success where !ending.isResolved: pictures.finish()
        case .success: ()
        case .failure(let error): ending.resolve(with: .failure(error))
        }
    }

    func watch() async {
        switch await ending.outcome() {
        case .success?: ()
        case .failure?, nil:
            ending.resolve(with: .failure(.cancelled))
            let active = finishing ? nil : writer
            active?.cancelWriting()
            await sound?.samples.cancel()
        }
    }

    func finish(at end: CMTime) async throws(RenderingError) {
        try ending.requireWriting()
        finishing = true
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        try ending.requireWriting()
        try RenderingError.require(writer.status == .completed, .unwritten(writer.error as NSError?))
        switch try format.range.isMeasured ? format.range.content(by: levels) : nil {
        case let content?: try await describe(content)
        case nil: ()
        }
        try ending.requireWriting()
    }

    private func describe(_ content: Data) async throws(RenderingError) {
        let (url, type) = (writer.outputURL, writer.outputFileType)
        let isKept = try await RenderingError.bridging(as: RenderingError.unwritten) {
            let movie = try AVMutableMovie(url: url, options: nil, error: ())
            try RenderingError.require(movie.is(compatibleWithFileType: type), .unwritten(nil))
            try await movie.loadTracks(withMediaType: .video).async.forEach { track async throws(any Error) in
                try await track.load(.formatDescriptions).forEach { description throws(any Error) in
                    var stated = description.extensions
                    (stated[.verbatimSampleDescription], stated[.verbatimISOSampleEntry]) = (nil, nil)
                    stated[.contentLightLevelInfo] = .data(content as CFData)
                    let (type, size) = (description.mediaSubType, description.dimensions)
                    track.replaceFormatDescription(description, with: try CMFormatDescription(videoCodecType: type, width: Int(size.width), height: Int(size.height), extensions: stated))
                }
            }
            try movie.writeHeader(to: url, fileType: type, options: .addMovieHeaderToDestination)
            let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)
            let kept = try await tracks.async.allSatisfy { track in
                let descriptions = try await track.load(.formatDescriptions)
                return !descriptions.isEmpty && descriptions.allSatisfy { description in description.extensions[.contentLightLevelInfo]?.propertyListRepresentation as? Data == content }
            }
            return !tracks.isEmpty && kept
        }
        try RenderingError.require(isKept, .unfit, at: "range", stating: "This file keeps no statement of its light")
    }
}

private struct CodedView: Sendable {
    let eye: ImageFrame.Eye?
    let pixels: CVReadOnlyPixelBuffer
    let levels: SIMD2<Float>?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AVAssetWriterInput.PixelBufferReceiver: PictureReceiver {
    fileprivate func append(_ views: [CodedView], at time: CMTime) async throws(any Error) {
        try await views.async.forEach { view async throws(any Error) in try await append(view.pixels, with: time) }
    }
}

extension AVAssetWriterInput.TaggedPixelBufferGroupReceiver: PictureReceiver {
    fileprivate func append(_ views: [CodedView], at time: CMTime) async throws(any Error) {
        let eyes = views.compactMap { view in
            view.eye.map { eye in CMTaggedDynamicBuffer(tags: [.videoLayerID(Int64(eye.rawValue)), .stereoView(eye == .left ? .leftEye : .rightEye)], content: view.pixels) }
        }
        try await append(eyes, with: time)
    }
}

extension ImagingQueue {
    public func export(
        to url: URL, as encoding: ClipEncoding = ClipEncoding(), over timeline: ImageTimeline, width: Int, height: Int, sounds: [ClipSound] = [], headroom: Float = 1,
        within memory: PixelBudget = .memory, pace: scheduling_pace = scheduling_pace.shared, progress: (@Sendable (Double) async -> Void)? = nil,
        draw: (ImageFrame) async throws(RenderingError) -> GPUSubmission?
    ) async throws(RenderingError) {
        try timeline.requireWritable()
        let format = try encoding.format(of: url, width: width, height: height, in: colorContract.covering(headroom: headroom))
        try await ProcessInfo.processInfo.withActivity(options: .userInitiated, reason: url.lastPathComponent) { () async throws(RenderingError) in
            try await writeFile(at: url) { file async throws(RenderingError) in
                let writer = try await ClipWriter(format, to: file, over: timeline, sounds: sounds, by: self, within: memory)
                async let watching: Void = writer.watch()
                let result = await Result { () async throws(RenderingError) in
                    async let played: Void = writer.play()
                    let drawn = await Result { () async throws(RenderingError) in
                        try await write(
                            timeline, width: width, height: height, eyes: encoding.eyes, converting: writer.bytesPerGroup, within: memory, pace: pace, progress: progress, ending: writer.ending,
                            draw: draw
                        ) { frames, remaining async throws(RenderingError) in try await writer.append(frames, within: remaining) }
                    }
                    await writer.close(after: drawn)
                    await played
                    try await writer.finish(at: timeline.shown(timeline.count))
                }
                writer.ending.resolve(with: result)
                await watching
                try writer.ending.requireWriting()
            }
        }
    }
}
