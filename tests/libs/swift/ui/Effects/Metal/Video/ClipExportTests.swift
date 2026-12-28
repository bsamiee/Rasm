internal import AVFoundation
internal import CoreGraphics
internal import CoreImage
internal import CoreMedia
internal import CoreVideo
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [FIXTURES] ------------------------------------------------------------------------

private let (width, height) = (1024, 64)

private func gray(_ level: Double, alpha: Double = 1) throws -> CIImage {
    let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
    let color = try #require(CIColor(red: level, green: level, blue: level, alpha: alpha, colorSpace: space))
    return CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
}

private struct Written {
    let times: [CMTime]
    let duration: CMTime
    let codes: [Raster<Int>]
    let tags: [String]
    let levels: Data?

    init(_ url: URL) async throws {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let description = try #require(try await track.load(.formatDescriptions).first)
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, AVVideoAllowWideColorKey: true]
        let samples = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: settings))
        try reader.start()
        var (times, codes): ([CMTime], [Raster<Int>]) = ([], [])
        while let sample = try await samples.next() {
            switch sample.content {
            case .pixelBuffer(let image):
                times.append(sample.presentationTimeStamp)
                codes.append(try image.withUnsafeBuffer(Self.luma))
            default: ()
            }
        }
        func tag(_ key: CMFormatDescription.Extensions.Key) -> Any? { description.extensions[key]?.propertyListRepresentation }
        (self.times, self.codes, duration) = (times, codes, try await track.load(.timeRange).duration)
        tags = [.colorPrimaries, .transferFunction, .yCbCrMatrix].compactMap { key in tag(key) as? String }
        levels = tag(.contentLightLevelInfo) as? Data
    }

    private static func luma(_ image: CVPixelBuffer) throws -> Raster<Int> {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let rows = try #require(unsafe CVPixelBufferGetBaseAddressOfPlane(image, 0))
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        return Raster(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image)) { x, y in Int(unsafe rows.load(fromByteOffset: y * stride + 2 * x, as: UInt16.self)) >> 6 }
    }
}

private func tone(in folder: URL, seconds: Double) throws -> (url: URL, samples: [Float]) {
    let url = folder.appending(path: "tone.wav")
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
    let samples = (0..<Int(48_000 * seconds)).map { index in 0.5 * sin(2 * .pi * 440 * Float(index) / 48_000) * Float(index) / Float(48_000 * seconds) }
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
    buffer.frameLength = buffer.frameCapacity
    let channel = try #require(unsafe buffer.floatChannelData?[0])
    samples.indices.forEach { index in unsafe channel[index] = samples[index] }
    try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    return (url, samples)
}

private func heard(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
    try file.read(into: buffer)
    let channel = try #require(unsafe buffer.floatChannelData?[0])
    return (0..<Int(buffer.frameLength)).map { index in unsafe channel[index] }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .temporaryFolder) struct ClipExportTests {
    // --- [FRAMES]

    @Test(arguments: [(.h264, "mp4"), (.hevc10, "mp4"), (.hevc422, "mov"), (.proRes422HQ, "mov"), (.proRes4444, "mov")] as [(ClipEncoding.Codec, String)])
    func aFileHoldsEachFrameOnceAtItsOwnTime(codec: ClipEncoding.Codec, type: String) async throws {
        let queue = try ImagingQueue(device: GPU.current.device)
        let url = try TemporaryFolder.current.url.appending(path: "clip.\(type)")
        let (drawn, done) = (Mutex<[Duration]>([]), Mutex<[Double]>([]))
        try await queue.export(
            to: url, as: ClipEncoding(codec: codec), over: .range(.seconds(2)..<(.seconds(2.3)), framesPerSecond: 29.97), width: width, height: height,
            progress: { share in done.withLock { shares in shares.append(share) } }
        ) { frame async throws(RenderingError) in
            drawn.withLock { times in times.append(frame.time) }
            let bottom = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: width, height: height / 2))
            let level = CGFloat(frame.index + 1) / 10
            let picture = CIImage(color: CIColor(red: level, green: level, blue: level)).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
            return try await frame.draw(bottom.composited(over: picture))
        }
        let written = try await Written(url)
        expectNoDifference(written.times, (0..<9).map { index in CMTime(value: 1_001 * index, timescale: 30_000) })
        expectNoDifference(written.duration, CMTime(value: 9_009, timescale: 30_000))
        expectNoDifference(drawn.withLock(\.count), 9)
        expectNoDifference(drawn.withLock(\.first), .seconds(2))
        expectNoDifference(done.withLock(\.last), 1)
        let tops = written.codes.map { codes in codes[width / 2, height / 4] }
        expectNoDifference(tops, Set(tops).sorted())
        #expect(written.codes.allSatisfy { codes in codes[width / 2, 3 * height / 4] < 72 })
    }

    @Test func aLoopIsDrawnFromItsSecondPassAndClosesWithoutARepeatedFrame() {
        let loop = ImageTimeline.loop(.seconds(1), framesPerSecond: 24)
        expectNoDifference(loop.count, 24)
        expectNoDifference([loop.time(of: 0), loop.time(of: 12), loop.time(of: 24)], [.seconds(1), .seconds(1.5), .seconds(2)])
    }

    // --- [COLOR]

    @Test(
        arguments: [
            (.sdr, 940, ["ITU_R_709_2", "ITU_R_709_2", "ITU_R_709_2"], nil), (.displayP3, 940, ["P3_D65", "ITU_R_709_2", "ITU_R_709_2"], nil),
            (.hdr10(peak: 1_000, average: 400), 573, ["ITU_R_2020", "SMPTE_ST_2084_PQ", "ITU_R_2020"], [3, 232, 1, 144]),
            (.hlg(peak: 1_000, average: 400), 721, ["ITU_R_2020", "ITU_R_2100_HLG", "ITU_R_2020"], [3, 232, 1, 144])
        ] as [(ClipEncoding.Range, Int, [String], [UInt8]?)]) func whiteHasTheCodeItsStandardGivesAndTheFileSaysWhich(range: ClipEncoding.Range, code: Int, tags: [String], levels: [UInt8]?) async throws
    {
        let queue = try ImagingQueue(device: GPU.current.device, colorContract: PixelContract(dynamicRange: .edr(headroom: 4)))
        let url = try TemporaryFolder.current.url.appending(path: "white.mov")
        let white = try gray(1)
        try await queue.export(to: url, as: ClipEncoding(range: range, highlights: .clip(peakHeadroom: 1)), over: .still(), width: width, height: height) { frame async throws(RenderingError) in
            try await frame.draw(white)
        }
        let written = try await Written(url)
        let white10 = try #require(written.codes.first)[width / 2, height / 2]
        #expect(abs(white10 - code) <= 4, "White is stored as \(white10)")
        expectNoDifference(written.tags, tags)
        expectNoDifference(written.levels.map(Array.init), levels)
    }

    @Test(arguments: [.hevc10, .proRes422HQ] as [ClipEncoding.Codec]) func aRampKeepsMoreThanTheStepsOfEightBits(codec: ClipEncoding.Codec) async throws {
        let queue = try ImagingQueue(device: GPU.current.device)
        let url = try TemporaryFolder.current.url.appending(path: "ramp.mov")
        let ramp = try queue.device.texture(.rgba16, width, height) { x, _ in SIMD4(Float16(x) / Float16(width - 1), Float16(x) / Float16(width - 1), Float16(x) / Float16(width - 1), 1) }
        let picture = try queue.picture(rendered: ramp)
        try await queue.export(to: url, as: ClipEncoding(codec: codec, quality: 1), over: .still(), width: width, height: height) { frame async throws(RenderingError) in try await frame.draw(picture) }
        let codes = try #require(try await Written(url).codes.first)
        #expect(Set((0..<width).map { x in codes[x, height / 2] }).count > 320)
    }

    @Test(arguments: [.hevc, .proRes4444] as [ClipEncoding.Codec]) func whatIsClearInAFrameIsClearInTheFile(codec: ClipEncoding.Codec) async throws {
        let queue = try ImagingQueue(device: GPU.current.device)
        let url = try TemporaryFolder.current.url.appending(path: "clear.mov")
        let glass = try gray(0.5, alpha: 0.5)
        try await queue.export(to: url, as: ClipEncoding(codec: codec, alpha: .premultiplied), over: .still(), width: width, height: height) { frame async throws(RenderingError) in
            try await frame.draw(glass)
        }
        let shown = try await AVAssetImageGenerator(asset: AVURLAsset(url: url)).image(at: .zero).image
        let alpha = try Raster(shown)[width / 2, height / 2].w
        #expect(abs(Int(alpha) - 128) <= 2)
    }

    // --- [SOUND]

    @Test func aFileHoldsTheSoundOfTheRangeItShows() async throws {
        let queue = try ImagingQueue(device: GPU.current.device)
        let folder = try TemporaryFolder.current.url
        let (source, samples) = try tone(in: folder, seconds: 1)
        let url = folder.appending(path: "sound.mov")
        let black = try gray(0)
        try await queue.export(
            to: url, as: ClipEncoding(sound: .lossless), over: .range(.seconds(0.25)..<(.seconds(0.75)), framesPerSecond: 24), width: width, height: height, sounds: [ClipSound(source)]
        ) { frame async throws(RenderingError) in try await frame.draw(black) }
        let written = try heard(url)
        expectNoDifference(written.count, 24_000)
        let farthest = zip(written, samples[12_000...]).map { written, given in abs(written - given) }.max()
        #expect(try #require(farthest) < 1e-4)
    }

    // --- [CLIPS]

    @Test func anEffectReadsTheExactFrameOfAClipAtEachTime() async throws {
        let queue = try ImagingQueue(device: GPU.current.device)
        let folder = try TemporaryFolder.current.url
        let (first, second) = (folder.appending(path: "first.mov"), folder.appending(path: "second.mov"))
        let timeline = ImageTimeline.range(.zero..<(.seconds(0.5)), framesPerSecond: 24)
        let levels = try (0..<timeline.count).map { index in try gray(Double(index + 1) / 16) }
        try await queue.export(to: first, as: ClipEncoding(codec: .proRes4444), over: timeline, width: width, height: height) { frame async throws(RenderingError) in
            try await frame.draw(levels[frame.index])
        }
        let clip = try await ClipDecoder(first, using: queue)
        expectNoDifference([clip.width, clip.height, clip.timeline.count], [width, height, timeline.count])
        let before = try await clip.exactFrame(at: .seconds(-1.0 / 48))
        #expect(abs(before.time / .seconds(1) + 1.0 / 24) < 1e-3, "The frame before a looping clip is its last")
        let source = ClipSource(clip)
        let session = ComputeEffectSession(ring: queue.ring)
        let shown = FieldPreview(Following(source.reading(.picture)))
        try await queue.export(to: second, as: ClipEncoding(codec: .proRes4444), over: clip.timeline, width: width, height: height) { frame async throws(RenderingError) in
            try await session.draw(shown, into: frame)
        }
        let read = try await Written(second).codes.map { codes in codes[width / 2, height / 2] }
        expectNoDifference(read.count, timeline.count)
        expectNoDifference(read, Set(read).sorted())
    }

    @Test func aTimelineBecomesAListOfPicturesOrOneStill() async throws {
        let queue = try ImagingQueue(device: GPU.current.device)
        let folder = try TemporaryFolder.current.url
        let levels = try [gray(0), gray(1), gray(0)]
        let draw = { (frame: ImageFrame) async throws(RenderingError) -> GPUSubmission? in try await frame.draw(levels[frame.index]) }
        let list = try await queue.export(to: folder.appending(path: "wave.png"), as: ImageEncoding(), over: .range(.zero..<(.seconds(3)), framesPerSecond: 1), width: width, height: height, draw: draw)
        expectNoDifference(list.map(\.lastPathComponent), ["wave-0001.png", "wave-0002.png", "wave-0003.png"])
        let reds = try list.map { url in try Raster(#require(CIImage(contentsOf: url)?.cgImage))[width / 2, height / 2].x }
        expectNoDifference(reds, [0, 255, 0])
        let still = try await queue.image(width: width, height: height) { frame async throws(RenderingError) in try await frame.draw(levels[1]) }
        expectNoDifference(try Raster(still)[0, 0], SIMD4(repeating: 255))
    }

    // --- [REFUSALS]

    @Test(
        arguments: [
            (ClipEncoding(codec: .h264, range: .hdr10()), "range", "clip.mov"), (ClipEncoding(codec: .hevc10, alpha: .straight), "alpha", "clip.mov"),
            (ClipEncoding(codec: .proRes422, usesFullLevels: true), "usesFullLevels", "clip.mov"), (ClipEncoding(codec: .proRes422), "codec", "clip.mp4"),
            (ClipEncoding(codec: .proRes422, bitsPerSecond: 1_000_000), "codec", "clip.mov"), (ClipEncoding(), "type", "clip.png")
        ] as [(ClipEncoding, String, String)]) func whatAFileCannotHoldIsRefusedByNameBeforeAFrameIsDrawn(encoding: ClipEncoding, control: String, name: String) async throws
    {
        let queue = try ImagingQueue(device: GPU.current.device)
        let folder = try TemporaryFolder.current.url
        let drawn = Mutex(0)
        let error = await #expect(throws: RenderingError.self) {
            try await queue.export(to: folder.appending(path: name), as: encoding, over: .still(), width: width, height: height) { _ in
                drawn.withLock { count in count += 1 }
                return nil
            }
        }
        expectNoDifference(error?.refusal?.place, control)
        expectNoDifference(drawn.withLock(\.self), 0)
        expectNoDifference(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).map(\.lastPathComponent), [])
    }

    @Test(arguments: [false, true]) func anExportThatEndsEarlyLeavesTheFileThatStoodThere(isCancelled: Bool) async throws {
        let queue = try ImagingQueue(device: GPU.current.device)
        let folder = try TemporaryFolder.current.url
        let url = folder.appending(path: "clip.mov")
        try Data("kept".utf8).write(to: url)
        let black = try gray(0)
        let export = Task {
            try await queue.export(to: url, over: .range(.zero..<(.seconds(1))), width: width, height: height) { frame async throws(RenderingError) in
                switch (frame.index, isCancelled) {
                case (3, true): unsafe withUnsafeCurrentTask { task in unsafe task?.cancel() }
                case (3, false): throw .unmet(.requiredInput)
                default: ()
                }
                return try await frame.draw(black)
            }
        }
        await #expect(throws: isCancelled ? RenderingError.cancelled : .unmet(.requiredInput)) { try await export.value }
        expectNoDifference(try Data(contentsOf: url), Data("kept".utf8))
        expectNoDifference(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).map(\.lastPathComponent), ["clip.mov"])
    }
}
