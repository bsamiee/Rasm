internal import CoreGraphics
internal import CoreImage
internal import CustomDump
internal import Foundation
internal import Rendering
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct CGImageAnalysisTests {
    private static let layouts: [(depth: Int, bitmap: CGBitmapInfo)] = [
        (8, .init(alpha: .premultipliedFirst, byteOrder: .order32Little)), (8, .init(alpha: .premultipliedLast, byteOrder: .order32Big)),
        (8, .init(alpha: .premultipliedLast, byteOrder: .order32Little)), (8, .init(alpha: .premultipliedFirst, byteOrder: .order32Big)),
        (16, .init(alpha: .premultipliedLast, byteOrder: .order16Little))
    ]

    private let context = CIContext(options: [.useSoftwareRenderer: true])

    @Test func readsPremultipliedRGBAFromPaddedBGRARows() throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let bytes = Data([
            0x10, 0x20, 0x30, 0x80, 0x81, 0x21, 0x11, 0xFF, 0, 0, 0, 0, 0xDE, 0xAD, 0xBE, 0xEF, 0x09, 0x08, 0x07, 0x7F, 0x17, 0x19, 0x13, 0x45, 0x86, 0x74, 0x90, 0xA0, 0xEF, 0xBE, 0xAD, 0xDE
        ])
        let provider = try #require(CGDataProvider(data: bytes as CFData))
        let image = try #require(
            unsafe CGImage(
                width: 3, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 16, space: space, bitmapInfo: .init(alpha: .premultipliedFirst, byteOrder: .order32Little), provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let raster = try image.premultipliedRGBA8(in: CGColorSpace.sRGB)
        expectNoDifference(
            raster.pixels, [SIMD4(0x30, 0x20, 0x10, 0x80), SIMD4(0x11, 0x21, 0x81, 0xFF), .zero, SIMD4(0x07, 0x08, 0x09, 0x7F), SIMD4(0x13, 0x19, 0x17, 0x45), SIMD4(0x90, 0x74, 0x86, 0xA0)])
        expectNoDifference(raster[0, 1], SIMD4(0x07, 0x08, 0x09, 0x7F))
        #expect(throws: CGImageFixtureError.nonRGBColorSpace(name: CGColorSpace.genericGrayGamma2_2 as String)) { _ = try image.premultipliedRGBA8(in: CGColorSpace.genericGrayGamma2_2) }
    }

    @Test func preservesQuartzMaskCoverageAndColorKeyTransparency() throws {
        let maskProvider = try #require(CGDataProvider(data: Data([0, 128, 255]) as CFData))
        let mask = try #require(unsafe CGImage(maskWidth: 3, height: 1, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: 3, provider: maskProvider, decode: nil, shouldInterpolate: false))
        let stencil = try mask.premultipliedRGBA8(in: CGColorSpace.sRGB)
        expectNoDifference(stencil.pixels, [SIMD4(0, 0, 0, 255), SIMD4(0, 0, 0, 127), .zero])

        let rgb = SIMD3<UInt8>(128, 64, 255)
        let opaque = SIMD3<UInt8>(255, 128, 64)
        let bytes = Data(rgb.indices.map { rgb[$0] } + opaque.indices.map { opaque[$0] })
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try #require(CGDataProvider(data: bytes as CFData))
        let image = try #require(
            unsafe CGImage(
                width: 2, height: 1, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: bytes.count, space: space, bitmapInfo: .init(alpha: .none), provider: provider, decode: nil,
                shouldInterpolate: false, intent: .defaultIntent))
        let key = rgb.indices.flatMap { [CGFloat(rgb[$0]), CGFloat(rgb[$0])] }
        let keyed = try #require(image.copy(maskingColorComponents: key))
        let raster = try keyed.premultipliedRGBA8(in: CGColorSpace.sRGB)
        expectNoDifference(raster.pixels, [.zero, SIMD4(opaque.x, opaque.y, opaque.z, UInt8.max)])
    }

    @Test func linearizesStraightColorBeforeMultiplyingByAlpha() throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try #require(CGDataProvider(data: Data([128, 64, 255, 128, 255, 128, 64, 0]) as CFData))
        let image = try #require(
            unsafe CGImage(
                width: 2, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8, space: space, bitmapInfo: .init(alpha: .last, byteOrder: .order32Big), provider: provider, decode: nil,
                shouldInterpolate: false, intent: .defaultIntent))
        let raster = try image.premultipliedRGBA8(in: CGColorSpace.linearSRGB)
        expectNoDifference(raster.pixels, [SIMD4(28, 7, 128, 128), .zero])
    }

    @Test func clipsExtendedLinearComponentsBeforeAssociatingAlpha() throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let sample: [SIMD4<Float>] = [SIMD4(1, -0.125, 0.25, 0.5), SIMD4(0.125, 0.375, 0, 0.75)]
        let bytes = sample.withUnsafeBytes { unsafe Data($0) }
        let provider = try #require(CGDataProvider(data: bytes as CFData))
        let bitmap = CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: .order32Little)
        let image = try #require(
            unsafe CGImage(
                width: sample.count, height: 1, bitsPerComponent: MemoryLayout<Float>.size * UInt8.bitWidth, bitsPerPixel: MemoryLayout<SIMD4<Float>>.size * UInt8.bitWidth, bytesPerRow: bytes.count,
                space: space, bitmapInfo: bitmap, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let raster = try image.premultipliedRGBA8(in: CGColorSpace.linearSRGB)
        expectNoDifference(raster.pixels, [SIMD4(128, 0, 64, 128), SIMD4(32, 96, 0, 191)])
    }

    @Test func drawsUnevenBandsInQuartzCoordinates() throws {
        let image = try CGImage.grayscaleBands(3, width: 2, height: 5)
        let raster = try image.premultipliedRGBA8(in: CGColorSpace.sRGB)
        let white = SIMD4<UInt8>(255, 255, 255, 255)
        let gray = SIMD4<UInt8>(128, 128, 128, 255)
        let black = SIMD4<UInt8>(0, 0, 0, 255)
        expectNoDifference(raster.pixels, [white, white, white, white, gray, gray, gray, gray, black, black])
        let linear = try image.premultipliedRGBA8(in: CGColorSpace.linearSRGB)
        expectNoDifference(linear[0, 2], SIMD4(55, 55, 55, 255))
        #expect(throws: CGImageFixtureError.invalidBandCount(count: 6, height: 5)) { _ = try CGImage.grayscaleBands(6, width: 2, height: 5) }
        #expect(throws: CGImageFixtureError.invalidDimensions(width: 0, height: 5)) { _ = try CGImage.bitmap(width: 0, height: 5) }
    }

    @Test(arguments: layouts) func distinguishesNewTailPixelsFromOngoingChanges(depth: Int, bitmap: CGBitmapInfo) throws {
        func frame(tail: CGColor) throws -> CGImage {
            try CGImage.bitmap(width: 17, height: 33, colorSpace: CGColorSpace.displayP3, bitmapInfo: bitmap, bitsPerComponent: depth, fill: .black) { context in
                context.setFillColor(tail)
                context.fill(CGRect(x: context.width - 1, y: 0, width: 1, height: 1))
            }
        }
        let original = try frame(tail: .black)
        let unchanged = try frame(tail: .black)
        let changed = try frame(tail: .white)
        let continued = try frame(tail: CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        expectNoDifference(try original.drew(after: original, unchanged, using: context), false)
        expectNoDifference(try changed.drew(after: original, unchanged, using: context), true)
        expectNoDifference(try continued.drew(after: original, changed, using: context), false)
    }

    @Test(arguments: [
        (CGBitmapInfo(alpha: .noneSkipFirst, byteOrder: .order32Little), 3), (.init(alpha: .noneSkipLast, byteOrder: .order32Little), 0), (.init(alpha: .noneSkipFirst, byteOrder: .order32Big), 0),
        (.init(alpha: .noneSkipLast, byteOrder: .order32Big), 3)
    ]) func ignoresUnusedComponentsAndDetectsResizing(bitmap: CGBitmapInfo, unused: Int) throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        func frame(changing index: Int? = nil) throws -> CGImage {
            let bytes = Data((0..<4).map { $0 == index ? UInt8.max : 0 })
            let provider = try #require(CGDataProvider(data: bytes as CFData))
            return try #require(
                unsafe CGImage(
                    width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytes.count, space: space, bitmapInfo: bitmap, provider: provider, decode: nil, shouldInterpolate: false,
                    intent: .defaultIntent))
        }
        let base = try frame(changing: unused)
        expectNoDifference(try frame().drew(after: base, base), false)
        expectNoDifference(try frame(changing: 1).drew(after: base, base), true)
        expectNoDifference(try CGImage.bitmap(width: 2, height: 1).drew(after: base, base), true)
    }

    @Test(arguments: layouts) func measuresContrastAcrossEdgesAndClipsToImageBounds(depth: Int, bitmap: CGBitmapInfo) throws {
        let image = try CGImage.bitmap(width: 17, height: 4, bitmapInfo: bitmap, bitsPerComponent: depth, fill: .black) { context in
            context.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
            context.fill(CGRect(x: 8, y: 0, width: 9, height: 4))
        }
        let regions = [CGRect(x: 0, y: 0, width: 8, height: 4), CGRect(x: 7, y: 1, width: 2, height: 1), CGRect(x: 16, y: 0, width: 10, height: 4), CGRect(x: 20, y: 0, width: 1, height: 1)]
        let contrasts = try image.contrasts(in: regions, using: context)
        let expected: [Float] = [0, 0.7152, 0, 0]
        #expect(contrasts.elementsEqual(expected) { measured, target in abs(measured - target) < 0.001 })
        expectNoDifference(try image.contrasts(in: []), [])
    }

    @Test(arguments: layouts) func downscalingPreservesPrecisionAndAspectRatio(depth: Int, bitmap: CGBitmapInfo) throws {
        let image = try CGImage.bitmap(width: 257, height: 63, bitmapInfo: bitmap, bitsPerComponent: depth, fill: .white)
        let untouched = try image.scaled(longestSide: 512)
        #expect(untouched === image)
        let scaled = try image.scaled(longestSide: 64, using: context)
        expectNoDifference(scaled.bitsPerComponent, depth)
        expectNoDifference(scaled.width, 64)
        expectNoDifference(scaled.height, 16)
        #expect(throws: RenderingError.self) { _ = try image.scaled(longestSide: 0) }
    }
}
