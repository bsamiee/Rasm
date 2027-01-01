internal import CoreGraphics
internal import CoreImage
internal import CoreVideo
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Host
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private final class CountedPicture: NSObject, Sendable {
    let reads = Atomic(0)

    override func provideImageData(_ data: UnsafeMutableRawPointer, bytesPerRow: Int, origin _: Int, _: Int, size _: Int, _ height: Int, userInfo _: Any?) {
        reads.add(1, ordering: .relaxed)
        unsafe data.initializeMemory(as: UInt8.self, repeating: .max, count: bytesPerRow * height)
    }
}

private let frameSide = 16

private func frame(_ format: OSType) throws -> sending CVPixelBuffer {
    var frame: CVPixelBuffer?
    let attributes: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
    let status = unsafe CVPixelBufferCreate(kCFAllocatorDefault, frameSide, frameSide, format, attributes as CFDictionary, &frame)
    expectNoDifference(status, kCVReturnSuccess)
    return try #require(frame)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ImagingQueueTests {
    private static let frames: [(OSType, [(format: MTLPixelFormat, width: Int)])] = [
        (kCVPixelFormatType_32BGRA, [(.bgra8Unorm, frameSide)]), (kCVPixelFormatType_64RGBAHalf, [(.rgba16Float, frameSide)]),
        (kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [(.r8Unorm, frameSide), (.rg8Unorm, frameSide / 2)])
    ]

    private let queue: ImagingQueue

    init() throws { queue = try ImagingQueue(device: GPU.current.device, depth: .double) }

    private func pixels(of level: any MTLTexture) async throws -> Raster<SIMD4<Float16>> {
        let copied = try queue.makeTexture(width: level.width, height: level.height, storageMode: .shared)
        _ = try await queue.ring.submit { graph throws(RenderingError) in try graph.encode(.copy(from: level, to: copied)) }.completion()
        return try copied.raster(.rgba16)
    }

    // --- [OWNERS]

    @Test func queuesMadeDirectlyOwnTheirContextAndCommandsEvenOverOneRing() throws {
        let other = try ImagingQueue(ring: queue.ring)
        #expect(other.ciContext !== queue.ciContext)
        #expect(other.commandQueue !== queue.commandQueue)
    }

    @Test func queuesOfOneRendererShareTheContextOfTheirSpaceAndPrecision() throws {
        let renderer = try Renderer(device: queue.device)
        let shared = try renderer.imageContext()
        try [(PixelContract.sdr, true), (.edr, true), (PixelContract(prefersDisplayP3: false), false), (PixelContract(isDeep: true), false)].forEach { contract, shares in
            let asked = try renderer.imageContext(color: contract)
            #expect((asked.ciContext === shared.ciContext) == shares)
            #expect((asked.commandQueue === shared.commandQueue) == shares)
        }
    }

    @Test func criticalPressureEmptiesTheRingOfItsQueueAlone() async throws {
        let other = try ImagingQueue(device: queue.device, depth: .double)
        weak var own: (any MTLBuffer)?
        weak var beside: (any MTLBuffer)?
        _ = try await queue.ring.submit { graph throws(RenderingError) in own = try graph.buffer(of: UInt8.self, count: 64) }.completion()
        _ = try await other.ring.submit { graph throws(RenderingError) in beside = try graph.buffer(of: UInt8.self, count: 64) }.completion()
        try await queue.ring.waitForRetirement()
        try await other.ring.waitForRetirement()
        queue.applyMemoryPressure(.warning)
        #expect(own != nil)
        queue.applyMemoryPressure(.critical)
        #expect(own == nil)
        #expect(beside != nil)
    }

    // --- [ORDER]

    @Test func aPassReadsWhatCoreImageDrewBeforeIt() async throws {
        let drawn = try queue.makeTexture(width: 1, height: 2)
        let black = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 2))
        try await queue.render(CIImage(color: .white).cropped(to: CGRect(x: 0, y: 1, width: 1, height: 1)).composited(over: black), to: drawn)
        let copied = try await pixels(of: drawn)
        try copied.expect(matches: Raster(width: 1, height: 2, values: [.one, SIMD4(0, 0, 0, 1)]), within: 0.002)
    }

    @Test func coreImageReadsWhatAPassWroteBeforeIt() async throws {
        let (uploaded, drawn) = try (queue.device.output(.rgba8, 1, 1), queue.makeTexture(width: 1, height: 1, storageMode: .shared))
        let pixels = [SIMD4<UInt8>(51, 102, 204, 255)]
        let upload = try Pass.upload(pixels.span.bytes, bytesPerRow: MemoryLayout<SIMD4<UInt8>>.stride, to: uploaded)
        let submission = try await queue.ring.submit { graph throws(RenderingError) in try graph.encode(upload) }
        let working = try queue.colorContract.colorSpace(for: .working)
        let space = try #require(working)
        let picture = try #require(CIImage(mtlTexture: uploaded, options: [.colorSpace: space]))
        try await queue.render(picture, to: drawn, waitingFor: submission)
        let expected = SIMD4<Float16>(0.2, 0.4, 0.8, 1)
        try drawn.raster(.rgba16).expect(matches: Raster(width: 1, height: 1, values: [expected]), within: 0.01)
    }

    // --- [PYRAMIDS]

    @Test func readsAPictureOnceForAllLevelsOfItsPyramid() async throws {
        func reads(levels: Int) async throws -> Int {
            let picture = CountedPicture()
            let image = CIImage(imageProvider: picture, size: 8, 8, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3), options: nil)
            _ = try await queue.pyramid(of: RasterRevision(image), levels: levels)
            return picture.reads.load(ordering: .relaxed)
        }
        let single = try await reads(levels: 1)
        #expect(single > 0)
        let pyramid = try await reads(levels: 3)
        expectNoDifference(pyramid, single)
    }

    @Test func aPyramidKeepsItsTopAtTheTop() async throws {
        let bottom = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 4))
        let picture = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 4, width: 8, height: 4)).composited(over: bottom)
        let pyramid = try await queue.pyramid(of: RasterRevision(picture), levels: 3)
        let pixels = try await self.pixels(of: #require(pyramid.levels.last))
        let (dark, light) = (SIMD4<Float16>(0, 0, 0, 1), SIMD4<Float16>(repeating: 1))
        try pixels.expect(matches: Raster(width: 2, height: 2, values: [dark, dark, light, light]), within: 0.002)
    }

    @Test(arguments: [(.mean, SIMD4(0.25, 0.25, 0.25, 1)), (.least, SIMD4(0, 0, 0, 1)), (.greatest, SIMD4(repeating: 1)), (.range, SIMD4(0, 1, 0, 1))] as [(imaging_pyramid_reduction, SIMD4<Float16>)])
    func theLastLevelKeepsItsParentAndTheRequestedReduction(reduction: imaging_pyramid_reduction, expected: SIMD4<Float16>) async throws {
        let background = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
        let picture = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 2, height: 2)).composited(over: background)
        let level = try #require(try await queue.pyramid(of: RasterRevision(picture), reducing: reduction).levels.last)
        #expect(level.parentTexture?.mipmapLevelCount == 3)
        let pixels = try await self.pixels(of: level)
        try pixels.expect(matches: Raster(width: 1, height: 1, values: [expected]), within: 0.002)
    }

    @Test func aPyramidEndsAtOnePixelAndFadesNoEdge() async throws {
        let picture = CIImage(color: .white).cropped(to: CGRect(x: 3, y: 5, width: 11, height: 5))
        let pyramid = try await queue.pyramid(of: RasterRevision(picture))
        expectNoDifference(pyramid.levels.map { level in SIMD2(level.width, level.height) }, [SIMD2(11, 5), SIMD2(5, 2), SIMD2(2, 1), SIMD2(1, 1)])
        let white = SIMD4<Float16>(repeating: 1)
        let pixels = try await self.pixels(of: #require(pyramid.levels.last))
        try pixels.expect(matches: Raster(width: 1, height: 1, values: [white]), within: 0.002)
    }

    // --- [SIZES]

    @Test func aPictureIsDrawnNoLargerThanItsLimit() async throws {
        let picture = CIImage(color: .white).cropped(to: CGRect(x: 3, y: 5, width: 11, height: 5))
        let drawn = try await queue.picture(of: RasterRevision(picture), longestSide: 8).texture
        expectNoDifference([drawn.width, drawn.height], [8, 4])
    }

    // --- [VIDEO]

    @Test(arguments: frames) func everyPlaneOfASurfaceIsATexture(format: OSType, planes: [(format: MTLPixelFormat, width: Int)]) throws {
        let buffer = try frame(format)
        let held = withExtendedLifetime(buffer) { unsafe CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() }
        let surface = try #require(held)
        let textures = try planes.indices.map { plane in try queue.makeTexture(from: surface, planeIndex: plane, usage: .shaderRead) }
        expectNoDifference(textures.map(\.pixelFormat), planes.map(\.format))
        expectNoDifference(textures.map(\.width), planes.map(\.width))
        #expect(throws: RenderingError.unmet(.parameters)) { _ = try queue.makeTexture(from: surface, planeIndex: planes.count, usage: .shaderRead) }
    }

    @Test(arguments: frames) func theLastPlaneOfAPixelBufferIsATexture(format: OSType, planes: [(format: MTLPixelFormat, width: Int)]) throws {
        let last = try queue.makeTexture(from: frame(format), planeIndex: planes.count - 1)
        expectNoDifference(last.texture.pixelFormat, planes.last?.format)
        expectNoDifference(last.texture.width, planes.last?.width)
        #expect(throws: RenderingError.unmet(.parameters)) { _ = try queue.makeTexture(from: frame(format), planeIndex: planes.count) }
    }

    // --- [BITMAPS]

    @Test(arguments: [(.bgra8Unorm, 8), (.bgr10a2Unorm, 16), (.rgba16Float, 16), (.rgba32Float, 32)] as [(MTLPixelFormat, Int)]) static func aBitmapHoldsTheDepthOfItsDrawable(
        format: MTLPixelFormat, bits: Int
    ) async throws {
        let contract = PixelContract(drawablePixelFormat: format, colorSpace: .displayP3, dynamicRange: .sdr)
        let queue = try ImagingQueue(device: GPU.current.device, depth: .double, colorContract: contract)
        let bitmap = try await queue.createCGImage(from: CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 2, height: 1)), role: .drawable)
        expectNoDifference([bitmap.width, bitmap.height, bitmap.bitsPerComponent], [2, 1, bits])
    }
}
