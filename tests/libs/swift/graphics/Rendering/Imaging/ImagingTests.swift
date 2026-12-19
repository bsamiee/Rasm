internal import CoreGraphics
internal import CoreImage
internal import CoreImage.CIFilterBuiltins
internal import CustomDump
internal import Foundation
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing
internal import UniformTypeIdentifiers

// --- [SUITES] --------------------------------------------------------------------------

struct ImagingUnitTests {
    @Test func configuresDrawableAndMapsHighlightsToRequestedHeadroom() throws {
        let sdr = PixelContract.sdr
        let edr = PixelContract(dynamicRange: .edr(headroom: 4.0), prefersDisplayP3: false)

        let invalidHeadrooms: [Float] = [.nan, .infinity, -5.0, 0.25]
        invalidHeadrooms.forEach { invalidHeadroom in
            let clamped = PixelContract(dynamicRange: .edr(headroom: invalidHeadroom))
            expectNoDifference(clamped.dynamicRange.effectiveHeadroom, 1.0)
        }
        var pixel = SIMD4<UInt8>.zero
        try withUnsafeMutablePointer(to: &pixel) { address in
            let destination = unsafe CIRenderDestination(bitmapData: address, width: 1, height: 1, bytesPerRow: MemoryLayout<SIMD4<UInt8>>.stride, format: .RGBA8)
            try sdr.configureDestination(destination, for: .drawable)
            expectNoDifference(destination.colorSpace?.name, CGColorSpace.displayP3)
            #expect(destination.isFlipped && destination.isDithered && destination.isClamped)
            expectNoDifference(destination.alphaMode, .premultiplied)
            try edr.configureDestination(destination, for: .drawable)
            expectNoDifference(destination.colorSpace?.name, CGColorSpace.extendedLinearSRGB)
            #expect(!destination.isClamped && !destination.isDithered)
            try edr.configureDestination(destination, for: .mask)
            expectNoDifference(destination.colorSpace, nil)
            expectNoDifference(destination.alphaMode, .none)
        }

        let resolvedSpace = try edr.colorSpace(for: .working)
        let space = try #require(resolvedSpace)
        let overbrightColor = try #require(CIColor(red: 8.0, green: 2.0, blue: 1.5, alpha: 1.0, colorSpace: space))
        let overbright = CIImage(color: overbrightColor).cropped(to: CGRect(x: 0, y: 0, width: 2, height: 2))
        let normalized = edr.normalizedHDRImage(overbright, peakHeadroom: 3.0)
        let dithered = sdr.applySubLSBDithering(to: normalized, bitDepth: 10)
        expectNoDifference(dithered.extent, overbright.extent)

        let untagged = overbright.settingContentHeadroom(0)
        #expect(throws: RenderingError(.unmet(.headroom(1...Float.greatestFiniteMagnitude)))) { _ = try edr.mapHighlights(untagged, using: .compress()) }
        let tagged = overbright.settingContentHeadroom(8)
        let compressed = try edr.mapHighlights(tagged, using: .compress(peakHeadroom: 3))
        let reference = CIFilter.toneMapHeadroom()
        reference.inputImage = overbright
        reference.sourceHeadroom = 8
        reference.targetHeadroom = 3
        let expected = try #require(reference.outputImage)
        let context = CIContext(options: [.useSoftwareRenderer: true, .workingColorSpace: space, .cacheIntermediates: false])
        let pixelBounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        let pixels = [normalized, compressed, expected].map { image in
            var rgba = SIMD4<Float>.zero
            unsafe context.render(image, toBitmap: &rgba, rowBytes: MemoryLayout<SIMD4<Float>>.size, bounds: pixelBounds, format: .RGBAf, colorSpace: space)
            return rgba
        }
        let excess = pixels[0] - SIMD4(3, 2, 1.5, 1)
        #expect(excess.max() < 0.05 && excess.min() > -0.05)
        let delta = pixels[1] - pixels[2]
        #expect(delta.max() < 0.05 && delta.min() > -0.05)
    }

    @Test func storesMergesAndCropsSparse256x256RasterSnapshots() throws {
        var snapshot = try RasterSnapshot(pixelWidth: 1_024, pixelHeight: 1_024)
        let tileData = Data(repeating: 0xAB, count: 128)
        let originTile = TileCoordinate(x: 0, y: 0)
        let farTile = TileCoordinate(x: 3, y: 2)
        snapshot = try snapshot.applying([originTile: .replace(tileData), farTile: .replace(Data(repeating: 0xCD, count: 64))])
        expectNoDifference(snapshot.storedTileCount, 2)
        expectNoDifference(Set(snapshot.dirtyCoordinates), [originTile, farTile])
        expectNoDifference(snapshot.tile(at: originTile), tileData)

        let replacement = Data((0..<64).map { value in UInt8(value) })
        let delta = try RasterSnapshot(pixelWidth: 1_024, pixelHeight: 1_024, tiles: [farTile: replacement])
        let merged = try snapshot.merging(delta)
        expectNoDifference(merged.tile(at: farTile), replacement)

        let cropped = merged.cropped(to: CGRect(x: 0, y: 0, width: 256, height: 256))
        expectNoDifference(cropped.storedTileCount, 1)
        expectNoDifference(cropped.tile(at: originTile), tileData)
        expectNoDifference(cropped.tile(at: farTile), nil)

        let rebased = merged.cropped(to: CGRect(x: 768, y: 512, width: 512, height: 256))
        expectNoDifference(rebased.pixelWidth, 256)
        expectNoDifference(rebased.pixelHeight, 256)
        expectNoDifference(rebased.dirtyCoordinates, [originTile])
        expectNoDifference(rebased.tile(at: originTile), replacement)

        let unaligned = merged.cropped(to: CGRect(x: 770, y: 512, width: 3, height: 1))
        expectNoDifference(unaligned.pixelWidth, 3)
        expectNoDifference(unaligned.tile(at: originTile), Data(replacement[8..<20]))

        expectNoDifference(merged.cropped(to: .null).storedTileCount, 0)
        expectNoDifference(merged.cropped(to: .infinite).storedTileCount, 0)

        snapshot = try snapshot.applying([farTile: .clear])
        expectNoDifference(snapshot.storedTileCount, 1)

        let maxTileBytes = RasterSnapshot.tileDimension * RasterSnapshot.tileDimension * 4
        let oversized = Data(repeating: 1, count: maxTileBytes + 1)
        #expect(throws: RenderingError(.unmet(.capacity(maxTileBytes + 1, limit: maxTileBytes)))) { _ = try snapshot.applying([originTile: .replace(oversized)]) }
    }

    @Test(.temporaryDirectory) func decodesThumbnailsAndReadsPropertiesWithoutFullDecode() async throws {
        let sourceImage = try CGImage.grayscaleBands(8, width: 256, height: 256, colorSpace: CGColorSpace.displayP3)
        let pngData = try sourceImage.encodedData(as: .png)

        let dataSource = ImageThumbnail.data(pngData)
        let properties = try dataSource.properties()
        expectNoDifference(properties.pixelWidth, 256)
        expectNoDifference(properties.pixelHeight, 256)

        let thumbnail = try await dataSource.decode(maximumPixelDimension: 64)
        expectNoDifference(max(thumbnail.width, thumbnail.height), 64)

        let directory = try #require(TemporaryDirectory.current)
        let url = directory.appending(path: "bands.png")
        try pngData.write(to: url)
        let fileSource = ImageThumbnail.file(url)
        let fileThumb = try await fileSource.decode(maximumPixelDimension: 32)
        expectNoDifference(max(fileThumb.width, fileThumb.height), 32)

        await #expect(throws: RenderingError.self) { _ = try await dataSource.decode(maximumPixelDimension: 0) }
        await #expect(throws: RenderingError.self) { _ = try await ImageThumbnail.data(Data([0, 1, 2, 3])).decode(maximumPixelDimension: 32) }
        #expect(throws: RenderingError.self) { _ = try ImageThumbnail.data(Data()).properties() }
        let remoteURL = try #require(URL(string: "https://example.com/image.png"))
        #expect(throws: RenderingError.self) { _ = try ImageThumbnail.file(remoteURL).properties() }

        let (entered, markEntered) = AsyncStream<Void>.makeStream()
        let (release, markRelease) = AsyncStream<Void>.makeStream()
        let cancelledTask = Task { () async throws -> CGImage in
            markEntered.yield()
            markEntered.finish()
            _ = await release.first { _ in true }
            return try await dataSource.decode(maximumPixelDimension: 32)
        }
        _ = await entered.first { _ in true }
        cancelledTask.cancel()
        markRelease.yield()
        markRelease.finish()
        await #expect(throws: RenderingError(.cancelled)) { _ = try await cancelledTask.value }
    }

    @Test func extractsVariableCountImagePaletteWithDominantAndDistinctAccents() async throws {
        let extent = CGRect(x: 0, y: 0, width: 32, height: 32)
        let leftHalf = CIImage(color: CIColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1.0)).cropped(to: CGRect(x: 0, y: 0, width: 24, height: 32))
        let rightStrip = CIImage(color: CIColor(red: 0.05, green: 0.3, blue: 0.95, alpha: 1.0)).cropped(to: CGRect(x: 24, y: 0, width: 8, height: 32))
        let composed = rightStrip.composited(over: leftHalf).cropped(to: extent)

        let single = try #require(try ImagePalette.extract(from: composed, count: 1))
        expectNoDifference(single.swatches.count, 1)

        let extractedMulti = try ImagePalette.extract(from: composed, count: 4)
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
        let partialPalette = try #require(try ImagePalette.extract(from: partial, count: 3))
        #expect(partialPalette.dominant.linearRGB.y > partialPalette.dominant.linearRGB.x)

        let linearSpace = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let translucentColor = try #require(CIColor(red: 0.2, green: 0.8, blue: 0.4, alpha: 0.5, colorSpace: linearSpace))
        let translucent = CIImage(color: translucentColor).cropped(to: extent)
        let straightPalette = try #require(try ImagePalette.extract(from: translucent, count: 3))
        let premultipliedContext = CIContext(options: [.useSoftwareRenderer: true, .workingColorSpace: linearSpace])
        let customPalette = try #require(try ImagePalette.extract(from: translucent, count: 3, context: premultipliedContext))
        let straightMatches = abs(straightPalette.dominant.linearRGB.y - 0.8) < 0.03
        let customMatches = abs(customPalette.dominant.linearRGB.y - straightPalette.dominant.linearRGB.y) < 0.03
        #expect(straightMatches)
        #expect(customMatches)

        let transparent = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: extent)
        expectNoDifference(try ImagePalette.extract(from: transparent), nil)
        expectNoDifference(try ImagePalette.extract(from: CIImage.empty()), nil)
        #expect(throws: RenderingError.self) { _ = try ImagePalette.extract(from: CIImage(color: CIColor.red)) }

        let bandData = try CGImage.grayscaleBands(4, width: 32, height: 32).encodedData(as: .png)
        let thumbPalette = try await ImagePalette.extract(from: .data(bandData), count: 3)
        #expect(thumbPalette != nil)

        let darkSwatch = ImagePalette.Swatch(linearRGB: SIMD3<Float>(0.02, 0.02, 0.02), weight: 1)
        let brightSwatch = ImagePalette.Swatch(linearRGB: SIMD3<Float>(0.9, 0.9, 0.9), weight: 1)
        expectNoDifference(darkSwatch.prefersLightForeground, true)
        expectNoDifference(brightSwatch.prefersLightForeground, false)
        #expect(brightSwatch.cgColor != nil)
    }

    @Test(.temporaryDirectory) func streamsBoundedMultiStripMmapExportForRGBA8AndRGBA16FloatAndCleansUpOnFailure() async throws {
        func expectSimilar(_ actual: RGBA8Raster, _ expected: RGBA8Raster, sourceLocation: SourceLocation = #Testing::sourceLocation) {
            let actualSize = SIMD2(actual.width, actual.height)
            let expectedSize = SIMD2(expected.width, expected.height)
            #expect(actualSize == expectedSize, sourceLocation: sourceLocation)
            let matches = zip(actual.pixels, expected.pixels).allSatisfy { measured, reference in measured.maximumDifference(from: reference) <= 2 }
            #expect(matches, sourceLocation: sourceLocation)
        }

        let width = 64
        let height = 513
        let topHalf = CIImage(color: CIColor(red: 0.85, green: 0.15, blue: 0.15, alpha: 1.0)).cropped(to: CGRect(x: 0, y: 256, width: width, height: 257))
        let bottomHalf = CIImage(color: CIColor(red: 0.1, green: 0.2, blue: 0.85, alpha: 1.0)).cropped(to: CGRect(x: 0, y: 0, width: width, height: 256))
        let multiStripImage = topHalf.composited(over: bottomHalf)
        let revision = try RasterRevision(multiStripImage)

        let directory = try #require(TemporaryDirectory.current)
        let pngURL = directory.appending(path: "streamed.png")
        try ImageStreamExporter.export(revision, to: pngURL, layout: .rgba8, maximumStripBytes: width * StreamingPixelLayout.rgba8.bytesPerPixel * 64)
        let pngProps = try ImageThumbnail.file(pngURL).properties()
        expectNoDifference(pngProps.pixelWidth, width)
        expectNoDifference(pngProps.pixelHeight, height)

        let decodedPNG = try await ImageThumbnail.file(pngURL).decode(maximumPixelDimension: height)
        let pixels = try decodedPNG.premultipliedRGBA8(in: CGColorSpace.displayP3)
        try #require(pixels.width == width && pixels.height == height)
        let preview = try await revision.preview(maximumPixelDimension: height)
        let previewPixels = try preview.premultipliedRGBA8(in: CGColorSpace.displayP3)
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
        try ImageStreamExporter.export(translucentRevision, to: defaultURL)
        try ImageStreamExporter.export(translucentRevision, to: customURL, context: unpremultipliedContext)
        let defaultImage = try await ImageThumbnail.file(defaultURL).decode(maximumPixelDimension: 8)
        let customImage = try await ImageThumbnail.file(customURL).decode(maximumPixelDimension: 8)
        let defaultPixels = try defaultImage.premultipliedRGBA8(in: CGColorSpace.displayP3)
        let customPixels = try customImage.premultipliedRGBA8(in: CGColorSpace.displayP3)
        expectNoDifference(customPixels.snapped(to: defaultPixels, within: 2), defaultPixels)

        let tiffURL = directory.appending(path: "streamed-hdr.tiff")
        try ImageStreamExporter.export(revision, to: tiffURL, region: CGRect(x: 0, y: 0, width: 32, height: 300), layout: .rgba16Float)
        let tiffProps = try ImageThumbnail.file(tiffURL).properties()
        expectNoDifference(tiffProps.pixelWidth, 32)
        expectNoDifference(tiffProps.pixelHeight, 300)

        #expect(throws: RenderingError.self) { try ImageStreamExporter.export(RasterRevision(CIImage.empty()), to: directory.appending(path: "empty.png")) }
        #expect(throws: RenderingError.self) { try ImageStreamExporter.export(RasterRevision(CIImage(color: CIColor.red)), to: directory.appending(path: "infinite.png")) }
        #expect(throws: RenderingError.self) { try ImageStreamExporter.export(revision, to: directory.appending(path: "missing-dir/out.png")) }
        #expect(throws: RenderingError.self) { try ImageStreamExporter.export(revision, to: directory.appending(path: "bad.txt")) }
        #expect(throws: RenderingError.self) { _ = try decodedPNG.encodedData(as: .plainText) }

        let remoteURL = try #require(URL(string: "https://example.com/export.png"))
        #expect(throws: RenderingError.self) { try ImageStreamExporter.export(revision, to: remoteURL) }

        let outputs = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        expectNoDifference(Set(outputs.map(\.lastPathComponent)), Set([pngURL, defaultURL, customURL, tiffURL].map(\.lastPathComponent)))
    }

    @Test(.tags(.metal), .metal4) func presentsOnlyTheSideLeftOfTheHalfPlaneEdge() async throws {
        let device = try MetalDevice.current
        let renderer = try Renderer.shared(for: device)
        let source = try device.makeTexture(width: 4, height: 2, usage: .shaderRead) { _, _ in SIMD4<UInt8>(255, 0, 0, 255) }
        let output = try device.makeTexture(width: source.width, height: source.height)
        let present = try ImagePresentation(halfPlane: HalfPlane(start: SIMD2(0.5, 0), end: SIMD2(0.5, 1))).pass(source, into: output)
        _ = try await renderer.run([present])
        expectNoDifference(try output.texel(0, 0), SIMD4<UInt8>(0, 0, 0, 0))
        expectNoDifference(try output.texel(3, 1), SIMD4<UInt8>(255, 0, 0, 255))
    }

    @Test(.tags(.metal), .metal4) func evictsStaleTexturesAndRetainsPinnedEdits() throws {
        let device = try MetalDevice.current
        let texture = try device.makeTexture(width: 8, height: 8, usage: .shaderRead, storageMode: .private)
        let clock = ScheduledClock()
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

    @Test(.tags(.metal), .metal4) func invalidatedPreparationCompletesForBothWaitersWithoutPublishing() async throws {
        let device = try MetalDevice.current
        let texture = try device.makeTexture(width: 8, height: 8, usage: .shaderRead, storageMode: .private)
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
        let coalesced = Task.immediate { try await cache.prepare(raceKey) { () async throws(RenderingError) in throw RenderingError(.renderFailed(nil)) }.width }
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
}
