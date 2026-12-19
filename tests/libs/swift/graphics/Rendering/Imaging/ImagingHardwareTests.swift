internal import CoreGraphics
internal import CoreImage
internal import CoreVideo
internal import CustomDump
internal import Foundation
@unsafe @preconcurrency internal import IOSurface
internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

// --- [SUITES] --------------------------------------------------------------------------

@Suite(.tags(.metal), .metal4, .serialized) struct ImagingHardwareTests {
    // --- [TESTS]

    @Test(arguments: [false, true]) func featureProjectionAcrossPartialTiles(spatial: Bool) async throws {
        let device = try MetalDevice.current
        let renderer = try Renderer.shared(for: device)
        let inputs = 19
        let outputs = 35
        let sites = spatial ? [13, 9, 2] : [37]
        let field = spatial ? [15, 11, 2] : sites
        let window = spatial ? [3, 3] : []
        func tensor(_ shape: [Int], _ element: (Int) -> Float) throws -> any MTLTensor {
            let descriptor = MTLTensorDescriptor()
            descriptor.dataType = .float32
            descriptor.usage = .compute
            descriptor.dimensions = try #require(MTLTensorExtents(shape))
            descriptor.strides = MTLTensorExtents(shape.indices.map { shape.prefix($0).reduce(1, *) })
            let storage = try device.buffer(copying: (0..<shape.reduce(1, *)).map(element).span)
            return try storage.makeTensor(descriptor: descriptor, offset: 0)
        }
        let source = try tensor([inputs] + field) { Float($0) }
        let kernel = try tensor([outputs, inputs] + window) { index in
            let (tap, channel) = index.quotientAndRemainder(dividingBy: outputs)
            return tap == (spatial ? inputs * 7 : 0) + channel % inputs ? 1 : 0
        }
        let bias = try tensor([outputs]) { -Float($0) }
        let target = try tensor([outputs] + sites) { _ in -1 }
        let pass = try ImageConvolution.features(from: source, weights: kernel, bias: bias, negativeSlope: 0.25, into: target)
        _ = try await renderer.run([pass])
        let storage = try #require(target.buffer)
        let actual = unsafe Array(UnsafeBufferPointer(start: storage.contents().assumingMemoryBound(to: Float.self), count: sites.reduce(outputs, *)))
        let expected = actual.indices.map { index in
            let (site, channel) = index.quotientAndRemainder(dividingBy: outputs)
            let position = spatial ? (site / (13 * 9)) * 15 * 11 + ((site / 13) % 9) * 15 + site % 13 : site
            let value = Float((position + (spatial ? 31 : 0)) * inputs + channel % inputs - channel)
            return max(value, 0.25 * value)
        }
        let mismatches = actual.indices.filter { actual[$0] != expected[$0] }
        expectNoDifference(mismatches.count, 0)
        expectNoDifference(mismatches.first.map { actual[$0] }, mismatches.first.map { expected[$0] })
    }

    @Test func histogramPreservesOddCountsBeyondFloatPrecision() async throws {
        let device = try MetalDevice.current
        let renderer = try Renderer.shared(for: device)
        let side = (1 << ((Float.significandBitCount + 1) / 2)) + 1
        let image = try device.makeTexture(width: side, height: side, pixelFormat: .r8Unorm, usage: .shaderRead)
        [UInt8](repeating: 0, count: side * side).withUnsafeBytes { bytes in
            unsafe image.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, withBytes: bytes.baseAddress.unsafelyUnwrapped, bytesPerRow: side)
        }
        let counts = try device.makeTexture(width: 1, height: 1, pixelFormat: .rgba32Uint, usage: .shaderWrite)
        _ = try await renderer.run(ImageScope.histogram(from: image, into: counts, binsPerStop: 1))
        expectNoDifference(try counts.texel(0, 0, as: SIMD4<UInt32>.self), SIMD4(repeating: UInt32(side * side)))
    }

    @Test func preservesDrawableComponentPrecision() throws {
        let contract = PixelContract(drawablePixelFormat: .rgba32Float, colorSpace: .extendedLinearSRGB, dynamicRange: .edr(headroom: 4))
        let queue = try ImagingQueue(device: MetalDevice.current, depth: .double, colorContract: contract)
        let patch = CIImage(color: CIColor(red: 2, green: 0.75, blue: 0.25)).cropped(to: CGRect(x: 0, y: 0, width: 2, height: 2))
        let image = try queue.createCGImage(from: patch, role: .drawable)
        expectNoDifference(image.bitsPerComponent, 32)
    }

    @Test func executesBidirectionalCoreImageAndMetal4HandoffViaSharedEvents() async throws {
        let device = try MetalDevice.current
        let queue = try ImagingQueue(device: device, depth: .double, colorContract: .sdr)

        let privateTarget = try queue.makeTexture(width: 16, height: 16, role: .working, usage: [.shaderRead, .shaderWrite, .renderTarget], storageMode: .private)
        let sharedReadback = try queue.makeTexture(width: 16, height: 16, role: .working, usage: [.shaderRead, .shaderWrite], storageMode: .shared)

        let topBand = CIImage(color: CIColor(red: 1.0, green: 0.0, blue: 0.0, alpha: 1.0)).cropped(to: CGRect(x: 0, y: 8, width: 16, height: 8))
        let bottomBand = CIImage(color: CIColor(red: 0.0, green: 0.0, blue: 1.0, alpha: 1.0)).cropped(to: CGRect(x: 0, y: 0, width: 16, height: 8))
        let scene = topBand.composited(over: bottomBand)

        try await queue.render(scene, to: privateTarget, bounds: CGRect(x: 0, y: 0, width: 16, height: 16), role: .working)
        _ = try await queue.submitMetal4(label: "CopyPrivateToShared") { graph throws(RenderingError) in
            try graph.computePass(label: "BlitCopy") { pass throws(RenderingError) in pass.copy(from: privateTarget, to: sharedReadback) }
        }

        let top = try sharedReadback.texel(2, 2, as: SIMD4<Float16>.self)
        let bottom = try sharedReadback.texel(2, 13, as: SIMD4<Float16>.self)
        #expect(top.x > 0.8 && top.z < 0.1)
        #expect(bottom.z > 0.8 && bottom.x < 0.1)

        let flippedBack = try queue.createCGImage(from: scene, bounds: CGRect(x: 0, y: 0, width: 16, height: 16), role: .working)
        try #require(flippedBack.width == 16 && flippedBack.height == 16)
        let cgPixels = try flippedBack.premultipliedRGBA8(in: CGColorSpace.displayP3)
        let cgTop = cgPixels[2, 2]
        let cgBottom = cgPixels[2, 13]
        #expect(cgTop.x > cgTop.z)
        #expect(cgBottom.z > cgBottom.x)

        let roundTrip = try queue.makeTexture(width: 16, height: 16, role: .working, usage: [.shaderRead, .shaderWrite], storageMode: .shared)
        let pixel = SIMD4<UInt8>(0x11, 0x88, 0xEE, 0xFF)
        let stagingPixels = Array(repeating: pixel, count: roundTrip.width * roundTrip.height)
        let rgba8Target = try device.makeTexture(width: 16, height: 16, pixelFormat: .rgba8Unorm, usage: [.shaderRead, .shaderWrite])
        let bytesPerRow = rgba8Target.width * MemoryLayout.size(ofValue: pixel)
        let region = MTLRegionMake2D(0, 0, rgba8Target.width, rgba8Target.height)
        let uploadTicket = try await queue.stageTile(bytes: stagingPixels.span.bytes, bytesPerRow: bytesPerRow, region: region, to: rgba8Target)
        let resolvedSpace = try queue.colorContract.colorSpace(for: .working)
        let workingSpace = try #require(resolvedSpace)
        let uploaded = try #require(CIImage(mtlTexture: rgba8Target, options: [.colorSpace: workingSpace]))
        try await queue.render(uploaded, to: roundTrip, role: .working, waitingFor: uploadTicket)
        let sampled = try roundTrip.texel(0, 0, as: SIMD4<Float16>.self)
        #expect(sampled.indices.allSatisfy { abs(Float(sampled[$0]) - Float(pixel[$0]) / Float(UInt8.max)) < 0.01 })

        let relayEvent = try #require(device.makeSharedEvent())
        let producer = try #require(queue.classicQueue.makeCommandBuffer())
        producer.encodeSignalEvent(relayEvent, value: 1)
        producer.commit()
        _ = try await queue.submitMetal4(label: "QueueEventRelay", waitingFor: [QueueEventWait(event: relayEvent, value: 1)], signaling: [QueueEventSignal(event: relayEvent, value: 2)]) { _ in }
        expectNoDifference(relayEvent.signaledValue, 2)

        expectNoDifference(try rgba8Target.texels(), stagingPixels)
        let shifted = MTLRegionMake2D(1, 0, region.size.width, region.size.height)
        await #expect(throws: RenderingError.self) { _ = try await queue.stageTile(bytes: stagingPixels.span.bytes, bytesPerRow: bytesPerRow, region: shifted, to: rgba8Target) }
        await #expect(throws: RenderingError.self) {
            _ = try await queue.stageTile(bytes: stagingPixels.span.bytes.extracting(droppingLast: 1), bytesPerRow: bytesPerRow, region: region, to: rgba8Target)
        }
    }

    @Test func createsCVPixelBufferMetalTexturesAndFlushesUnderMemoryPressure() async throws {
        let device = try MetalDevice.current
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

    @Test func stagesPaddedRowsAtAnOffsetWithoutTouchingAdjacentTexels() async throws {
        let device = try MetalDevice.current
        let queue = try ImagingQueue(device: device, depth: .double)
        let untouched = SIMD4<UInt8>(1, 2, 3, 255)
        let padding = SIMD4<UInt8>(255, 255, 255, 255)
        let target = try device.makeTexture(width: 7, height: 5) { _, _ in untouched }
        let region = MTLRegionMake2D(2, 1, 3, 2)
        let firstRow = (0..<region.size.width).map { SIMD4<UInt8>(UInt8(20 + $0), 0, 0, 255) }
        let secondRow = (0..<region.size.width).map { SIMD4<UInt8>(0, UInt8(30 + $0), 0, 255) }
        let paddedRow = firstRow + [padding, padding]
        let source = paddedRow + secondRow
        let bytesPerRow = paddedRow.count * MemoryLayout.size(ofValue: padding)
        let availableBytes = source.span.bytes.byteCount

        await #expect(throws: RenderingError(.unmet(.capacity(availableBytes, limit: availableBytes - 1)))) {
            _ = try await queue.stageTile(bytes: source.span.bytes.extracting(droppingLast: 1), bytesPerRow: bytesPerRow, region: region, to: target)
        }
        _ = try await queue.stageTile(bytes: source.span.bytes, bytesPerRow: bytesPerRow, region: region, to: target)

        let untouchedRow = Array(repeating: untouched, count: target.width)
        let left = Array(repeating: untouched, count: region.origin.x)
        let right = Array(repeating: untouched, count: target.width - region.origin.x - region.size.width)
        let expected = [untouchedRow, left + firstRow + right, left + secondRow + right, untouchedRow, untouchedRow]
        expectNoDifference(try target.texels(), expected.flatMap(\.self))
    }

    @Test func buildsLanczosPyramidAndFitsEditsToCacheLimit() async throws {
        let device = try MetalDevice.current
        let queue = try ImagingQueue(device: device, depth: .double)
        let cache = RasterCache(configuration: .init(maxEditBakeDimension: 8))

        let source = CIImage(color: .white).cropped(to: CGRect(x: 3, y: 5, width: 11, height: 5))
        let revision = try RasterRevision(source)
        let pyramid = try await cache.buildLanczosPyramid(from: revision, levels: .max, using: queue)
        expectNoDifference(pyramid.map(\.width), [11, 5, 2, 1])
        expectNoDifference(pyramid.map(\.height), [5, 2, 1, 1])
        let last = try #require(pyramid.last)
        let readback = try queue.makeTexture(width: last.width, height: last.height, storageMode: .shared)
        _ = try await queue.submitMetal4(label: #function) { graph throws(RenderingError) in try graph.encode(.copy(from: last, to: readback)) }
        let color = try readback.texel(0, 0, as: SIMD4<Float16>.self)
        #expect(color.indices.allSatisfy { abs(color[$0] - 1) < 0.002 })

        let baked = try await cache.bakeEdit(revision, using: queue)
        expectNoDifference(baked.width, 8)
        expectNoDifference(baked.height, 4)

        await #expect(throws: RenderingError.self) { _ = try await cache.bakeEdit(RasterRevision(CIImage(color: CIColor.red)), using: queue) }
    }

    @Test func validatesProcessorLibrariesBeforeApplyAndCreatesIOSurfaceTextures() throws {
        let device = try MetalDevice.current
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

    // --- [FIXTURES]

    private func makeTestPixelBuffer() throws -> sending CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
        let status = unsafe CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &pixelBuffer)
        expectNoDifference(status, kCVReturnSuccess)
        return try #require(pixelBuffer)
    }
}
