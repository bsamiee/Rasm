internal import CoreGraphics
internal import CoreImage
internal import CoreVideo
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Host
@unsafe @preconcurrency internal import IOSurface
internal import Metal
internal import Rendering
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private final class CountedPicture: NSObject, Sendable {
    let reads = Atomic(0)

    override func provideImageData(_ data: UnsafeMutableRawPointer, bytesPerRow: Int, origin x: Int, _ y: Int, size width: Int, _ height: Int, userInfo: Any?) {
        reads.add(1, ordering: .relaxed)
        unsafe data.initializeMemory(as: UInt8.self, repeating: .max, count: bytesPerRow * height)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .serialized) struct ImagingHardwareTests {
    @Test(arguments: [false, true]) func featureProjectionAcrossPartialTiles(spatial: Bool) async throws {
        let device = try GPU.current.device
        let renderer = try Renderer.shared(for: device)
        let inputs = 19
        let outputs = 35
        let (width, height, batches, window) = spatial ? (13, 9, 2, 3) : (37, 1, 1, 1)
        let (sourceWidth, sourceHeight) = (width + window - 1, height + window - 1)
        let field = spatial ? [sourceWidth, sourceHeight, batches] : [width]
        let sites = spatial ? [width, height, batches] : [width]
        let count = sites.reduce(outputs, *)
        let terms = inputs * window * window
        let slope: Float = 0.25
        let samples = (0..<field.reduce(inputs, *)).map { Float(($0 * 17 + $0 / inputs * 7) % 31 - 15) }
        let coefficients = (0..<(outputs * terms)).map { Float(($0 * 13 + $0 / outputs * 3) % 37 - 18) }
        let bias = (0..<outputs).map { Float($0 - outputs / 2) }
        func tensor(_ shape: [Int], _ values: [Float]) throws -> any MTLTensor {
            let descriptor = MTLTensorDescriptor()
            descriptor.dataType = .float32
            descriptor.usage = .compute
            descriptor.dimensions = try #require(MTLTensorExtents(shape))
            descriptor.strides = MTLTensorExtents(shape.indices.map { shape.prefix($0).reduce(1, *) })
            let storage = try device.buffer(copying: values.span)
            return try storage.makeTensor(descriptor: descriptor, offset: 0)
        }
        let source = try tensor([inputs] + field, samples)
        let kernel = try tensor([outputs, inputs] + (spatial ? [window, window] : []), coefficients)
        let target = try tensor([outputs] + sites, Array(repeating: .nan, count: count))
        let expected = (0..<count).map { index -> Float in
            let (site, channel) = index.quotientAndRemainder(dividingBy: outputs)
            let (row, x) = site.quotientAndRemainder(dividingBy: width)
            let (batch, y) = row.quotientAndRemainder(dividingBy: height)
            let origin = (batch * sourceHeight + y) * sourceWidth + x
            let value = (0..<terms).reduce(bias[channel]) { sum, tap in
                let (pixel, input) = tap.quotientAndRemainder(dividingBy: inputs)
                let (dy, dx) = pixel.quotientAndRemainder(dividingBy: window)
                let sample = (origin + dy * sourceWidth + dx) * inputs + input
                return sum + samples[sample] * coefficients[tap * outputs + channel]
            }
            return max(value, slope * value)
        }
        let pass = try ImageConvolution.features(from: source, weights: kernel, bias: tensor([outputs], bias), negativeSlope: slope, into: target)
        _ = try await renderer.run([pass])
        let storage = try #require(target.buffer)
        let actual = unsafe Array(UnsafeBufferPointer(start: storage.contents().assumingMemoryBound(to: Float.self), count: expected.count))
        expectNoDifference(actual, expected)
    }

    @Test func histogramPreservesOddCountsBeyondFloatPrecision() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer.shared(for: device)
        let side = (1 << ((Float.significandBitCount + 1) / 2)) + 1
        let image = try device.output(.r8, side, side)
        [UInt8](repeating: 0, count: side * side).withUnsafeBytes { bytes in
            unsafe image.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, withBytes: bytes.baseAddress.unsafelyUnwrapped, bytesPerRow: side)
        }
        let counts = try device.output(.rgba32UInt, 1, 1)
        _ = try await renderer.run(ImageScope.histogram(from: image, into: counts, binsPerStop: 1))
        expectNoDifference(try counts.raster(.rgba32UInt)[0, 0], SIMD4(repeating: UInt32(side * side)))
    }

    @Test func preservesDrawableComponentPrecision() async throws {
        let contract = PixelContract(drawablePixelFormat: .rgba32Float, colorSpace: .extendedLinearSRGB, dynamicRange: .edr(headroom: 4))
        let queue = try ImagingQueue(device: GPU.current.device, depth: .double, colorContract: contract)
        let patch = CIImage(color: CIColor(red: 2, green: 0.75, blue: 0.25)).cropped(to: CGRect(x: 0, y: 0, width: 2, height: 2))
        let image = try await queue.createCGImage(from: patch, role: .drawable)
        expectNoDifference(image.bitsPerComponent, 32)
    }

    @Test func executesBidirectionalCoreImageAndMetal4HandoffViaSharedEvents() async throws {
        let device = try GPU.current.device
        let queue = try ImagingQueue(device: device, depth: .double, colorContract: .sdr)

        let privateTarget = try queue.makeTexture(width: 16, height: 16, role: .working, usage: [.shaderRead, .shaderWrite, .renderTarget], storageMode: .private)
        let sharedReadback = try queue.makeTexture(width: 16, height: 16, role: .working, usage: [.shaderRead, .shaderWrite], storageMode: .shared)

        let topBand = CIImage(color: CIColor(red: 1.0, green: 0.0, blue: 0.0, alpha: 1.0)).cropped(to: CGRect(x: 0, y: 8, width: 16, height: 8))
        let bottomBand = CIImage(color: CIColor(red: 0.0, green: 0.0, blue: 1.0, alpha: 1.0)).cropped(to: CGRect(x: 0, y: 0, width: 16, height: 8))
        let scene = topBand.composited(over: bottomBand)

        try await queue.render(scene, to: privateTarget, bounds: CGRect(x: 0, y: 0, width: 16, height: 16), role: .working)
        _ = try await queue.ring.submit { graph throws(RenderingError) in try graph.encode(.copy(from: privateTarget, to: sharedReadback)) }.completion()

        let top = try sharedReadback.raster(.rgba16)[2, 2]
        let bottom = try sharedReadback.raster(.rgba16)[2, 13]
        #expect(top.x > 0.8 && top.z < 0.1)
        #expect(bottom.z > 0.8 && bottom.x < 0.1)

        let flippedBack = try await queue.createCGImage(from: scene, bounds: CGRect(x: 0, y: 0, width: 16, height: 16), role: .working)
        try #require(flippedBack.width == 16 && flippedBack.height == 16)
        let cgPixels = try Raster(flippedBack, in: CGColorSpace.displayP3)
        let cgTop = cgPixels[2, 2]
        let cgBottom = cgPixels[2, 13]
        #expect(cgTop.x > cgTop.z)
        #expect(cgBottom.z > cgBottom.x)

        let roundTrip = try queue.makeTexture(width: 16, height: 16, role: .working, usage: [.shaderRead, .shaderWrite], storageMode: .shared)
        let pixel = SIMD4<UInt8>(0x11, 0x88, 0xEE, 0xFF)
        let stagingPixels = Array(repeating: pixel, count: roundTrip.width * roundTrip.height)
        let rgba8Target = try device.output(.rgba8, 16, 16)
        let bytesPerRow = rgba8Target.width * MemoryLayout.size(ofValue: pixel)
        let region = MTLRegionMake2D(0, 0, rgba8Target.width, rgba8Target.height)
        let upload = try Pass.upload(stagingPixels.span.bytes, bytesPerRow: bytesPerRow, to: rgba8Target)
        let uploadTicket = try await queue.ring.submit { graph throws(RenderingError) in try graph.encode(upload) }
        let resolvedSpace = try queue.colorContract.colorSpace(for: .working)
        let workingSpace = try #require(resolvedSpace)
        let uploaded = try #require(CIImage(mtlTexture: rgba8Target, options: [.colorSpace: workingSpace]))
        try await queue.render(uploaded, to: roundTrip, role: .working, waitingFor: uploadTicket)
        let sampled = try roundTrip.raster(.rgba16)[0, 0]
        #expect(sampled.indices.allSatisfy { abs(Float(sampled[$0]) - Float(pixel[$0]) / Float(UInt8.max)) < 0.01 })

        let relayEvent = try #require(device.makeSharedEvent())
        let producer = try #require(queue.classicQueue.makeCommandBuffer())
        producer.encodeSignalEvent(relayEvent, value: 1)
        producer.commit()
        _ = try await queue.ring.submit(waitingFor: [QueueEventWait(event: relayEvent, value: 1)], signaling: [QueueEventSignal(event: relayEvent, value: 2)]) { _ in }.completion()
        expectNoDifference(relayEvent.signaledValue, 2)

        expectNoDifference(try rgba8Target.raster(.rgba8).values, stagingPixels)
        let shifted = MTLRegionMake2D(1, 0, region.size.width, region.size.height)
        #expect(throws: RenderingError.self) { _ = try Pass.upload(stagingPixels.span.bytes, bytesPerRow: bytesPerRow, to: rgba8Target, region: shifted) }
    }

    @Test func createsCVPixelBufferMetalTexturesAndFlushesUnderMemoryPressure() async throws {
        let device = try GPU.current.device
        let queue = try ImagingQueue(device: device, depth: .double)

        let mapped = try await queue.makeMetalTexture(from: makeTestPixelBuffer(), pixelFormat: .bgra8Unorm)
        expectNoDifference(mapped.texture.width, 16)
        expectNoDifference(mapped.texture.height, 16)

        await #expect(throws: RenderingError.self) {
            let buffer = try makeTestPixelBuffer()
            _ = try await queue.makeMetalTexture(from: buffer, pixelFormat: .bgra8Unorm, planeIndex: 1)
        }

        let (stream, continuation) = AsyncStream<MemoryPressure>.makeStream()
        let pressureTask = queue.observePressure(stream)
        continuation.yield(.warning)
        continuation.yield(.critical)
        continuation.finish()
        await pressureTask.value
        queue.stopObservingPressure()
    }

    private func makeTestPixelBuffer(_ format: OSType = kCVPixelFormatType_32BGRA) throws -> sending CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
        let status = unsafe CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, format, attributes as CFDictionary, &pixelBuffer)
        expectNoDifference(status, kCVReturnSuccess)
        return try #require(pixelBuffer)
    }

    @Test func stagesPaddedRowsAtAnOffsetWithoutTouchingAdjacentTexels() async throws {
        let device = try GPU.current.device
        let untouched = SIMD4<UInt8>(1, 2, 3, 255)
        let padding = SIMD4<UInt8>(255, 255, 255, 255)
        let target = try device.texture(.rgba8, 7, 5) { _, _ in untouched }
        let region = MTLRegionMake2D(2, 1, 3, 2)
        let firstRow = (0..<region.size.width).map { SIMD4<UInt8>(UInt8(20 + $0), 0, 0, 255) }
        let secondRow = (0..<region.size.width).map { SIMD4<UInt8>(0, UInt8(30 + $0), 0, 255) }
        let paddedRow = firstRow + [padding, padding]
        let source = paddedRow + secondRow
        let bytesPerRow = paddedRow.count * MemoryLayout.size(ofValue: padding)
        let availableBytes = source.span.bytes.byteCount

        #expect(throws: RenderingError.unmet(.capacity(availableBytes, limit: availableBytes - 1))) {
            _ = try Pass.upload(source.span.bytes.extracting(droppingLast: 1), bytesPerRow: bytesPerRow, to: target, region: region)
        }
        let copied = try device.output(.rgba8, target.width, target.height)
        _ = try await Renderer.shared(for: device).run([.upload(source.span.bytes, bytesPerRow: bytesPerRow, to: target, region: region), .copy(from: target, to: copied)])

        let untouchedRow = Array(repeating: untouched, count: target.width)
        let left = Array(repeating: untouched, count: region.origin.x)
        let right = Array(repeating: untouched, count: target.width - region.origin.x - region.size.width)
        let expected = [untouchedRow, left + firstRow + right, left + secondRow + right, untouchedRow, untouchedRow]
        expectNoDifference(try copied.raster(.rgba8).values, expected.flatMap(\.self))
    }

    @Test func readsAPictureOnceForAllLevelsOfItsPyramidAndKeepsItsTopAtTheTop() async throws {
        let queue = try ImagingQueue(device: GPU.current.device, depth: .double)
        let top = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 4, width: 8, height: 4))
        let pictures = (0..<2).map { _ in CountedPicture() }
        let revisions = try pictures.map { picture in
            try RasterRevision(top.composited(over: CIImage(imageProvider: picture, size: 8, 8, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3), options: nil)))
        }
        _ = try await RasterCache().buildLanczosPyramid(from: revisions[0], levels: 1, using: queue)
        let pyramid = try await RasterCache().buildLanczosPyramid(from: revisions[1], levels: 3, using: queue)
        expectNoDifference(pictures[1].reads.load(ordering: .relaxed), pictures[0].reads.load(ordering: .relaxed))

        let smallest = try #require(pyramid.last)
        let readback = try queue.makeTexture(width: smallest.width, height: smallest.height, storageMode: .shared)
        _ = try await queue.ring.submit { graph throws(RenderingError) in try graph.encode(.copy(from: smallest, to: readback)) }.completion()
        let pixels = try readback.raster(.rgba16)
        #expect(pixels[0, 0].x < 0.3 && pixels[0, 1].x > 0.7)
    }

    @Test func buildsLanczosPyramidAndFitsEditsToCacheLimit() async throws {
        let device = try GPU.current.device
        let queue = try ImagingQueue(device: device, depth: .double)
        let cache = RasterCache(configuration: .init(maxEditBakeDimension: 8))

        let source = CIImage(color: .white).cropped(to: CGRect(x: 3, y: 5, width: 11, height: 5))
        let revision = try RasterRevision(source)
        let pyramid = try await cache.buildLanczosPyramid(from: revision, levels: .max, using: queue)
        expectNoDifference(pyramid.map(\.width), [11, 5, 2, 1])
        expectNoDifference(pyramid.map(\.height), [5, 2, 1, 1])
        let last = try #require(pyramid.last)
        let readback = try queue.makeTexture(width: last.width, height: last.height, storageMode: .shared)
        _ = try await queue.ring.submit { graph throws(RenderingError) in try graph.encode(.copy(from: last, to: readback)) }.completion()
        let color = try readback.raster(.rgba16)[0, 0]
        #expect(color.indices.allSatisfy { abs(color[$0] - 1) < 0.002 })

        let baked = try await cache.bakeEdit(revision, using: queue)
        expectNoDifference(baked.width, 8)
        expectNoDifference(baked.height, 4)

        await #expect(throws: RenderingError.self) { _ = try await cache.bakeEdit(RasterRevision(CIImage(color: CIColor.red)), using: queue) }
    }

    @Test func validatesProcessorLibrariesBeforeApplyAndCreatesIOSurfaceTextures() throws {
        let device = try GPU.current.device
        let queue = try ImagingQueue(device: device, depth: .double)
        let library = try PipelineLibrary.loadEffectsLibrary(device: device)

        try ImagingQueue.validateProcessorLibrary(library, requiredFunctions: ["vector_resolve_compute", "timestamp_primer"])
        #expect(throws: RenderingError.self) { try ImagingQueue.validateProcessorLibrary(library, requiredFunctions: ["missing_ci_kernel"]) }

        let properties: [CFString: Int] = [kIOSurfaceWidth: 8, kIOSurfaceHeight: 8, kIOSurfaceBytesPerElement: 8, kIOSurfacePixelFormat: Int(kCVPixelFormatType_64RGBAHalf)]
        let createdSurface = IOSurfaceCreate(properties as CFDictionary)
        let surface = try #require(createdSurface)
        let surfaceTexture = try queue.makeTexture(from: surface, pixelFormat: .rgba16Float)
        expectNoDifference(surfaceTexture.width, 8)
        expectNoDifference(surfaceTexture.height, 8)
    }

    @Test func readsEveryPlaneOfAVideoSurface() throws {
        let queue = try ImagingQueue(device: GPU.current.device, depth: .double)
        let surface = try #require(unsafe CVPixelBufferGetIOSurface(makeTestPixelBuffer(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange))?.takeUnretainedValue())
        let planes = try (0..<2).map { plane in try queue.makeTexture(from: surface, planeIndex: plane, usage: .shaderRead) }
        expectNoDifference(planes.map(\.pixelFormat), [.r8Unorm, .rg8Unorm])
        expectNoDifference(planes.map(\.width), [16, 8])
        #expect(throws: RenderingError.unmet(.parameters)) { _ = try queue.makeTexture(from: surface, planeIndex: 2, usage: .shaderRead) }
    }
}
