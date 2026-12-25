internal import CoreGraphics
internal import CoreImage
internal import CoreImage.CIFilterBuiltins
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Rendering
internal import TestSupport
internal import Testing
internal import UniformTypeIdentifiers

// --- [TESTS] ---------------------------------------------------------------------------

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
        #expect(throws: RenderingError.unmet(.headroom(1...Float.greatestFiniteMagnitude))) { _ = try edr.mapHighlights(untagged, using: .compress()) }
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
        #expect(throws: RenderingError.unmet(.capacity(maxTileBytes + 1, limit: maxTileBytes))) { _ = try snapshot.applying([originTile: .replace(oversized)]) }
    }

    @Test(.temporaryFolder) func decodesThumbnailsAndReadsPropertiesWithoutFullDecode() async throws {
        let sourceImage = try CGImage.drawn(width: 256, height: 256, space: CGColorSpace.displayP3) { context in
            (0..<8).forEach { band in
                context.setFillColor(gray: CGFloat(band) / 7, alpha: 1)
                context.fill(CGRect(x: 0, y: band * 32, width: 256, height: 32))
            }
        }
        let pngData = try sourceImage.encodedData(as: .png)

        let dataSource = ImageThumbnail.data(pngData)
        let properties = try dataSource.properties()
        expectNoDifference(properties.pixelWidth, 256)
        expectNoDifference(properties.pixelHeight, 256)

        let thumbnail = try await dataSource.decode(maximumPixelDimension: 64)
        expectNoDifference(max(thumbnail.width, thumbnail.height), 64)

        let directory = try TemporaryFolder.current.url
        let url = directory.appending(path: "bands.png")
        try pngData.write(to: url)
        let fileSource = ImageThumbnail.file(url)
        let fileThumb = try await fileSource.decode(maximumPixelDimension: 32)
        expectNoDifference(max(fileThumb.width, fileThumb.height), 32)

        let room = PixelBudget(bytes: 4 * 256 * 256)
        #expect(try await dataSource.decode(maximumPixelDimension: 64, within: room).width == 64)
        #expect(try await dataSource.revision(within: room).bounds.width == 256)
        let cramped = PixelBudget(bytes: room.bytes - 1)
        await #expect(throws: RenderingError.unmet(.capacity(65_536, limit: 65_535))) { _ = try await dataSource.decode(maximumPixelDimension: 64, within: cramped) }
        await #expect(throws: RenderingError.unmet(.capacity(65_536, limit: 65_535))) { _ = try await dataSource.revision(within: cramped) }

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
        await #expect(throws: RenderingError.cancelled) { _ = try await cancelledTask.value }
    }
}
