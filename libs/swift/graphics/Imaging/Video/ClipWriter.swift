internal import AVFoundation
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
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

private protocol PictureReceiver {
    var pixelBufferPool: CVMutablePixelBuffer.Pool? { get }

    func append(_ views: [CodedView], at time: CMTime) async throws(any Error)
    func finish()
}

private actor ClipWriter {
    nonisolated let ending = Deferred<Void, RenderingError>()
    private(set) var bytesPerGroup: Int
    private nonisolated let format: ClipEncoding.Format
    private let memory: PixelBudget
    private let pool: CVMutablePixelBuffer.Pool
    private let writer: AVAssetWriter
    private let pictures: any PictureReceiver
    private let sound: (samples: ClipSamples, receiver: AVAssetWriterInput.SampleBufferReceiver)?
    private var finishing = false
    private var levels: SIMD2<Float>?

    init(_ format: ClipEncoding.Format, to file: URL, over timeline: ImageTimeline, sounds: [ClipSound], within memory: PixelBudget, drawing slot: Int) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        let encoding = format.encoding
        var buffers = CVPixelBufferCreationAttributes(pixelFormatType: CVPixelFormatType(rawValue: encoding.pixelFormat), size: format.size, compatibility: .metalTexture, attachments: format.tags)
        buffers.backing = .ioSurface
        let count = Int128(encoding.eyes.count)
        let minimum = buffers.estimatedBytes * count
        try RenderingError.require(minimum <= memory.bytes - slot, .capacity(Int(clamping: Int128(slot) + minimum), limit: memory.bytes))
        let settings = try format.settings(over: timeline)
        let mix = try await ClipSound.mix(sounds, over: timeline, in: file.deletingLastPathComponent())
        try RenderingError.checkCancellation()
        let writer = try RenderingError.bridging(as: RenderingError.unwritten) { try AVAssetWriter(outputURL: file, fileType: format.file) }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        (input.mediaTimeScale, writer.movieTimeScale) = (ImageTimeline.ticksPerSecond, ImageTimeline.ticksPerSecond)
        try RenderingError.require(
            writer.canApply(outputSettings: settings, forMediaType: .video) && writer.canAdd(input), .unfit, at: "codec",
            stating: "A \(file.pathExtension) file holds no \(encoding.codec) with these settings")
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
        let (pool, sound) = try RenderingError.bridging(as: RenderingError.unwritten) {
            try writer.start()
            do {
                let pool = try RenderingError.require(pictures.pixelBufferPool, or: .unwritten(writer.error as NSError?))
                try RenderingError.checkCancellation()
                let sound = try audio.map { mix, receiver in (try mix.samples(until: timeline.shown(timeline.count)), receiver) }
                return (pool, sound)
            } catch {
                writer.cancelWriting()
                throw error
            }
        }
        writer.startSession(atSourceTime: .zero)
        self.sound = sound
        (self.format, self.memory, self.pool, self.writer, self.pictures) = (format, memory, pool, writer, pictures)
        bytesPerGroup = Int(clamping: max(minimum, pool.pixelBufferAttributes.estimatedBytes * count))
    }

    // --- [SAMPLES] ---------------------------------------------------------------------

    func append(_ frames: [ImageFrame], within remaining: Int) async throws(RenderingError) {
        let eyes = format.encoding.eyes
        let isGroup = frames.elementsEqual(eyes) { frame, eye in frame.eye == eye && frame.index == frames[0].index && frame.timeline == frames[0].timeline }
        try RenderingError.require(isGroup, .parameters)
        try ending.requireWriting()
        while let needed = try await append(frames, reserving: bytesPerGroup, within: remaining) { bytesPerGroup = needed }
    }

    private func append(_ frames: [ImageFrame], reserving estimate: Int, within remaining: Int) async throws(RenderingError) -> Int? {
        let grant = try await memory.reserve(estimate)
        var buffers = UniqueArray<CVMutablePixelBuffer>()
        let perView = Int128(estimate / frames.count)
        let total = try frames.indices.folded(from: Int128.zero) { total, index throws(RenderingError) in
            try ending.requireWriting()
            let buffer = try RenderingError.bridging(as: RenderingError.renderFailed) { try pool.makeMutablePixelBuffer() }
            let bytes = buffer.allocatedBytes
            let needed = total + bytes + Int128(frames.count - index - 1) * perView
            try RenderingError.require(needed <= remaining, .capacity(Int(clamping: needed), limit: remaining))
            buffers.append(buffer)
            return total + bytes
        }
        let extra = Int(total) - estimate
        let adjustment = extra > 0 ? memory.reserveIfAvailable(extra) : nil
        switch (extra, adjustment) {
        case (1..., nil): return Int(total)
        default: bytesPerGroup = max(estimate, Int(total))
        }
        let targets = Mutex(consume buffers)
        defer { extendLifetime((grant, adjustment)) }
        let area = CGRect(origin: .zero, size: CGSize(format.size))
        let alpha: CIRenderDestinationAlphaMode =
            switch format.encoding.alpha {
            case .premultiplied: .premultiplied
            case .straight: .unpremultiplied
            case .opaque: .none
            }
        let views = try await frames.concurrentMap { [format, ending] frame async throws(RenderingError) in
            try await ImageResources.bitmaps.run(on: .global(qos: .userInitiated)) { () throws(RenderingError) -> CodedView in
                defer { extendLifetime((grant, adjustment)) }
                try ending.requireWriting()
                let queue = frame.queue
                let context = queue.ciContext
                let picture = try queue.picture(rendered: frame.texture).image()
                let mapped = try format.encoding.highlights.map { mapping throws(RenderingError) in try queue.colorContract.mapHighlights(picture, using: mapping) } ?? picture
                let image = mapped.placed(in: area, fit: .stretched)
                var buffer = try RenderingError.require(targets.withLock { available in available.popLast() }, or: .unmet(.parameters))
                buffer.attachments.removeAll()
                buffer.attachments.update(from: format.tags)
                let levels = try RenderingError.bridging(as: RenderingError.renderFailed) {
                    try buffer.withUnsafeBuffer { pixels -> SIMD2<Float>? in
                        let destination = CIRenderDestination(pixelBuffer: pixels)
                        (destination.isFlipped, destination.alphaMode, destination.isDithered) = (true, alpha, !format.encoding.codec.isDeep)
                        _ = try context.startTask(toRender: image, from: area, to: destination, at: .zero).waitUntilCompleted()
                        try ending.requireWriting()
                        switch format.range {
                        case let range where range.isMeasured:
                            context.calculateHDRStats(for: pixels)
                            let measured = CIImage(cvPixelBuffer: pixels)
                            let light = SIMD2(measured.contentHeadroom, measured.contentAverageLightLevel)
                            try RenderingError.require(light.x >= 1 && light.x.isFinite && light.y >= 0 && light.y.isFinite, .renderFailed(nil))
                            return light * referenceWhite
                        default: return nil
                        }
                    }
                }
                return CodedView(pixels: CVReadOnlyPixelBuffer(buffer), levels: levels)
            }
        }
        try ending.requireWriting()
        try await answering { try await pictures.append(views, at: frames[0].timeline.shown(frames[0].index)) }
        levels = views.lazy.compactMap(\.levels).reduce(levels) { brightest, levels in pointwiseMax(brightest ?? levels, levels) }
        return nil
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

    // --- [ENDING] ----------------------------------------------------------------------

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
            try ending.requireWriting()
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
    let pixels: CVReadOnlyPixelBuffer
    let levels: SIMD2<Float>?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AVAssetWriterInput.PixelBufferReceiver: PictureReceiver {
    fileprivate func append(_ views: [CodedView], at time: CMTime) async throws(any Error) { try await append(views[0].pixels, with: time) }
}

extension AVAssetWriterInput.TaggedPixelBufferGroupReceiver: PictureReceiver {
    fileprivate func append(_ views: [CodedView], at time: CMTime) async throws(any Error) {
        let eyes = zip(ImageFrame.Eye.allCases, views).map { eye, view in
            CMTaggedDynamicBuffer(tags: [.videoLayerID(Int64(eye.rawValue)), .stereoView(eye == .left ? .leftEye : .rightEye)], content: view.pixels)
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
        let slot = try memory.admit(width: width, height: height, bytesPerPixel: colorContract.workingLayout.bytesPerPixel * encoding.eyes.count)
        try await ProcessInfo.processInfo.withActivity(options: .userInitiated, reason: url.lastPathComponent) { () async throws(RenderingError) in
            try await writeFile(at: url) { file async throws(RenderingError) in
                let writer = try await ClipWriter(format, to: file, over: timeline, sounds: sounds, within: memory, drawing: slot)
                async let watching: Void = writer.watch()
                let result = await Result { () async throws(RenderingError) in
                    async let played: Void = writer.play()
                    let drawn = await Result { () async throws(RenderingError) in
                        try await write(
                            timeline, width: width, height: height, eyes: encoding.eyes, converting: await writer.bytesPerGroup, within: memory, pace: pace, progress: progress, ending: writer.ending,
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
