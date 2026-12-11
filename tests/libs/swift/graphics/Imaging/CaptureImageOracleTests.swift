internal import CoreGraphics
internal import CustomDump
internal import Errors
internal import Foundation
internal import Imaging
internal import TestSupport
internal import Testing

// --- [SUITES] --------------------------------------------------------------------------

@Suite
struct CaptureImageOracleTests {
    private static let layoutSpecs: [OffscreenCanvas.Spec] = OffscreenCanvas.PixelLayout.allCases.map { layout in
        OffscreenCanvas.Spec(preset: .unaligned257x63, gamut: .displayP3, layout: layout)
    }

    @Test(arguments: layoutSpecs)
    func detectsDrawsAcrossAll32BitLayoutsAndUnalignedTailPixels(spec: OffscreenCanvas.Spec) throws {
        let base = try OffscreenCanvas.makeImage(spec) { context in
            context.setFillColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 257, height: 63))
        }
        let unchangedSecond = try OffscreenCanvas.makeImage(spec) { context in
            context.setFillColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 257, height: 63))
        }
        let tailDrawn = try OffscreenCanvas.makeImage(spec) { context in
            context.setFillColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 257, height: 63))
            context.setFillColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1)
            context.fill(CGRect(x: 256, y: 0, width: 1, height: 1))
        }
        let priorChangeThird = try OffscreenCanvas.makeImage(spec) { context in
            context.setFillColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 257, height: 63))
            context.setFillColor(red: 0.1, green: 0.9, blue: 0.2, alpha: 1)
            context.fill(CGRect(x: 256, y: 0, width: 1, height: 1))
        }

        expectNoDifference(try unchangedSecond.drew(after: base, unchangedSecond), false)
        expectNoDifference(try tailDrawn.drew(after: base, unchangedSecond), true)
        expectNoDifference(try priorChangeThird.drew(after: base, tailDrawn), false)

        let base16 = try makeNonFastPathCopy(of: base)
        let second16 = try makeNonFastPathCopy(of: unchangedSecond)
        let tail16 = try makeNonFastPathCopy(of: tailDrawn)
        let third16 = try makeNonFastPathCopy(of: priorChangeThird)
        expectNoDifference(try second16.drew(after: base16, second16), false)
        expectNoDifference(try tail16.drew(after: base16, second16), true)
        expectNoDifference(try third16.drew(after: base16, tail16), false)
    }

    @Test
    func ignoresUnusedSkipAlphaByteAndFlagsDimensionMismatch() throws {
        let space = try OffscreenCanvas.makeColorSpace(.sRGB)
        let skipBitmapInfo = CGBitmapInfo(alpha: .noneSkipFirst, byteOrder: .order32Little)
        let firstBytes = [UInt8](repeating: 0x40, count: 16 * 4)
        var secondBytes = firstBytes
        secondBytes[3] = 0xAA
        var thirdBytes = firstBytes
        thirdBytes[3] = 0xFF

        let first = try makeRaw32BitImage(bytes: firstBytes, width: 4, height: 4, space: space, bitmapInfo: skipBitmapInfo)
        let second = try makeRaw32BitImage(bytes: secondBytes, width: 4, height: 4, space: space, bitmapInfo: skipBitmapInfo)
        let third = try makeRaw32BitImage(bytes: thirdBytes, width: 4, height: 4, space: space, bitmapInfo: skipBitmapInfo)
        expectNoDifference(try third.drew(after: first, second), false)

        let resized = try OffscreenCanvas.makeBandsImage(OffscreenCanvas.Spec(preset: .tile256, gamut: .sRGB, layout: .bgra32Little))
        expectNoDifference(try resized.drew(after: first, second), true)
    }

    @Test(arguments: layoutSpecs)
    func matchesCoreImageOracleForContrastAcrossLayoutsAndUnaligned257x63(spec: OffscreenCanvas.Spec) throws {
        let image = try OffscreenCanvas.makeImage(spec) { context in
            context.setFillColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 128, height: 63))
            context.setFillColor(red: 0.9, green: 0.9, blue: 0.9, alpha: 1)
            context.fill(CGRect(x: 128, y: 0, width: 129, height: 63))
        }
        let regions: [CGRect] = [
            CGRect(x: 0, y: 0, width: 64, height: 32),
            CGRect(x: 100, y: 10, width: 80, height: 40),
            CGRect(x: 250, y: 0, width: 7, height: 63),
            CGRect(x: 300, y: 0, width: 10, height: 10),
        ]
        let simdContrasts = try image.contrasts(in: regions)

        let oracleImage = try makeNonFastPathCopy(of: image)
        let oracleContrasts = try oracleImage.contrasts(in: regions)

        expectNoDifference(simdContrasts.count, oracleContrasts.count)
        expectNoDifference(try image.contrasts(in: []), [])
        let tolerance: Float = 0.03
        for (simd, oracle) in zip(simdContrasts, oracleContrasts) {
            let delta: Float = abs(simd - oracle)
            #expect(delta < tolerance)
        }
        expectNoDifference(simdContrasts[3], 0)
        let flatMax: Float = 0.05
        let edgeMin: Float = 0.65
        let flatValue: Float = simdContrasts[0]
        let edgeValue: Float = simdContrasts[1]
        #expect(flatValue < flatMax)
        #expect(edgeValue > edgeMin)
    }

    @Test
    func scalesDownLargeImagesPreservesSmallerOnesAndRejectsNonPositiveLongestSide() throws {
        let spec = OffscreenCanvas.Spec(preset: .unaligned257x63, gamut: .sRGB, layout: .rgba32Big)
        let image = try OffscreenCanvas.makeBandsImage(spec, bands: 4)

        let untouched = try image.scaled(longestSide: 512)
        expectNoDifference(untouched.width, 257)
        expectNoDifference(untouched.height, 63)

        let scaled = try image.scaled(longestSide: 64)
        expectNoDifference(scaled.width, 64)
        #expect(scaled.height >= 15 && scaled.height <= 16)

        let wide16 = try makeNonFastPathCopy(of: image)
        let scaled16 = try wide16.scaled(longestSide: 64)
        expectNoDifference(scaled16.bitsPerComponent, 16)
        expectNoDifference(scaled16.width, 64)

        #expect(throws: DomainError<ImagingReason>.self) {
            _ = try image.scaled(longestSide: 0)
        }
    }

    private func makeRaw32BitImage(
        bytes: [UInt8],
        width: Int,
        height: Int,
        space: CGColorSpace,
        bitmapInfo: CGBitmapInfo,
    ) throws -> CGImage {
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        return try #require(
            unsafe CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent,
            )
        )
    }

    private func makeNonFastPathCopy(of image: CGImage) throws -> CGImage {
        let space = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(alpha: .premultipliedLast, component: .integer, byteOrder: .order16Little)
        let context = try #require(
            unsafe CGContext(
                data: nil,
                width: image.width,
                height: image.height,
                bitsPerComponent: 16,
                bytesPerRow: image.width * 8,
                space: space,
                bitmapInfo: bitmapInfo,
            )
        )
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return try #require(context.makeImage())
    }
}
