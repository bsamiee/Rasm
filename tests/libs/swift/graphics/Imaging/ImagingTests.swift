internal import Clocks
internal import CoreGraphics
internal import CoreImage
internal import CustomDump
internal import Errors
internal import Foundation
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing
internal import UniformTypeIdentifiers

// --- [SUITES] --------------------------------------------------------------------------

@Suite
struct ImagingUnitTests {
    @Test
    func derivesDualModeFourRoleColorContractsAndNormalizesHDR() throws {
        let sdr = ColorContract.sdr
        expectNoDifference(sdr.pixelFormat(for: .working), .rgba16Float)
        expectNoDifference(sdr.pixelFormat(for: .intermediate), .rgba16Float)
        expectNoDifference(sdr.pixelFormat(for: .drawable), .bgr10a2Unorm)
        expectNoDifference(sdr.pixelFormat(for: .mask), .r8Unorm)
        expectNoDifference(sdr.ciFormat(for: .drawable), .RGB10)
        expectNoDifference(sdr.alphaMode(for: .mask), .none)
        expectNoDifference(sdr.alphaMode(for: .drawable), .premultiplied)
        expectNoDifference(sdr.colorSpaceName(for: .mask), nil)
        expectNoDifference(sdr.colorSpaceName(for: .drawable), CGColorSpace.displayP3)

        let edr = ColorContract(dynamicRange: .edr(headroom: 4.0), prefersDisplayP3: false)
        expectNoDifference(edr.pixelFormat(for: .drawable), .rgba16Float)
        expectNoDifference(edr.ciFormat(for: .drawable), .RGBAh)
        expectNoDifference(edr.colorSpaceName(for: .working), CGColorSpace.extendedLinearSRGB)
        expectNoDifference(edr.colorSpaceName(for: .drawable), CGColorSpace.extendedLinearSRGB)

        for invalidHeadroom: Float in [.nan, .infinity, -5.0, 0.25] {
            let clamped = ColorContract(dynamicRange: .edr(headroom: invalidHeadroom))
            expectNoDifference(clamped.dynamicRange.effectiveHeadroom, 1.0)
        }
        for role in ColorRole.allCases {
            _ = try sdr.colorSpace(for: role)
            _ = try edr.colorSpace(for: role)
        }

        var pixel = [UInt8](repeating: 0, count: 16)
        try pixel.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else {
                Issue.record("Expected non-nil staging buffer base address")
                return
            }
            let destination = unsafe CIRenderDestination(bitmapData: base, width: 2, height: 2, bytesPerRow: 8, format: .RGBA8)
            try sdr.configureDestination(destination, for: .drawable, dithered: true)
            expectNoDifference(destination.isFlipped, true)
            expectNoDifference(destination.isDithered, true)
            expectNoDifference(destination.isClamped, true)
            expectNoDifference(destination.alphaMode, .premultiplied)
        }

        let resolvedSpace = try edr.colorSpace(for: .working)
        let space = try #require(resolvedSpace)
        let overbrightColor = try #require(CIColor(red: 8.0, green: 2.0, blue: 1.5, alpha: 1.0, colorSpace: space))
        let overbright = CIImage(color: overbrightColor)
            .cropped(to: CGRect(x: 0, y: 0, width: 2, height: 2))
        let normalized = edr.normalizedHDRImage(overbright, peakHeadroom: 3.0)
        let dithered = sdr.applySubLSBDithering(to: normalized, bitDepth: 10)
        expectNoDifference(dithered.extent, overbright.extent)

        let context = CIContext(options: [.workingColorSpace: space, .cacheIntermediates: false])
        var rgba = [Float](repeating: 0, count: 4)
        rgba.withUnsafeMutableBytes { buffer in
            if let base = buffer.baseAddress {
                unsafe context.render(normalized, toBitmap: base, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: space)
            }
        }
        let deltaR: Float = abs(rgba[0] - 3.0)
        let deltaG: Float = abs(rgba[1] - 2.0)
        let deltaB: Float = abs(rgba[2] - 1.5)
        let tolerance: Float = 0.05
        #expect(deltaR < tolerance)
        #expect(deltaG < tolerance)
        #expect(deltaB < tolerance)
    }

    @Test
    func storesMergesAndCropsSparse256x256RasterSnapshots() throws {
        var snapshot = RasterSnapshot(pixelWidth: 1_024, pixelHeight: 1_024)
        let tileData = Data(repeating: 0xAB, count: 128)
        let originTile = TileCoordinate(x: 0, y: 0)
        let farTile = TileCoordinate(x: 3, y: 2)
        try snapshot.writeTile(tileData, at: originTile)
        try snapshot.writeTile(Data(repeating: 0xCD, count: 64), at: farTile)
        expectNoDifference(snapshot.storedTileCount, 2)
        expectNoDifference(Set(snapshot.dirtyCoordinates), [originTile, farTile])
        expectNoDifference(snapshot.tile(at: originTile), tileData)

        let replacement = Data(repeating: 0xEF, count: 64)
        var delta = RasterSnapshot(pixelWidth: 1_024, pixelHeight: 1_024)
        try delta.writeTile(replacement, at: farTile)
        let merged = snapshot.merging(delta)
        expectNoDifference(merged.tile(at: farTile), replacement)

        let cropped = merged.cropped(to: CGRect(x: 0, y: 0, width: 256, height: 256))
        expectNoDifference(cropped.storedTileCount, 1)
        expectNoDifference(cropped.tile(at: originTile), tileData)
        expectNoDifference(cropped.tile(at: farTile), nil)

        expectNoDifference(merged.cropped(to: .null).storedTileCount, 0)
        expectNoDifference(merged.cropped(to: .infinite).storedTileCount, 0)

        snapshot.removeTile(at: farTile)
        expectNoDifference(snapshot.storedTileCount, 1)

        let maxTileBytes = RasterSnapshot.tileDimension * RasterSnapshot.tileDimension * 4
        let oversized = Data(repeating: 1, count: maxTileBytes + 1)
        #expect(throws: DomainError<ImagingReason>(subject: "RasterSnapshot", reason: .invalidInput("tile payload of \(maxTileBytes + 1) bytes exceeds \(maxTileBytes) bytes"))) {
            try snapshot.writeTile(oversized, at: originTile)
        }
    }

    @Test
    func decodesThumbnailsAndReadsPropertiesWithoutFullDecode() async throws {
        let spec = OffscreenCanvas.Spec(preset: .tile256, gamut: .displayP3, layout: .bgra32Little)
        let sourceImage = try OffscreenCanvas.makeBandsImage(spec, bands: 8)
        let pngData = try sourceImage.encodedData(as: .png)

        let dataSource = ImageThumbnail.data(pngData)
        let properties = try dataSource.properties()
        expectNoDifference(properties.pixelWidth, 256)
        expectNoDifference(properties.pixelHeight, 256)

        let thumbnail = try await dataSource.decode(maximumPixelDimension: 64)
        expectNoDifference(max(thumbnail.width, thumbnail.height), 64)

        try await withTemporaryDirectory { directory in
            let url = directory.appending(path: "bands.png")
            try pngData.write(to: url)
            let fileSource = ImageThumbnail.file(url)
            let fileThumb = try await fileSource.decode(maximumPixelDimension: 32)
            expectNoDifference(max(fileThumb.width, fileThumb.height), 32)
        }

        await #expect(throws: DomainError<ImagingReason>.self) {
            _ = try await dataSource.decode(maximumPixelDimension: 0)
        }
        await #expect(throws: DomainError<ImagingReason>.self) {
            _ = try await ImageThumbnail.data(Data([0, 1, 2, 3])).decode(maximumPixelDimension: 32)
        }
        #expect(throws: DomainError<ImagingReason>.self) {
            _ = try ImageThumbnail.data(Data()).properties()
        }
        let remoteURL = try #require(URL(string: "https://example.com/image.png"))
        #expect(throws: DomainError<ImagingReason>.self) {
            _ = try ImageThumbnail.file(remoteURL).properties()
        }

        let (entered, markEntered) = AsyncStream<Void>.makeStream()
        let (release, markRelease) = AsyncStream<Void>.makeStream()
        let cancelledTask = Task { () async throws -> CGImage in
            markEntered.yield()
            markEntered.finish()
            for await _ in release { break }
            return try await dataSource.decode(maximumPixelDimension: 32)
        }
        for await _ in entered { break }
        cancelledTask.cancel()
        markRelease.yield()
        markRelease.finish()
        await #expect(throws: DomainError<ImagingReason>(subject: "Data(\(pngData.count) bytes)", reason: .cancelled)) {
            _ = try await cancelledTask.value
        }
    }

    @Test
    func extractsVariableCountImagePaletteWithDominantAndDistinctAccents() async throws {
        let extent = CGRect(x: 0, y: 0, width: 32, height: 32)
        let leftHalf = CIImage(color: CIColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1.0))
            .cropped(to: CGRect(x: 0, y: 0, width: 24, height: 32))
        let rightStrip = CIImage(color: CIColor(red: 0.05, green: 0.3, blue: 0.95, alpha: 1.0))
            .cropped(to: CGRect(x: 24, y: 0, width: 8, height: 32))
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

        let partial = CIImage(color: CIColor(red: 0.1, green: 0.8, blue: 0.2, alpha: 1.0))
            .cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16))
            .composited(over: CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: extent))
        let partialPalette = try #require(try ImagePalette.extract(from: partial, count: 3))
        #expect(partialPalette.dominant.linearRGB.y > partialPalette.dominant.linearRGB.x)

        let linearSpace = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let translucentColor = try #require(CIColor(red: 0.2, green: 0.8, blue: 0.4, alpha: 0.5, colorSpace: linearSpace))
        let translucent = CIImage(color: translucentColor).cropped(to: extent)
        let straightPalette = try #require(try ImagePalette.extract(from: translucent, count: 3))
        let premultipliedContext = CIContext(options: [.workingColorSpace: linearSpace])
        let customPalette = try #require(try ImagePalette.extract(from: translucent, count: 3, context: premultipliedContext))
        let straightMatches = abs(straightPalette.dominant.linearRGB.y - 0.8) < 0.03
        let customMatches = abs(customPalette.dominant.linearRGB.y - straightPalette.dominant.linearRGB.y) < 0.03
        #expect(straightMatches)
        #expect(customMatches)

        let transparent = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: extent)
        expectNoDifference(try ImagePalette.extract(from: transparent), nil)
        expectNoDifference(try ImagePalette.extract(from: CIImage.empty()), nil)
        #expect(throws: DomainError<ImagingReason>.self) {
            _ = try ImagePalette.extract(from: CIImage(color: CIColor.red))
        }

        let spec = OffscreenCanvas.Spec(preset: .tile256, gamut: .sRGB, layout: .bgra32Little)
        let bandData = try OffscreenCanvas.makeBandsImage(spec, bands: 4).encodedData(as: .png)
        let thumbPalette = try await ImagePalette.extract(from: .data(bandData), count: 3)
        #expect(thumbPalette != nil)

        let darkSwatch = ImagePalette.Swatch(linearRGB: SIMD3<Float>(0.02, 0.02, 0.02), weight: 1)
        let brightSwatch = ImagePalette.Swatch(linearRGB: SIMD3<Float>(0.9, 0.9, 0.9), weight: 1)
        expectNoDifference(darkSwatch.prefersLightForeground, true)
        expectNoDifference(brightSwatch.prefersLightForeground, false)
        #expect(brightSwatch.cgColor != nil)
    }

    @Test
    func streamsBoundedMultiStripMmapExportForRGBA8AndRGBA16FloatAndCleansUpOnFailure() async throws {
        let width = 64
        let height = 513
        let topHalf = CIImage(color: CIColor(red: 0.85, green: 0.15, blue: 0.15, alpha: 1.0))
            .cropped(to: CGRect(x: 0, y: 256, width: width, height: 257))
        let bottomHalf = CIImage(color: CIColor(red: 0.1, green: 0.2, blue: 0.85, alpha: 1.0))
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: 256))
        let multiStripImage = topHalf.composited(over: bottomHalf)

        try await withTemporaryDirectory { directory in
            let pngURL = directory.appending(path: "streamed.png")
            try ImageStreamExporter.export(multiStripImage, to: pngURL, layout: .rgba8)
            let pngProps = try ImageThumbnail.file(pngURL).properties()
            expectNoDifference(pngProps.pixelWidth, width)
            expectNoDifference(pngProps.pixelHeight, height)

            let decodedPNG = try await ImageThumbnail.file(pngURL).decode(maximumPixelDimension: height)
            let pixels = try OffscreenCanvas.rgba8Pixels(from: decodedPNG, gamut: .displayP3)
            let topOffset = (10 * decodedPNG.width + 10) * 4
            let bottomOffset = ((decodedPNG.height - 10) * decodedPNG.width + 10) * 4
            #expect(pixels[topOffset] > pixels[topOffset + 2])
            #expect(pixels[bottomOffset + 2] > pixels[bottomOffset])

            let translucent = CIImage(color: CIColor(red: 0.8, green: 0.2, blue: 0.1, alpha: 0.5))
                .cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))
            let defaultURL = directory.appending(path: "premultiplied.png")
            let customURL = directory.appending(path: "unpremultiplied-context.png")
            let linearP3 = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
            let unpremultipliedContext = CIContext(options: [.workingColorSpace: linearP3, .outputPremultiplied: false])
            try ImageStreamExporter.export(translucent, to: defaultURL)
            try ImageStreamExporter.export(translucent, to: customURL, context: unpremultipliedContext)
            let defaultImage = try await ImageThumbnail.file(defaultURL).decode(maximumPixelDimension: 8)
            let customImage = try await ImageThumbnail.file(customURL).decode(maximumPixelDimension: 8)
            let defaultPixels = try OffscreenCanvas.rgba8Pixels(from: defaultImage)
            let customPixels = try OffscreenCanvas.rgba8Pixels(from: customImage)
            let pixelsMatch = zip(defaultPixels, customPixels).allSatisfy { left, right in abs(Int(left) - Int(right)) <= 2 }
            #expect(pixelsMatch)

            let tiffURL = directory.appending(path: "streamed-hdr.tiff")
            try ImageStreamExporter.export(
                multiStripImage.cropped(to: CGRect(x: 0, y: 0, width: 32, height: 300)),
                to: tiffURL,
                layout: .rgba16Float,
            )
            let tiffProps = try ImageThumbnail.file(tiffURL).properties()
            expectNoDifference(tiffProps.pixelWidth, 32)
            expectNoDifference(tiffProps.pixelHeight, 300)

            #expect(throws: DomainError<ImagingReason>.self) {
                try ImageStreamExporter.export(CIImage.empty(), to: directory.appending(path: "empty.png"))
            }
            #expect(throws: DomainError<ImagingReason>.self) {
                try ImageStreamExporter.export(CIImage(color: CIColor.red), to: directory.appending(path: "infinite.png"))
            }
            #expect(throws: DomainError<ImagingReason>.self) {
                try ImageStreamExporter.export(multiStripImage, to: directory.appending(path: "missing-dir/out.png"))
            }
            #expect(throws: DomainError<ImagingReason>.self) {
                try ImageStreamExporter.export(multiStripImage, to: directory.appending(path: "bad.txt"))
            }
            #expect(throws: DomainError<ImagingReason>.self) {
                _ = try decodedPNG.encodedData(as: .plainText)
            }
        }

        let remoteURL = try #require(URL(string: "https://example.com/export.png"))
        #expect(throws: DomainError<ImagingReason>.self) {
            try ImageStreamExporter.export(multiStripImage, to: remoteURL)
        }

        let tempFiles = try FileManager.default.contentsOfDirectory(at: URL.temporaryDirectory, includingPropertiesForKeys: nil)
        expectNoDifference(tempFiles.map(\.lastPathComponent).filter { name in name.hasPrefix("imaging-export-") }, [])
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    func evictsCacheEntriesByLRUFrameTTLIdleClockPressureAndPrepareInvalidationRace() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 8, height: 8, mipmapped: false)
        descriptor.storageMode = .private
        let texture = try #require(device.makeTexture(descriptor: descriptor))

        let clock = TestClock()
        let cache = RasterCache(frameTTL: 3, idleDuration: .seconds(3), maxEntriesPerTier: 2, clock: clock)

        let keyA = RasterCacheKey(tier: .editBake, identifier: "docA")
        let keyB = RasterCacheKey(tier: .editBake, identifier: "docB")
        let keyC = RasterCacheKey(tier: .editBake, identifier: "docC")
        let keyD = RasterCacheKey(tier: .editBake, identifier: "docD")
        cache.store(texture, for: keyA, pinned: false)
        cache.store(texture, for: keyB, pinned: false)
        #expect(cache.texture(for: keyA) != nil)
        cache.store(texture, for: keyC, pinned: false)
        let evictedB = cache.texture(for: keyB) == nil
        #expect(evictedB)
        #expect(cache.texture(for: keyA) != nil)
        cache.store(texture, for: keyA, pinned: false)
        cache.store(texture, for: keyD, pinned: false)
        let evictedC = cache.texture(for: keyC) == nil
        #expect(evictedC)
        #expect(cache.texture(for: keyA) != nil)
        cache.invalidate(identifier: "docA")
        cache.invalidate(identifier: "docD")
        expectNoDifference(cache.count, 0)

        let pinnedKey = RasterCacheKey(tier: .editBake, identifier: "pinned")
        let viewportKey = RasterCacheKey(tier: .viewportLayer, identifier: "vp")
        let cropKey = RasterCacheKey(tier: .postCrop, identifier: "crop")
        cache.store(texture, for: pinnedKey, pinned: true)
        cache.store(texture, for: viewportKey, pinned: false)
        cache.store(texture, for: cropKey, pinned: false)
        expectNoDifference(cache.count, 3)

        let warningEvicted = cache.applyMemoryPressure(.warning)
        expectNoDifference(warningEvicted, 2)
        expectNoDifference(cache.count, 1)

        cache.store(texture, for: viewportKey, pinned: false)
        cache.advanceFrame()
        cache.advanceFrame()
        #expect(cache.texture(for: viewportKey) != nil)
        cache.advanceFrame()
        cache.advanceFrame()
        #expect(cache.texture(for: viewportKey) != nil)
        cache.advanceFrame()
        cache.advanceFrame()
        cache.advanceFrame()
        expectNoDifference(cache.count(in: .viewportLayer), 0)

        cache.store(texture, for: cropKey, pinned: false)
        await clock.advance(by: .seconds(4))
        let idleEvicted = cache.sweepExpired()
        expectNoDifference(idleEvicted, 1)

        cache.store(texture, for: viewportKey, pinned: false)
        let criticalEvicted = cache.applyMemoryPressure(.critical)
        expectNoDifference(criticalEvicted, 1)
        expectNoDifference(cache.count, 1)

        let maxTTLCache = RasterCache(frameTTL: .max, idleDuration: .seconds(3), clock: clock)
        maxTTLCache.store(texture, for: viewportKey, pinned: false)
        expectNoDifference(maxTTLCache.advanceFrame(), 0)

        let raceKey = RasterCacheKey(tier: .viewportLayer, identifier: "racing")
        let (enteredStream, enteredContinuation) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()
        let prepareTask = Task { () async throws -> Int in
            let committed = try await cache.prepare(raceKey) { () async throws(DomainError<ImagingReason>) in
                enteredContinuation.yield()
                for await _ in releaseStream { break }
                return texture
            }
            return committed.width
        }
        for await _ in enteredStream { break }
        let coalesced = Task.immediate {
            try await cache.prepare(raceKey) { () async throws(DomainError<ImagingReason>) in
                throw DomainError<ImagingReason>(subject: "Duplicate prepare", reason: .renderFailed(nil))
            }.width
        }
        cache.invalidate(identifier: "racing")
        releaseContinuation.yield()
        releaseContinuation.finish()
        let preparedWidth = try await prepareTask.value
        let coalescedWidth = try await coalesced.value
        expectNoDifference(preparedWidth, 8)
        expectNoDifference(coalescedWidth, 8)
        let raceCleared = cache.texture(for: raceKey) == nil
        #expect(raceCleared)

        let (stream, continuation) = AsyncStream<MemoryPressure>.makeStream()
        cache.store(texture, for: viewportKey, pinned: false)
        let pressureTask = cache.observePressure(stream)
        continuation.yield(.warning)
        continuation.finish()
        await pressureTask.value
        expectNoDifference(cache.count(in: .viewportLayer), 0)
        cache.stopObservingPressure()
    }
}
