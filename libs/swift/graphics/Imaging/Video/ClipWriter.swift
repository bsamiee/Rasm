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

private actor ClipWriter {
    private enum Pictures {
        case single(AVAssetWriterInput.PixelBufferReceiver)
        case eyes(AVAssetWriterInput.TaggedPixelBufferGroupReceiver)

        var pool: CVMutablePixelBuffer.Pool? {
            switch self {
            case .single(let receiver): receiver.pixelBufferPool
            case .eyes(let receiver): receiver.pixelBufferPool
            }
        }

        func finish() {
            switch self {
            case .single(let receiver): receiver.finish()
            case .eyes(let receiver): receiver.finish()
            }
        }
    }

    private struct Track {
        let reader: AVAssetReader
        let samples: AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>
        let receiver: AVAssetWriterInput.SampleBufferReceiver
    }

    nonisolated let pool: CVMutablePixelBuffer.Pool
    private let light: ClipEncoding.Light
    private let writer: AVAssetWriter
    private let pictures: Pictures
    private let track: Track?
    private var levels: ClipEncoding.Levels?
    private var failure: RenderingError?

    init(
        _ encoding: ClipEncoding, as container: AVFileType, to file: URL, laid layout: ClipEncoding.Layout, over timeline: ImageTimeline, sounds: [ClipSound]
    ) async throws(RenderingError) {
        let settings = try encoding.pictureSettings(of: layout, over: timeline)
        let mix = try await ClipSound.mix(sounds, over: timeline, in: file.deletingLastPathComponent())
        let heard = mix.map { mix in encoding.sound.settings(mix.format) }
        let played: (reader: AVAssetReader, output: AVAssetReaderAudioMixOutput)? =
            switch mix {
            case let mix?: try await mix.reader(until: timeline.shown(timeline.count))
            case nil: nil
            }
        let writer = try RenderingError.bridging(as: RenderingError.unwritten) { try AVAssetWriter(outputURL: file, fileType: container) }
        try Self.require(writer.canApply(outputSettings: settings, forMediaType: .video), "codec", "A \(file.pathExtension) file holds no \(encoding.codec) with these settings")
        try Self.require(heard.map { heard in writer.canApply(outputSettings: heard, forMediaType: .audio) } ?? true, "sound", "A \(file.pathExtension) file holds no sound with these settings")
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        (input.mediaTimeScale, writer.movieTimeScale) = (ImageTimeline.ticksPerSecond, ImageTimeline.ticksPerSecond)
        let pictures: Pictures =
            encoding.stereo == nil
            ? .single(writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: layout.buffers))
            : .eyes(writer.inputTaggedPixelBufferGroupReceiver(for: input, pixelBufferAttributes: layout.buffers))
        track = try RenderingError.bridging(as: RenderingError.unwritten) {
            let track = played.map { reader, output in
                Track(reader: reader, samples: reader.outputProvider(for: output), receiver: writer.inputReceiver(for: AVAssetWriterInput(mediaType: .audio, outputSettings: heard)))
            }
            try track?.reader.start()
            try writer.start()
            return track
        }
        writer.startSession(atSourceTime: .zero)
        switch pictures.pool {
        case let pool?: self.pool = pool
        case nil: throw .unwritten(writer.error as NSError?)
        }
        (self.writer, self.pictures, light) = (writer, pictures, layout.light)
    }

    private static func require(_ holds: Bool, _ control: String, _ text: @autoclosure () -> String) throws(RenderingError) {
        switch holds {
        case true: ()
        case false: throw .refused(RenderingError.Refusal(.unfit, at: control, stating: text()))
        }
    }

    // --- [SAMPLES]

    func append(_ shown: [(pixels: CVReadOnlyPixelBuffer, levels: ClipEncoding.Levels?)], at time: CMTime) async throws(RenderingError) {
        let buffers = shown.map(\.pixels)
        levels = shown.compactMap(\.levels).reduce(levels) { brightest, levels in levels.joined(with: brightest) }
        try await answering {
            switch pictures {
            case .single(let receiver): try await buffers.async.forEach { buffer async throws(any Error) in try await receiver.append(buffer, with: time) }
            case .eyes(let receiver):
                let views = zip(ImageFrame.Eye.allCases, buffers).map { eye, buffer in
                    CMTaggedDynamicBuffer(tags: [.videoLayerID(Int64(eye.rawValue)), .stereoView(eye == .left ? .leftEye : .rightEye)], content: buffer)
                }
                try await receiver.append(views, with: time)
            }
        }
    }

    func play() async {
        let played = await Result { () async throws(RenderingError) in
            try await answering {
                while let sample = try await track?.samples.next() { try await track?.receiver.append(sample) }
                track?.receiver.finish()
            }
        }
        switch played {
        case .success: ()
        case .failure(let error): stop(for: error)
        }
    }

    private func answering(_ body: () async throws(any Error) -> Void) async throws(RenderingError) {
        do { try await body() } catch { throw Task.isCancelled ? .cancelled : failure ?? error as? RenderingError ?? .unwritten(error as NSError) }
    }

    // --- [ENDING]

    func closePictures() { pictures.finish() }

    func stop(for reason: RenderingError) {
        failure = failure ?? reason
        track?.reader.cancelReading()
        writer.cancelWriting()
    }

    func finish(at end: CMTime) async throws(RenderingError) {
        switch failure {
        case let failure?: throw failure
        case nil: ()
        }
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        switch writer.status {
        case .completed: try await describeLight()
        default: throw .unwritten(writer.error as NSError?)
        }
    }

    private func describeLight() async throws(RenderingError) {
        let measured = light.isMeasured ? light.described(by: levels) : [:]
        try await RenderingError.bridging(as: RenderingError.unwritten) {
            switch measured.isEmpty {
            case true: ()
            case false:
                let movie = try AVMutableMovie(url: writer.outputURL, options: nil, error: ())
                try await movie.loadTracks(withMediaType: .video).async.forEach { track async throws(any Error) in
                    try await track.load(.formatDescriptions).forEach { description throws(any Error) in track.replaceFormatDescription(description, with: try description.stating(measured)) }
                }
                try movie.writeHeader(to: writer.outputURL, fileType: writer.outputFileType, options: .addMovieHeaderToDestination)
            }
        }
    }
}

extension CMFormatDescription {
    fileprivate func stating(_ facts: [Extensions.Key: Data]) throws(any Swift.Error) -> CMFormatDescription {
        var stated = extensions
        [.verbatimSampleDescription, .verbatimISOSampleEntry].forEach { (key: Extensions.Key) in stated[key] = nil }
        facts.forEach { key, value in stated[key] = .data(value as CFData) }
        return try CMFormatDescription(videoCodecType: mediaSubType, width: Int(dimensions.width), height: Int(dimensions.height), extensions: stated)
    }
}

private struct Lane: Sendable {
    let index: Int
    let textures: [any MTLTexture]
    var submissions: [GPUSubmission] = []
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImagingQueue {
    public func export(
        to url: URL, as encoding: ClipEncoding = ClipEncoding(), over timeline: ImageTimeline, width: Int, height: Int, sounds: [ClipSound] = [], headroom: Float = 1,
        within memory: PixelBudget = .memory, pace: scheduling_pace = scheduling_pace_shared, progress: (@Sendable (Double) async -> Void)? = nil, draw: (ImageFrame) async throws(RenderingError) -> GPUSubmission?
    ) async throws(RenderingError) {
        try timeline.requireFrames()
        let container = try encoding.container(of: url)
        let layout = try encoding.layout(width: width, height: height, in: colorContract.covering(headroom: headroom))
        let eyes: [ImageFrame.Eye?] = encoding.stereo == nil ? [nil] : ImageFrame.Eye.allCases
        let bytes = MemoryLayout<SIMD4<Float16>>.stride * eyes.count
        try memory.admit(width: width, height: height, bytesPerPixel: bytes)
        let depth = min(timeline.count, ring.depth.rawValue, memory.bytes / (width * height * bytes))
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: url.lastPathComponent)
        defer { ProcessInfo.processInfo.endActivity(activity) }
        _ = try await deliver(to: url.deletingLastPathComponent()) { staging async throws(RenderingError) in
            let file = staging.appending(component: url.lastPathComponent)
            let textures = try (0..<depth).map { _ throws(RenderingError) in try eyes.map { _ throws(RenderingError) in try makeTexture(width: width, height: height) } }
            let writer = try await ClipWriter(encoding, as: container, to: file, laid: layout, over: timeline, sounds: sounds)
            async let played: Void = writer.play()
            let written = await Result { () async throws(RenderingError) in
                try await write(timeline, into: textures, to: writer, laid: layout, progress: progress) { lane async throws(RenderingError) in
                    var lane = lane
                    try await zip(eyes, lane.textures).async.forEach { eye, texture async throws(RenderingError) in
                        let submission = try await draw(ImageFrame(queue: self, timeline: timeline, index: lane.index, eye: eye, texture: texture, pace: pace))
                        lane.submissions.append(contentsOf: [submission].compacted())
                    }
                    return lane
                }
            }
            switch written {
            case .success: ()
            case .failure(let error): await writer.stop(for: error)
            }
            await played
            try written.get()
            try await writer.finish(at: timeline.shown(timeline.count))
            return [url.lastPathComponent]
        }
    }

    private func write(
        _ timeline: ImageTimeline, into textures: [[any MTLTexture]], to writer: ClipWriter, laid layout: ClipEncoding.Layout, progress: (@Sendable (Double) async -> Void)?,
        draw: (Lane) async throws(RenderingError) -> Lane
    ) async throws(RenderingError) {
        let (free, lend) = AsyncStream<Lane>.makeStream()
        let (drawn, hand) = AsyncStream<Lane>.makeStream()
        textures.enumerated().forEach { index, textures in lend.yield(Lane(index: index, textures: textures)) }
        async let written = Result { () async throws(RenderingError) in
            defer { lend.finish() }
            try await drawn.forEach { lane async throws(RenderingError) in
                try await lane.submissions.async.forEach { submission async throws(RenderingError) in _ = try await submission.completion() }
                let buffers = try await lane.textures.indices.concurrentMap { [self] index async throws(RenderingError) in try await pixels(of: lane.textures[index], as: layout, from: writer.pool) }
                try await writer.append(buffers, at: timeline.shown(lane.index))
                lend.yield(Lane(index: lane.index + textures.count, textures: lane.textures))
                await progress?(Double(lane.index + 1) / Double(timeline.count))
            }
            await writer.closePictures()
        }
        try await free.prefix(timeline.count).forEach { lane async throws(RenderingError) in
            try RenderingError.checkCancellation()
            hand.yield(try await draw(lane))
        }
        hand.finish()
        try await written.get()
        try RenderingError.checkCancellation()
    }

    private func pixels(
        of texture: any MTLTexture, as layout: ClipEncoding.Layout, from pool: CVMutablePixelBuffer.Pool
    ) async throws(RenderingError) -> (pixels: CVReadOnlyPixelBuffer, levels: ClipEncoding.Levels?) {
        let picture = try picture(rendered: texture).image()
        let mapped = try layout.highlights.map { mapping throws(RenderingError) in try colorContract.mapHighlights(picture, using: mapping) } ?? picture
        let image = try mapped.fitted(longestSide: layout.longestSide).image
        let alpha: CIRenderDestinationAlphaMode =
            switch layout.alpha {
            case .premultiplied: .premultiplied
            case .straight: .unpremultiplied
            case .opaque: .none
            }
        return try await ImagingContextCache.renders.run(on: .global(qos: .userInitiated)) { [ciContext] () throws(RenderingError) -> (pixels: CVReadOnlyPixelBuffer, levels: ClipEncoding.Levels?) in
            try RenderingError.bridging(as: RenderingError.renderFailed) {
                var buffer = try pool.makeMutablePixelBuffer()
                buffer.attachments.update(from: layout.tags)
                let levels = try buffer.withUnsafeBuffer { pixels -> ClipEncoding.Levels? in
                    let destination = CIRenderDestination(pixelBuffer: pixels)
                    (destination.isFlipped, destination.colorSpace, destination.alphaMode, destination.isDithered) = (true, layout.space, alpha, layout.isDithered)
                    let bounds = CGRect(x: 0, y: 0, width: layout.width, height: layout.height)
                    _ = try ciContext.startTask(toRender: image, from: bounds, to: destination, at: .zero).waitUntilCompleted()
                    return layout.light.isMeasured ? ciContext.calculateHDRStats(for: CIImage(cvPixelBuffer: pixels)).map(ClipEncoding.Levels.init(of:)) : nil
                }
                return (CVReadOnlyPixelBuffer(buffer), levels)
            }
        }
    }
}
