internal import CoreGraphics
internal import CoreImage
internal import CoreVideo
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private final class CountedPicture: NSObject, Sendable {
    let reads = Atomic(0)

    override func provideImageData(_ data: UnsafeMutableRawPointer, bytesPerRow: Int, origin _: Int, _: Int, size _: Int, _ height: Int, userInfo _: Any?) {
        reads.add(1, ordering: .relaxed)
        unsafe data.initializeMemory(as: UInt8.self, repeating: .max, count: bytesPerRow * height)
    }
}

private func frame(_ format: OSType) throws -> sending CVPixelBuffer {
    var frame: CVPixelBuffer?
    let attributes: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
    let status = unsafe CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, format, attributes as CFDictionary, &frame)
    expectNoDifference(status, kCVReturnSuccess)
    return try #require(frame)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ImagingQueueTests {
    private static let frames: [(OSType, [MTLPixelFormat], [Int])] = [
        (kCVPixelFormatType_32BGRA, [.bgra8Unorm], [16]), (kCVPixelFormatType_64RGBAHalf, [.rgba16Float], [16]), (kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [.r8Unorm, .rg8Unorm], [16, 8])
    ]

    // --- [ORDER]

    @Test func aPassReadsWhatCoreImageDrewBeforeIt() async throws {
        let queue = try ImagingQueue(device: GPU.current.device, depth: .double)
        let (drawn, copied) = try (queue.makeTexture(width: 1, height: 2), queue.makeTexture(width: 1, height: 2, storageMode: .shared))
        let black = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 2))
        try await queue.render(CIImage(color: .white).cropped(to: CGRect(x: 0, y: 1, width: 1, height: 1)).composited(over: black), to: drawn)
        _ = try await queue.ring.submit { graph throws(RenderingError) in try graph.encode(.copy(from: drawn, to: copied)) }.completion()
        expectNoDifference(try copied.raster(.rgba16).values.map { pixel in pixel.x > 0.5 }, [true, false])
    }

    @Test func coreImageReadsWhatAPassWroteBeforeIt() async throws {
        let device = try GPU.current.device
        let queue = try ImagingQueue(device: device, depth: .double)
        let (uploaded, drawn) = try (device.output(.rgba8, 1, 1), queue.makeTexture(width: 1, height: 1, storageMode: .shared))
        let pixels = [SIMD4<UInt8>(51, 102, 204, 255)]
        let upload = try Pass.upload(pixels.span.bytes, bytesPerRow: MemoryLayout<SIMD4<UInt8>>.stride, to: uploaded)
        let submission = try await queue.ring.submit { graph throws(RenderingError) in try graph.encode(upload) }
        let working = try queue.colorContract.colorSpace(for: .working)
        let space = try #require(working)
        let picture = try #require(CIImage(mtlTexture: uploaded, options: [.colorSpace: space]))
        try await queue.render(picture, to: drawn, waitingFor: submission)
        let expected = SIMD4<Float16>(0.2, 0.4, 0.8, 1)
        expectNoDifference(try drawn.raster(.rgba16)[0, 0].snapped(to: expected, within: 0.01), expected)
    }

    @Test func aPictureComesBackFromAProgramWithItsPlacesAndColors() async throws {
        let picture = Raster<SIMD4<UInt8>>(width: 5, height: 3) { x, y in SIMD4(UInt8(50 * x), UInt8(100 * y), 60, 255) }
        let renderer = try Renderer(device: GPU.current.device)
        let edited = try await renderer.edited(RasterRevision(picture.image())) { source, queue throws(RenderingError) in
            let output = try queue.makeTexture(width: source.texture.width, height: source.texture.height)
            return (ImageTexture(output, colorSpace: source.colorSpace, orientation: source.orientation, alpha: source.alpha), [.copy(from: source.texture, to: output)])
        }
        try await Raster(edited.preview(longestSide: picture.width)).expect(matches: picture, within: 1)
    }

    // --- [PYRAMIDS]

    @Test func readsAPictureOnceForAllLevelsOfItsPyramid() async throws {
        let queue = try ImagingQueue(device: GPU.current.device, depth: .double)
        let pictures = (0..<2).map { _ in CountedPicture() }
        let revisions = try pictures.map { picture in
            try RasterRevision(CIImage(imageProvider: picture, size: 8, 8, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3), options: nil))
        }
        _ = try await queue.pyramid(of: revisions[0], levels: 1)
        _ = try await queue.pyramid(of: revisions[1], levels: 3)
        let reads = pictures.map { picture in picture.reads.load(ordering: .relaxed) }
        #expect(reads[0] > 0)
        expectNoDifference(reads[1], reads[0])
    }

    @Test func aPyramidKeepsItsTopAtTheTop() async throws {
        let queue = try ImagingQueue(device: GPU.current.device, depth: .double)
        let bottom = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 4))
        let picture = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 4, width: 8, height: 4)).composited(over: bottom)
        let pyramid = try await queue.pyramid(of: RasterRevision(picture), levels: 3)
        let smallest = try #require(pyramid.last)
        let pixels = try await self.pixels(of: smallest, using: queue)
        #expect(pixels[0, 0].x < 0.3)
        #expect(pixels[0, 1].x > 0.7)
    }

    @Test func aPyramidEndsAtOnePixelAndFadesNoEdge() async throws {
        let queue = try ImagingQueue(device: GPU.current.device, depth: .double)
        let picture = CIImage(color: .white).cropped(to: CGRect(x: 3, y: 5, width: 11, height: 5))
        let pyramid = try await queue.pyramid(of: RasterRevision(picture))
        expectNoDifference(pyramid.map { level in SIMD2(level.width, level.height) }, [SIMD2(11, 5), SIMD2(5, 2), SIMD2(2, 1), SIMD2(1, 1)])
        let white = SIMD4<Float16>(repeating: 1)
        let smallest = try #require(pyramid.last)
        let pixels = try await self.pixels(of: smallest, using: queue)
        expectNoDifference(pixels[0, 0].snapped(to: white, within: 0.002), white)
    }

    private func pixels(of level: any MTLTexture, using queue: ImagingQueue) async throws -> Raster<SIMD4<Float16>> {
        let copied = try queue.makeTexture(width: level.width, height: level.height, storageMode: .shared)
        _ = try await queue.ring.submit { graph throws(RenderingError) in try graph.encode(.copy(from: level, to: copied)) }.completion()
        return try copied.raster(.rgba16)
    }

    // --- [SIZES]

    @Test func aPictureIsDrawnNoLargerThanItsLimit() async throws {
        let queue = try ImagingQueue(device: GPU.current.device, depth: .double)
        let picture = CIImage(color: .white).cropped(to: CGRect(x: 3, y: 5, width: 11, height: 5))
        let drawn = try await queue.picture(of: RasterRevision(picture), longestSide: 8).texture
        expectNoDifference([drawn.width, drawn.height], [8, 4])
    }

    // --- [VIDEO]

    @Test(arguments: frames) func everyPlaneOfASurfaceIsATexture(format: OSType, planes: [MTLPixelFormat], widths: [Int]) throws {
        let queue = try ImagingQueue(device: GPU.current.device, depth: .double)
        let buffer = try frame(format)
        let held = withExtendedLifetime(buffer) { unsafe CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() }
        let surface = try #require(held)
        let textures = try planes.indices.map { plane in try queue.makeTexture(from: surface, planeIndex: plane, usage: .shaderRead) }
        expectNoDifference(textures.map(\.pixelFormat), planes)
        expectNoDifference(textures.map(\.width), widths)
        #expect(throws: RenderingError.unmet(.parameters)) { _ = try queue.makeTexture(from: surface, planeIndex: planes.count, usage: .shaderRead) }
    }

    @Test(arguments: frames) func theLastPlaneOfAPixelBufferIsATexture(format: OSType, planes: [MTLPixelFormat], widths: [Int]) async throws {
        let queue = try ImagingQueue(device: GPU.current.device, depth: .double)
        let last = try await queue.makeMetalTexture(from: frame(format), planeIndex: planes.count - 1)
        expectNoDifference(last.texture.pixelFormat, planes.last)
        expectNoDifference(last.texture.width, widths.last)
        await #expect(throws: RenderingError.unmet(.parameters)) {
            let buffer = try frame(format)
            _ = try await queue.makeMetalTexture(from: buffer, planeIndex: planes.count)
        }
    }

    // --- [BITMAPS]

    @Test(arguments: [(.bgra8Unorm, 8), (.bgr10a2Unorm, 16), (.rgba16Float, 16), (.rgba32Float, 32)] as [(MTLPixelFormat, Int)]) func aBitmapHoldsTheDepthOfItsDrawable(
        format: MTLPixelFormat, bits: Int
    ) async throws {
        let contract = PixelContract(drawablePixelFormat: format, colorSpace: .displayP3, dynamicRange: .sdr)
        let queue = try ImagingQueue(device: GPU.current.device, depth: .double, colorContract: contract)
        let bitmap = try await queue.createCGImage(from: CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 2, height: 1)), role: .drawable)
        expectNoDifference([bitmap.width, bitmap.height, bitmap.bitsPerComponent], [2, 1, bits])
    }
}
