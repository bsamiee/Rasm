internal import CoreGraphics
internal import CoreImage
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing
internal import UniformTypeIdentifiers

// --- [TESTS] ---------------------------------------------------------------------------

struct ImagingUnitTests {
    @Test(.gpu) func presentsOnlyTheSideLeftOfTheHalfPlaneEdge() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer.shared(for: device)
        let source = try device.texture(.rgba8, 4, 2) { _, _ in SIMD4<UInt8>(255, 0, 0, 255) }
        let output = try device.output(.rgba8, source.width, source.height)
        let present = try ImagePresentation(halfPlane: HalfPlane(start: SIMD2(0.5, 0), end: SIMD2(0.5, 1))).pass(source, into: output)
        _ = try await renderer.run([present])
        expectNoDifference(try output.raster(.rgba8)[0, 0], SIMD4<UInt8>(0, 0, 0, 0))
        expectNoDifference(try output.raster(.rgba8)[3, 1], SIMD4<UInt8>(255, 0, 0, 255))
    }

    @Test(.gpu) func evictsStaleTexturesAndRetainsPinnedEdits() throws {
        let device = try GPU.current.device
        let texture = try device.output(.rgba8, 8, 8, storage: .private)
        let clock = HeldClock()
        let policy = RasterCache.Configuration(frameTTL: 3, idleDuration: .seconds(4), maxEntriesPerTier: 2)
        let cache = RasterCache(configuration: policy, clock: clock)
        let pixels = CIImage(color: .clear).cropped(to: CGRect(x: 0, y: 0, width: texture.width, height: texture.height))
        let revisionA = try RasterRevision(pixels)
        let revisionD = try RasterRevision(pixels)
        let keyA = RasterCacheKey(tier: .editBake, revision: revisionA, on: device)
        let keyB = RasterCacheKey(tier: .editBake, revision: try RasterRevision(pixels), on: device)
        let keyC = RasterCacheKey(tier: .editBake, revision: try RasterRevision(pixels), on: device)
        let keyD = RasterCacheKey(tier: .editBake, revision: revisionD, on: device)
        try cache.store(texture, for: keyA)
        try cache.store(texture, for: keyB)
        #expect(cache.texture(for: keyA) != nil)
        try cache.store(texture, for: keyC)
        let evictedB = cache.texture(for: keyB) == nil
        #expect(evictedB)
        #expect(cache.texture(for: keyA) != nil)
        try cache.store(texture, for: keyA)
        try cache.store(texture, for: keyD)
        let evictedC = cache.texture(for: keyC) == nil
        #expect(evictedC)
        #expect(cache.texture(for: keyA) != nil)
        cache.invalidate(revisionA)
        cache.invalidate(revisionD)
        expectNoDifference(cache.count, 0)

        let viewportKey = RasterCacheKey(tier: .viewportLayer, revision: revisionA, on: device)
        let cropKey = RasterCacheKey(tier: .postCrop, revision: revisionA, on: device)
        try cache.store(texture, for: keyA, pinned: true)
        try cache.store(texture, for: viewportKey)
        try cache.store(texture, for: cropKey)
        expectNoDifference(cache.count, 3)
        expectNoDifference(cache.applyMemoryPressure(.warning), 2)
        expectNoDifference(cache.count, 1)

        try cache.store(texture, for: viewportKey)
        (1..<policy.frameTTL).forEach { _ in cache.advanceFrame() }
        #expect(cache.texture(for: viewportKey) != nil)
        (1..<policy.frameTTL).forEach { _ in cache.advanceFrame() }
        expectNoDifference(cache.count(in: .viewportLayer), 1)
        expectNoDifference(cache.advanceFrame(), 1)
        expectNoDifference(cache.count(in: .viewportLayer), 0)

        try cache.store(texture, for: cropKey)
        clock.advance(by: policy.idleDuration - .nanoseconds(1))
        expectNoDifference(cache.sweepExpired(), 0)
        clock.advance(by: .nanoseconds(1))
        expectNoDifference(cache.sweepExpired(), 1)

        try cache.store(texture, for: viewportKey)
        expectNoDifference(cache.applyMemoryPressure(.critical), 1)
        #expect(cache.texture(for: keyA) != nil)

        let maxTTLCache = RasterCache(configuration: .init(frameTTL: .max), clock: clock)
        try maxTTLCache.store(texture, for: viewportKey)
        expectNoDifference(maxTTLCache.advanceFrame(), 0)
    }

    @Test(.gpu) func invalidatedPreparationCompletesForBothWaitersWithoutPublishing() async throws {
        let device = try GPU.current.device
        let texture = try device.output(.rgba8, 8, 8, storage: .private)
        let cache = RasterCache()
        let raceRevision = try RasterRevision(CIImage(color: .clear).cropped(to: CGRect(x: 0, y: 0, width: texture.width, height: texture.height)))
        let raceKey = RasterCacheKey(tier: .viewportLayer, revision: raceRevision, on: device)
        let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()
        let prepareTask = Task.immediate { () async throws -> Int in
            let committed = try await cache.prepare(raceKey) { () async throws(RenderingError) in
                _ = await releaseStream.first { _ in true }
                return texture
            }
            return committed.width
        }
        let coalesced = Task.immediate { try await cache.prepare(raceKey) { () async throws(RenderingError) in throw RenderingError.renderFailed(nil) }.width }
        cache.invalidate(raceRevision)
        releaseContinuation.yield()
        releaseContinuation.finish()
        let preparedWidth = try await prepareTask.value
        let coalescedWidth = try await coalesced.value
        expectNoDifference(preparedWidth, texture.width)
        expectNoDifference(coalescedWidth, texture.width)
        let cleared = cache.texture(for: raceKey) == nil
        #expect(cleared)

        let (stream, continuation) = AsyncStream<MemoryPressure>.makeStream()
        try cache.store(texture, for: raceKey)
        let pressureTask = cache.observePressure(stream)
        continuation.yield(.warning)
        continuation.finish()
        await pressureTask.value
        expectNoDifference(cache.count(in: .viewportLayer), 0)
        cache.stopObservingPressure()
    }

    @Test func extractsVariableCountImagePaletteWithDominantAndDistinctAccents() async throws {
        let extent = CGRect(x: 0, y: 0, width: 32, height: 32)
        let leftHalf = CIImage(color: CIColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1.0)).cropped(to: CGRect(x: 0, y: 0, width: 24, height: 32))
        let rightStrip = CIImage(color: CIColor(red: 0.05, green: 0.3, blue: 0.95, alpha: 1.0)).cropped(to: CGRect(x: 24, y: 0, width: 8, height: 32))
        let composed = rightStrip.composited(over: leftHalf).cropped(to: extent)

        let single = try #require(try await ImagePalette.extract(from: composed, count: 1))
        expectNoDifference(single.swatches.count, 1)

        let extractedMulti = try await ImagePalette.extract(from: composed, count: 4)
        let multi = try #require(extractedMulti)
        let swatchCount = multi.swatches.count
        let minimumSwatches = 2
        let accentWeight = multi.accent.weight
        let zeroWeight: Float = 0
        #expect(swatchCount >= minimumSwatches)
        #expect(multi.dominant.linearRGB.x > multi.dominant.linearRGB.z)
        #expect(accentWeight > zeroWeight)

        let partial = CIImage(color: CIColor(red: 0.1, green: 0.8, blue: 0.2, alpha: 1.0)).cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16)).composited(
            over: CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: extent))
        let partialPalette = try #require(try await ImagePalette.extract(from: partial, count: 3))
        #expect(partialPalette.dominant.linearRGB.y > partialPalette.dominant.linearRGB.x)

        let linearSpace = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let translucentColor = try #require(CIColor(red: 0.2, green: 0.8, blue: 0.4, alpha: 0.5, colorSpace: linearSpace))
        let translucent = CIImage(color: translucentColor).cropped(to: extent)
        let straightPalette = try #require(try await ImagePalette.extract(from: translucent, count: 3))
        let premultipliedContext = CIContext(options: [.useSoftwareRenderer: true, .workingColorSpace: linearSpace])
        let customPalette = try #require(try await ImagePalette.extract(from: translucent, count: 3, context: premultipliedContext))
        let straightMatches = abs(straightPalette.dominant.linearRGB.y - 0.8) < 0.03
        let customMatches = abs(customPalette.dominant.linearRGB.y - straightPalette.dominant.linearRGB.y) < 0.03
        #expect(straightMatches)
        #expect(customMatches)

        let transparent = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: extent)
        expectNoDifference(try await ImagePalette.extract(from: transparent), nil)
        expectNoDifference(try await ImagePalette.extract(from: CIImage.empty()), nil)
        await #expect(throws: RenderingError.self) { _ = try await ImagePalette.extract(from: CIImage(color: CIColor.red)) }

        let bandData = try CGImage.drawn(width: 32, height: 32) { context in
            (0..<4).forEach { band in
                context.setFillColor(gray: CGFloat(band) / 3, alpha: 1)
                context.fill(CGRect(x: 0, y: band * 8, width: 32, height: 8))
            }
        }.encodedData(as: .png)
        let thumbPalette = try await ImagePalette.extract(from: .data(bandData), count: 3)
        #expect(thumbPalette != nil)

        let darkSwatch = ImagePalette.Swatch(linearRGB: SIMD3<Float>(0.02, 0.02, 0.02), weight: 1)
        let brightSwatch = ImagePalette.Swatch(linearRGB: SIMD3<Float>(0.9, 0.9, 0.9), weight: 1)
        expectNoDifference(darkSwatch.prefersLightForeground, true)
        expectNoDifference(brightSwatch.prefersLightForeground, false)
        #expect(brightSwatch.cgColor != nil)
    }

    @Test(.temporaryFolder) func keepsAColorOutsideSRGBWhereNobodyAskedForAConversion() async throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let red = try #require(CIColor(red: 1, green: 0, blue: 0, colorSpace: space))
        let revision = try RasterRevision(CIImage(color: red).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8)))
        let url = try TemporaryFolder.current.url.appending(path: "red.png")
        try await ImageStreamExporter.export(revision, to: url, colorSpace: space)
        let exported = try await ImageThumbnail.file(url).decode(maximumPixelDimension: 8)
        let encoded = try await ImageThumbnail.data(exported.encodedData()).decode(maximumPixelDimension: 8)
        expectNoDifference([exported, encoded].map { image in image.colorSpace?.name as String? }, [CGColorSpace.displayP3 as String, CGColorSpace.displayP3 as String])
        expectNoDifference(try [exported, encoded].map { image in try Raster(image, in: CGColorSpace.displayP3)[4, 4] }, [SIMD4(255, 0, 0, 255), SIMD4(255, 0, 0, 255)])
    }

    @Test(.temporaryFolder) func streamsBoundedMultiStripMmapExportForRGBA8AndRGBA16FloatAndCleansUpOnFailure() async throws {
        let width = 64
        let height = 513
        let topHalf = CIImage(color: CIColor(red: 0.85, green: 0.15, blue: 0.15, alpha: 1.0)).cropped(to: CGRect(x: 0, y: 256, width: width, height: 257))
        let bottomHalf = CIImage(color: CIColor(red: 0.1, green: 0.2, blue: 0.85, alpha: 1.0)).cropped(to: CGRect(x: 0, y: 0, width: width, height: 256))
        let multiStripImage = topHalf.composited(over: bottomHalf)
        let revision = try RasterRevision(multiStripImage)

        let directory = try TemporaryFolder.current.url
        let pngURL = directory.appending(path: "streamed.png")
        try await ImageStreamExporter.export(revision, to: pngURL, layout: .rgba8, maximumStripBytes: width * StreamingPixelLayout.rgba8.bytesPerPixel * 64)
        let pngProps = try ImageThumbnail.file(pngURL).properties()
        expectNoDifference(pngProps.pixelWidth, width)
        expectNoDifference(pngProps.pixelHeight, height)

        let decodedPNG = try await ImageThumbnail.file(pngURL).decode(maximumPixelDimension: height)
        let pixels = try Raster(decodedPNG, in: CGColorSpace.displayP3)
        try #require(pixels.width == width && pixels.height == height)
        let preview = try await revision.preview(maximumPixelDimension: height)
        let previewPixels = try Raster(preview, in: CGColorSpace.displayP3)
        let top = pixels[10, 10]
        let bottom = pixels[10, pixels.height - 10]
        #expect(top.x > top.z)
        #expect(bottom.z > bottom.x)
        expectNoDifference(pixels.snapped(to: previewPixels, within: 2), previewPixels)

        let translucent = CIImage(color: CIColor(red: 0.8, green: 0.2, blue: 0.1, alpha: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))
        let translucentRevision = try RasterRevision(translucent)
        let defaultURL = directory.appending(path: "premultiplied.png")
        let customURL = directory.appending(path: "unpremultiplied-context.png")
        let linearP3 = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        let unpremultipliedContext = CIContext(options: [.useSoftwareRenderer: true, .workingColorSpace: linearP3, .outputPremultiplied: false])
        try await ImageStreamExporter.export(translucentRevision, to: defaultURL)
        try await ImageStreamExporter.export(translucentRevision, to: customURL, context: unpremultipliedContext)
        let defaultImage = try await ImageThumbnail.file(defaultURL).decode(maximumPixelDimension: 8)
        let customImage = try await ImageThumbnail.file(customURL).decode(maximumPixelDimension: 8)
        let defaultPixels = try Raster(defaultImage, in: CGColorSpace.displayP3)
        let customPixels = try Raster(customImage, in: CGColorSpace.displayP3)
        expectNoDifference(customPixels.snapped(to: defaultPixels, within: 2), defaultPixels)

        let tiffURL = directory.appending(path: "streamed-hdr.tiff")
        try await ImageStreamExporter.export(revision, to: tiffURL, region: CGRect(x: 0, y: 0, width: 32, height: 300), layout: .rgba16Float)
        let tiffProps = try ImageThumbnail.file(tiffURL).properties()
        expectNoDifference(tiffProps.pixelWidth, 32)
        expectNoDifference(tiffProps.pixelHeight, 300)

        await #expect(throws: RenderingError.self) { try await ImageStreamExporter.export(RasterRevision(CIImage.empty()), to: directory.appending(path: "empty.png")) }
        await #expect(throws: RenderingError.self) { try await ImageStreamExporter.export(RasterRevision(CIImage(color: CIColor.red)), to: directory.appending(path: "infinite.png")) }
        await #expect(throws: RenderingError.self) { try await ImageStreamExporter.export(revision, to: directory.appending(path: "missing-dir/out.png")) }
        await #expect(throws: RenderingError.self) { try await ImageStreamExporter.export(revision, to: directory.appending(path: "bad.txt")) }
        let crowded = directory.appending(path: "crowded.png")
        await #expect(throws: RenderingError.self) { try await ImageStreamExporter.export(revision, to: crowded, within: PixelBudget(bytes: 1_000)) }
        #expect(!FileManager.default.fileExists(atPath: crowded.path))
        #expect(throws: RenderingError.self) { _ = try decodedPNG.encodedData(as: .plainText) }

        let remoteURL = try #require(URL(string: "https://example.com/export.png"))
        await #expect(throws: RenderingError.self) { try await ImageStreamExporter.export(revision, to: remoteURL) }

        let outputs = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        expectNoDifference(Set(outputs.map(\.lastPathComponent)), Set([pngURL, defaultURL, customURL, tiffURL].map(\.lastPathComponent)))
    }
}
