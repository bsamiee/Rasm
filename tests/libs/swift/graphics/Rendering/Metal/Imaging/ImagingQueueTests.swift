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

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.metal4, .serialized) struct ImagingQueueTests {

    // --- [TENSORS]

    @Test(arguments: [false, true]) func featureLayersWeighEveryInputAcrossPartialTiles(spatial: Bool) async throws {
        let device = try MetalDevice.current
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

    // --- [RENDERING]

    @Test func aPictureKeepsItsRowsAndColorsFromCoreImageThroughMetalToCoreGraphics() async throws {
        let queue = try ImagingQueue(device: MetalDevice.current, depth: .double)
        let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        let red = try #require(CIColor(red: 1, green: 0, blue: 0, colorSpace: space))
        let blue = try #require(CIColor(red: 0, green: 0, blue: 1, colorSpace: space))
        let bounds = CGRect(x: 0, y: 0, width: 16, height: 8)
        let picture = CIImage(color: red).cropped(to: CGRect(x: 0, y: 5, width: 16, height: 3)).composited(over: CIImage(color: blue).cropped(to: bounds))
        let rendered = try queue.makeTexture(width: 16, height: 8, role: .working)
        let readback = try queue.makeTexture(width: 16, height: 8, role: .working, storageMode: .shared)
        try await queue.render(picture, to: rendered, bounds: bounds, role: .working)
        _ = try await queue.submitMetal4 { graph throws(RenderingError) in try graph.encode(.copy(from: rendered, to: readback)) }

        let texels = try readback.texels(as: SIMD4<Float16>.self)
        let expected = (0..<128).map { $0 < 48 ? SIMD4<Float16>(1, 0, 0, 1) : SIMD4(0, 0, 1, 1) }
        expectNoDifference(zip(texels, expected).map { $0.snapped(to: $1, within: 0x1p-9) }, expected)
        let image = try queue.createCGImage(from: picture, bounds: bounds, role: .working).premultipliedRGBA8(in: CGColorSpace.displayP3)
        let opaque = expected.map { SIMD4<UInt8>($0 * 255) }
        expectNoDifference(zip(image.pixels, opaque).map { $0.snapped(to: $1, within: 1) }, opaque)
    }

    @Test func aFloatDrawableKeepsItsPrecision() throws {
        let contract = PixelContract(drawablePixelFormat: .rgba32Float, colorSpace: .extendedLinearSRGB, dynamicRange: .edr(headroom: 4))
        let queue = try ImagingQueue(device: MetalDevice.current, depth: .double, colorContract: contract)
        let patch = CIImage(color: CIColor(red: 2, green: 0.75, blue: 0.25)).cropped(to: CGRect(x: 0, y: 0, width: 2, height: 2))
        expectNoDifference(try queue.createCGImage(from: patch, role: .drawable).bitsPerComponent, 32)
    }

    // --- [TEXTURES]

    @Test func aSurfaceAndItsPixelBufferMapToOneMemory() async throws {
        let queue = try ImagingQueue(device: MetalDevice.current, depth: .double)
        func surface() throws -> sending IOSurfaceRef {
            let properties: [CFString: Int] = [kIOSurfaceWidth: 8, kIOSurfaceHeight: 4, kIOSurfaceBytesPerElement: 4, kIOSurfacePixelFormat: Int(kCVPixelFormatType_32BGRA)]
            return try #require(IOSurfaceCreate(properties as CFDictionary))
        }
        func pixelBuffer(over surface: sending IOSurfaceRef) throws -> sending CVPixelBuffer {
            var made: Unmanaged<CVPixelBuffer>?
            let status = unsafe CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surface, [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &made)
            expectNoDifference(status, kCVReturnSuccess)
            return try unsafe #require(made).takeRetainedValue()
        }
        let written = try surface()
        let mapped = try queue.makeTexture(from: written)
        let pattern = (0..<32).map { SIMD4<UInt8>(UInt8($0), UInt8(200 - $0), 17, 255) }
        pattern.withUnsafeBytes { bytes in unsafe mapped.replace(region: MTLRegionMake2D(0, 0, 8, 4), mipmapLevel: 0, withBytes: bytes.baseAddress.unsafelyUnwrapped, bytesPerRow: 32) }
        let read = try await queue.makeMetalTexture(from: pixelBuffer(over: written))
        expectNoDifference(read.texture.pixelFormat, .bgra8Unorm)
        expectNoDifference(try read.texture.texels(), pattern)

        await #expect(throws: RenderingError(.unmet(.parameters))) { _ = try await queue.makeMetalTexture(from: pixelBuffer(over: surface()), planeIndex: 1) }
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
        await #expect(throws: RenderingError(.unmet(.region))) {
            _ = try await queue.stageTile(bytes: source.span.bytes, bytesPerRow: bytesPerRow, region: MTLRegionMake2D(5, 1, 3, 2), to: target)
        }
        _ = try await queue.stageTile(bytes: source.span.bytes, bytesPerRow: bytesPerRow, region: region, to: target)

        let untouchedRow = Array(repeating: untouched, count: target.width)
        let left = Array(repeating: untouched, count: region.origin.x)
        let right = Array(repeating: untouched, count: target.width - region.origin.x - region.size.width)
        let expected = [untouchedRow, left + firstRow + right, left + secondRow + right, untouchedRow, untouchedRow]
        expectNoDifference(try target.texels(), expected.flatMap(\.self))
    }

    @Test func aPyramidHalvesToOneTexelAndAnEditFitsItsLimit() async throws {
        let queue = try ImagingQueue(device: MetalDevice.current, depth: .double)
        let cache = RasterCache(configuration: .init(maxEditBakeDimension: 8))
        let revision = try RasterRevision(CIImage(color: .white).cropped(to: CGRect(x: 3, y: 5, width: 11, height: 5)))
        let pyramid = try await cache.buildLanczosPyramid(from: revision, levels: .max, using: queue)
        expectNoDifference(pyramid.map { SIMD2($0.width, $0.height) }, [SIMD2(11, 5), SIMD2(5, 2), SIMD2(2, 1), SIMD2(1, 1)])
        let last = try #require(pyramid.last)
        let readback = try queue.makeTexture(width: 1, height: 1, storageMode: .shared)
        _ = try await queue.submitMetal4 { graph throws(RenderingError) in try graph.encode(.copy(from: last, to: readback)) }
        expectNoDifference(try readback.texel(0, 0, as: SIMD4<Float16>.self).snapped(to: .one, within: 0x1p-9), .one)

        let edit = try await cache.bakeEdit(revision, using: queue)
        expectNoDifference(SIMD2(edit.width, edit.height), SIMD2(8, 4))
        await #expect(throws: RenderingError.self) { _ = try await cache.bakeEdit(RasterRevision(CIImage(color: CIColor.red)), using: queue) }
    }

    // --- [LIBRARIES]

    @Test func aProcessorLibraryNamesTheFunctionsItLacks() throws {
        let library = try PipelineLibrary.loadEffectsLibrary(device: MetalDevice.current)
        #expect(throws: RenderingError(.functionNotFound(["missing_kernel"]))) {
            try ImagingQueue.validateProcessorLibrary(library, requiredFunctions: ["vector_resolve_compute", "missing_kernel", "timestamp_primer"])
        }
    }
}
