internal import CoreGraphics
internal import CoreImage
internal import CoreVideo
internal import CustomDump
internal import Errors
internal import Foundation
internal import Imaging
@unsafe @preconcurrency internal import IOSurface
internal import Metal
internal import MetalPipeline
internal import TestSupport
internal import Testing

// --- [CONSTANTS] -----------------------------------------------------------------------

private let hasMetal4Device: Bool = MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) ?? false

// --- [SUITES] --------------------------------------------------------------------------

@Suite(.enabled(if: hasMetal4Device), .serialized)
struct ImagingHardwareTests {
    // --- [TESTS]

    @Test
    func executesBidirectionalCoreImageAndMetal4HandoffViaSharedEvents() async throws {
        let oracle = try MetalOracleHarness()
        let queue = try ImagingQueue(device: oracle.device, depth: .double, colorContract: .sdr)

        let privateTarget = try queue.makeTexture(width: 16, height: 16, role: .working, usage: [.shaderRead, .shaderWrite, .renderTarget], storageMode: .private)
        let sharedReadback = try queue.makeTexture(width: 16, height: 16, role: .working, usage: [.shaderRead, .shaderWrite], storageMode: .shared)

        let topBand = CIImage(color: CIColor(red: 1.0, green: 0.0, blue: 0.0, alpha: 1.0))
            .cropped(to: CGRect(x: 0, y: 8, width: 16, height: 8))
        let bottomBand = CIImage(color: CIColor(red: 0.0, green: 0.0, blue: 1.0, alpha: 1.0))
            .cropped(to: CGRect(x: 0, y: 0, width: 16, height: 8))
        let scene = topBand.composited(over: bottomBand)

        let handoff = try await queue.render(scene, to: privateTarget, bounds: CGRect(x: 0, y: 0, width: 16, height: 16), role: .working)
        _ = try await queue.submitMetal4(waitingFor: handoff, label: "CopyPrivateToShared") { graph throws(MetalPipelineError) in
            try graph.computePass(label: "BlitCopy") { pass throws(MetalPipelineError) in
                pass.copy(from: privateTarget, to: sharedReadback)
            }
        }

        let readbackPixels = readRGBA16FloatTexels(from: sharedReadback)
        let topTexelOffset = (2 * 16 + 2) * 4
        let bottomTexelOffset = (13 * 16 + 2) * 4
        let topRed = Float(readbackPixels[topTexelOffset])
        let topBlue = Float(readbackPixels[topTexelOffset + 2])
        let bottomRed = Float(readbackPixels[bottomTexelOffset])
        let bottomBlue = Float(readbackPixels[bottomTexelOffset + 2])
        let minPrimary: Float = 0.8
        let maxLeak: Float = 0.1
        let topIsRed = topRed > minPrimary && topBlue < maxLeak
        let bottomIsBlue = bottomBlue > minPrimary && bottomRed < maxLeak
        #expect(topIsRed)
        #expect(bottomIsBlue)

        let flippedBack = try queue.createCGImage(from: scene, bounds: CGRect(x: 0, y: 0, width: 16, height: 16), role: .working)
        expectNoDifference(flippedBack.width, 16)
        expectNoDifference(flippedBack.height, 16)
        let cgPixels = try OffscreenCanvas.rgba8Pixels(from: flippedBack, gamut: .displayP3)
        let cgTop = (2 * 16 + 2) * 4
        let cgBottom = (13 * 16 + 2) * 4
        #expect(cgPixels[cgTop] > cgPixels[cgTop + 2])
        #expect(cgPixels[cgBottom + 2] > cgPixels[cgBottom])

        let roundTrip = try queue.makeTexture(width: 16, height: 16, role: .working, usage: [.shaderRead, .shaderWrite], storageMode: .shared)
        let stagingPixels: [UInt8] = Array(repeatElement([0x11, 0x88, 0xEE, 0xFF] as [UInt8], count: 16 * 16).joined())
        let rgba8Target = try oracle.makeTexture(width: 16, height: 16, pixelFormat: .rgba8Unorm, usage: [.shaderRead, .shaderWrite])
        let uploadTicket = try await queue.stageTile(
            bytes: stagingPixels.span.bytes,
            bytesPerRow: 16 * 4,
            region: MTLRegionMake2D(0, 0, 16, 16),
            to: rgba8Target,
        )
        let resolvedSpace = try queue.colorContract.colorSpace(for: .working)
        let workingSpace = try #require(resolvedSpace)
        let uploaded = try #require(CIImage(mtlTexture: rgba8Target, options: [.colorSpace: workingSpace]))
        _ = try await queue.render(
            uploaded,
            to: roundTrip,
            role: .working,
            waitingFor: uploadTicket,
        )
        let roundTripPixels = readRGBA16FloatTexels(from: roundTrip)
        let tolerance: Float = 0.01
        let rMatches = abs(Float(roundTripPixels[0]) - Float(0x11) / 255) < tolerance
        let gMatches = abs(Float(roundTripPixels[1]) - Float(0x88) / 255) < tolerance
        let bMatches = abs(Float(roundTripPixels[2]) - Float(0xEE) / 255) < tolerance
        let aMatches = abs(Float(roundTripPixels[3]) - 1) < tolerance
        #expect(rMatches)
        #expect(gMatches)
        #expect(bMatches)
        #expect(aMatches)

        let relayEvent = try #require(oracle.device.makeSharedEvent())
        let producer = try #require(queue.classicQueue.makeCommandBuffer())
        producer.encodeSignalEvent(relayEvent, value: 1)
        producer.commit()
        _ = try await queue.submitMetal4(waitingFor: CoreImageHandoff(event: relayEvent, signalValue: 2, waitValue: 1), label: "QueueEventRelay") { _ in }
        expectNoDifference(relayEvent.signaledValue, 2)

        let readback = MetalOracleHarness.readRGBA8Texels(from: rgba8Target)
        expectNoDifference(readback[0], 0x11)
        expectNoDifference(readback[1], 0x88)
        expectNoDifference(readback[2], 0xEE)
        expectNoDifference(readback[3], 0xFF)

        await #expect(throws: DomainError<ImagingReason>.self) {
            _ = try await queue.stageTile(
                bytes: stagingPixels.span.bytes,
                bytesPerRow: 16 * 4,
                region: MTLRegionMake2D(1, 0, 16, 16),
                to: rgba8Target,
            )
        }
        let shortBytes = [UInt8](repeating: 0, count: 8)
        await #expect(throws: DomainError<ImagingReason>.self) {
            _ = try await queue.stageTile(
                bytes: shortBytes.span.bytes,
                bytesPerRow: 16 * 4,
                region: MTLRegionMake2D(0, 0, 16, 16),
                to: rgba8Target,
            )
        }
    }

    @Test
    func createsCVPixelBufferMetalTexturesAndFlushesUnderMemoryPressure() async throws {
        let oracle = try MetalOracleHarness()
        let queue = try ImagingQueue(device: oracle.device, depth: .double)

        let mapped = try await queue.makeMetalTexture(from: makeTestPixelBuffer(), pixelFormat: .bgra8Unorm)
        expectNoDifference(mapped.texture.width, 16)
        expectNoDifference(mapped.texture.height, 16)

        await #expect(throws: DomainError<ImagingReason>.self) {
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

    @Test
    func buildsLanczosPyramidAndCapsEditBakeAt2560InRasterCache() async throws {
        let oracle = try MetalOracleHarness()
        let queue = try ImagingQueue(device: oracle.device, depth: .double)
        let cache = RasterCache()

        let source = CIImage(color: CIColor(red: 0.2, green: 0.6, blue: 0.8, alpha: 1.0))
            .cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64))
        let pyramid = try await cache.buildLanczosPyramid(from: source, identifier: "doc", generation: 1, levels: 70, using: queue)
        expectNoDifference(pyramid.count, 6)
        expectNoDifference(pyramid[0].width, 64)
        expectNoDifference(pyramid[1].width, 32)
        expectNoDifference(pyramid[2].width, 16)
        expectNoDifference(cache.count(in: .lanczosPyramid), 6)

        let huge = CIImage(color: CIColor(red: 0.4, green: 0.4, blue: 0.4, alpha: 1.0))
            .cropped(to: CGRect(x: 0, y: 0, width: 3_200, height: 1_600))
        let baked = try await cache.bakeEdit(huge, identifier: "doc", generation: 2, using: queue)
        expectNoDifference(baked.width, RasterCache.maxEditBakeDimension)
        expectNoDifference(baked.height, 1_280)

        await #expect(throws: DomainError<ImagingReason>.self) {
            _ = try await cache.bakeEdit(CIImage(color: CIColor.red), identifier: "infinite", generation: 1, using: queue)
        }
    }

    @Test
    func validatesProcessorLibrariesBeforeApplyAndCreatesIOSurfaceTextures() throws {
        let oracle = try MetalOracleHarness()
        let queue = try ImagingQueue(device: oracle.device, depth: .double)
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)

        try ImagingQueue.validateProcessorLibrary(library, requiredFunctions: ["blur_karis_downsample", "clear_glass_effect"])
        #expect(throws: DomainError<ImagingReason>.self) {
            try ImagingQueue.validateProcessorLibrary(library, requiredFunctions: ["missing_ci_kernel"])
        }

        let properties: [CFString: Int] = [
            kIOSurfaceWidth: 8,
            kIOSurfaceHeight: 8,
            kIOSurfaceBytesPerElement: 8,
            kIOSurfacePixelFormat: Int(kCVPixelFormatType_64RGBAHalf),
        ]
        let createdSurface = IOSurfaceCreate(properties as CFDictionary)
        let surface = try #require(createdSurface)
        let surfaceTexture = try queue.makeTexture(from: surface, pixelFormat: .rgba16Float)
        expectNoDifference(surfaceTexture.width, 8)
        expectNoDifference(surfaceTexture.height, 8)
    }

    // --- [FIXTURES]

    private func makeTestPixelBuffer() throws -> sending CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]
        let status = unsafe CVPixelBufferCreate(
            kCFAllocatorDefault,
            16,
            16,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &pixelBuffer,
        )
        expectNoDifference(status, kCVReturnSuccess)
        return try #require(pixelBuffer)
    }

    private func readRGBA16FloatTexels(from texture: any MTLTexture) -> [Float16] {
        let width = texture.width
        let height = texture.height
        let bytesPerRow = width * 4 * MemoryLayout<Float16>.stride
        var output = [Float16](repeating: 0, count: width * height * 4)
        output.withUnsafeMutableBytes { destination in
            if let base = destination.baseAddress {
                unsafe texture.getBytes(
                    base,
                    bytesPerRow: bytesPerRow,
                    from: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0,
                )
            }
        }
        return output
    }
}
