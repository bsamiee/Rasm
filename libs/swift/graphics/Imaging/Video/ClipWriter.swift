internal import AVFoundation
internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
@unsafe @preconcurrency internal import CoreImage
internal import CoreMedia
@unsafe @preconcurrency internal import CoreVideo
internal import Dispatch
public import Foundation
@unsafe @preconcurrency internal import Metal
public import Rendering
public import SchedulingLayout
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

private protocol PictureReceiver {
    var pixelBufferPool: CVMutablePixelBuffer.Pool? { get }

    func append(_ views: [CVReadOnlyPixelBuffer], at time: CMTime) async throws(any Error)
    func finish()
}

extension AVAssetWriterInput.PixelBufferReceiver: PictureReceiver {
    fileprivate func append(_ views: [CVReadOnlyPixelBuffer], at time: CMTime) async throws(any Error) { try await append(views[0], with: time) }
}

extension AVAssetWriterInput.TaggedPixelBufferGroupReceiver: PictureReceiver {
    fileprivate func append(_ views: [CVReadOnlyPixelBuffer], at time: CMTime) async throws(any Error) {
        let eyes = zip(ImageFrame.Eye.allCases, views).map { eye, view in
            CMTaggedDynamicBuffer(tags: [.videoLayerID(Int64(eye.rawValue)), .stereoView(eye == .left ? .leftEye : .rightEye)], content: view)
        }
        try await append(eyes, with: time)
    }
}

private actor ClipWriter {
    private nonisolated let format: ClipEncoding.Format
    private nonisolated let queue: ImagingQueue
    private nonisolated let pool: CVMutablePixelBuffer.Pool
    private let writer: AVAssetWriter
    private let pictures: any PictureReceiver
    private let sound: (samples: ClipSamples, receiver: AVAssetWriterInput.SampleBufferReceiver)?
    private var levels: SIMD2<Float>?
    private var failure: RenderingError?

    init(_ format: ClipEncoding.Format, to file: URL, over timeline: ImageTimeline, sounds: [ClipSound], by queue: ImagingQueue) async throws(RenderingError) {
        let encoding = format.encoding
        let settings = try format.settings(over: timeline)
        let mix = try await ClipSound.mix(sounds, over: timeline, in: file.deletingLastPathComponent())
        let heard = mix.map { mix in encoding.sound.settings(mix.format) }
        let writer = try RenderingError.bridging(as: RenderingError.unwritten) { try AVAssetWriter(outputURL: file, fileType: format.file) }
        let holdsSound = heard.map { heard in writer.canApply(outputSettings: heard, forMediaType: .audio) } ?? true
        try RenderingError.require(
            writer.canApply(outputSettings: settings, forMediaType: .video), .unfit, at: "codec", stating: "A \(file.pathExtension) file holds no \(encoding.codec) with these settings")
        try RenderingError.require(holdsSound, .unfit, at: "sound", stating: "A \(file.pathExtension) file holds no sound with these settings")
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        (input.mediaTimeScale, writer.movieTimeScale) = (ImageTimeline.ticksPerSecond, ImageTimeline.ticksPerSecond)
        var buffers = CVPixelBufferCreationAttributes(pixelFormatType: CVPixelFormatType(rawValue: encoding.pixelFormat), size: format.size, compatibility: .metalTexture)
        buffers.backing = .ioSurface
        let pictures: any PictureReceiver =
            switch encoding.stereo {
            case nil: writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: buffers)
            case .some: writer.inputTaggedPixelBufferGroupReceiver(for: input, pixelBufferAttributes: buffers)
            }
        sound =
            switch try await mix?.samples(until: timeline.shown(timeline.count)) {
            case let samples?: (samples, writer.inputReceiver(for: AVAssetWriterInput(mediaType: .audio, outputSettings: heard)))
            case nil: nil
            }
        try RenderingError.bridging(as: RenderingError.unwritten) { try writer.start() }
        writer.startSession(atSourceTime: .zero)
        switch pictures.pixelBufferPool {
        case let pool?: self.pool = pool
        case nil: throw .unwritten(writer.error as NSError?)
        }
        (self.format, self.queue, self.writer, self.pictures) = (format, queue, writer, pictures)
    }

    // --- [SAMPLES]

    func append(_ frames: [ImageFrame]) async throws(RenderingError) {
        let views = try await frames.concurrentMap { [self] frame async throws(RenderingError) in try await coded(frame) }
        levels = views.compactMap(\.levels).reduce(levels) { brightest, levels in pointwiseMax(brightest ?? levels, levels) }
        try await answering { try await pictures.append(views.map(\.pixels), at: frames[0].timeline.shown(frames[0].index)) }
    }

    private nonisolated func coded(_ frame: ImageFrame) async throws(RenderingError) -> (pixels: CVReadOnlyPixelBuffer, levels: SIMD2<Float>?) {
        let picture = try queue.picture(rendered: frame.texture).image()
        let mapped = try format.encoding.highlights.map { mapping throws(RenderingError) in try queue.colorContract.mapHighlights(picture, using: mapping) } ?? picture
        let image = try mapped.fitted(longestSide: format.longestSide).image
        let alpha: CIRenderDestinationAlphaMode =
            switch format.encoding.alpha {
            case .premultiplied: .premultiplied
            case .straight: .unpremultiplied
            case .opaque: .none
            }
        return try await ImagingContextCache.renders.run(on: .global(qos: .userInitiated)) {
            [format, pool, context = queue.ciContext] () throws(RenderingError) -> (pixels: CVReadOnlyPixelBuffer, levels: SIMD2<Float>?) in
            try RenderingError.bridging(as: RenderingError.renderFailed) {
                var buffer = try pool.makeMutablePixelBuffer()
                buffer.attachments.update(from: format.tags)
                let levels = try buffer.withUnsafeBuffer { pixels -> SIMD2<Float>? in
                    let destination = CIRenderDestination(pixelBuffer: pixels)
                    (destination.isFlipped, destination.alphaMode, destination.isDithered) = (true, alpha, !format.encoding.codec.isDeep)
                    _ = try context.startTask(toRender: image, from: CGRect(origin: .zero, size: CGSize(format.size)), to: destination, at: .zero).waitUntilCompleted()
                    let measured = format.range.isMeasured ? context.calculateHDRStats(for: CIImage(cvPixelBuffer: pixels)) : nil
                    return measured.map { picture in SIMD2(picture.contentHeadroom, picture.contentAverageLightLevel) * referenceWhite }
                }
                return (CVReadOnlyPixelBuffer(buffer), levels)
            }
        }
    }

    func play() async {
        do throws(RenderingError) {
            try await answering {
                while let sample = try await sound?.samples.next() { try await sound?.receiver.append(sample) }
                sound?.receiver.finish()
            }
        } catch { stop(for: error) }
    }

    private func answering(_ body: () async throws(any Error) -> Void) async throws(RenderingError) {
        do { try await body() } catch { throw Task.isCancelled ? .cancelled : failure ?? error as? RenderingError ?? .unwritten(error as NSError) }
    }

    // --- [ENDING]

    func closePictures() { pictures.finish() }

    func stop(for reason: RenderingError) {
        failure = failure ?? reason
        sound?.samples.cancel()
        writer.cancelWriting()
    }

    func finish(at end: CMTime) async throws(RenderingError) {
        switch failure {
        case let failure?: throw failure
        case nil: ()
        }
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        switch (writer.status, levels) {
        case (.completed, nil): ()
        case (.completed, let levels?): try await describe(levels)
        default: throw .unwritten(writer.error as NSError?)
        }
    }

    private func describe(_ levels: SIMD2<Float>) async throws(RenderingError) {
        let light = format.range.described(by: levels)
        let content = light.map { light in CMFormatDescription.Extensions.Value.data(light.content as CFData) }
        let display = light?.display.map { display in CMFormatDescription.Extensions.Value.data(display as CFData) }
        try await RenderingError.bridging(as: RenderingError.unwritten) {
            let movie = try AVMutableMovie(url: writer.outputURL, options: nil, error: ())
            try await movie.loadTracks(withMediaType: .video).async.forEach { track async throws(any Error) in
                try await track.load(.formatDescriptions).forEach { description throws(any Error) in
                    var stated = description.extensions
                    (stated[.verbatimSampleDescription], stated[.verbatimISOSampleEntry]) = (nil, nil)
                    (stated[.contentLightLevelInfo], stated[.masteringDisplayColorVolume]) = (content, display)
                    let (type, size) = (description.mediaSubType, description.dimensions)
                    track.replaceFormatDescription(description, with: try CMFormatDescription(videoCodecType: type, width: Int(size.width), height: Int(size.height), extensions: stated))
                }
            }
            try movie.writeHeader(to: writer.outputURL, fileType: writer.outputFileType, options: .addMovieHeaderToDestination)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImagingQueue {
    public func export(
        to url: URL, as encoding: ClipEncoding = ClipEncoding(), over timeline: ImageTimeline, width: Int, height: Int, sounds: [ClipSound] = [], headroom: Float = 1,
        within memory: PixelBudget = .memory, pace: scheduling_pace = scheduling_pace.shared, progress: (@Sendable (Double) async -> Void)? = nil,
        draw: (ImageFrame) async throws(RenderingError) -> GPUSubmission?
    ) async throws(RenderingError) {
        try timeline.requireFrames()
        let format = try encoding.format(of: url, width: width, height: height, in: colorContract.covering(headroom: headroom))
        let eyes: [ImageFrame.Eye?] = encoding.stereo == nil ? [nil] : ImageFrame.Eye.allCases
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: url.lastPathComponent)
        defer { ProcessInfo.processInfo.endActivity(activity) }
        try await writeFile(at: url) { file async throws(RenderingError) in
            let writer = try await ClipWriter(format, to: file, over: timeline, sounds: sounds, by: self)
            async let played: Void = writer.play()
            do throws(RenderingError) {
                try await write(timeline, width: width, height: height, eyes: eyes, within: memory, pace: pace, progress: progress, draw: draw) { frames async throws(RenderingError) in
                    try await writer.append(frames)
                }
                await writer.closePictures()
            } catch { await writer.stop(for: error) }
            await played
            try await writer.finish(at: timeline.shown(timeline.count))
        }
    }
}
