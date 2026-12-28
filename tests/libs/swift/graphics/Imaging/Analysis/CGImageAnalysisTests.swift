internal import CoreGraphics
internal import CoreImage
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Imaging
internal import Rendering
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct CGImageAnalysisTests {
    private static let layouts: [(depth: Int, bitmap: CGBitmapInfo)] = [
        (8, .init(alpha: .premultipliedFirst, byteOrder: .order32Little)), (8, .init(alpha: .premultipliedLast, byteOrder: .order32Big)),
        (8, .init(alpha: .premultipliedLast, byteOrder: .order32Little)), (8, .init(alpha: .premultipliedFirst, byteOrder: .order32Big)),
        (16, .init(alpha: .premultipliedLast, byteOrder: .order16Little))
    ]

    private let context = CIContext(options: [.useSoftwareRenderer: true])

    @Test(arguments: layouts) func distinguishesNewTailPixelsFromOngoingChanges(depth: Int, bitmap: CGBitmapInfo) async throws {
        func frame(tail: CGColor) throws -> CGImage {
            try CGImage.drawn(width: 17, height: 33, space: CGColorSpace.displayP3, layout: bitmap, bitsPerComponent: depth, fill: .black) { context in
                context.setFillColor(tail)
                context.fill(CGRect(x: context.width - 1, y: 0, width: 1, height: 1))
            }
        }
        let original = try frame(tail: .black)
        let unchanged = try frame(tail: .black)
        let changed = try frame(tail: .white)
        let continued = try frame(tail: CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        let afterItself = try await original.drew(after: original, unchanged, using: context)
        expectNoDifference(afterItself, false)
        let afterAChange = try await changed.drew(after: original, unchanged, using: context)
        expectNoDifference(afterAChange, true)
        let whileItChanges = try await continued.drew(after: original, changed, using: context)
        expectNoDifference(whileItChanges, false)
    }

    @Test(arguments: [
        (CGBitmapInfo(alpha: .noneSkipFirst, byteOrder: .order32Little), 3), (.init(alpha: .noneSkipLast, byteOrder: .order32Little), 0), (.init(alpha: .noneSkipFirst, byteOrder: .order32Big), 0),
        (.init(alpha: .noneSkipLast, byteOrder: .order32Big), 3)
    ]) func ignoresUnusedComponentsAndDetectsResizing(bitmap: CGBitmapInfo, unused: Int) async throws {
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
        let unchanged = try await frame().drew(after: base, base)
        expectNoDifference(unchanged, false)
        let changed = try await frame(changing: 1).drew(after: base, base)
        expectNoDifference(changed, true)
        let resized = try await CGImage.drawn(width: 2, height: 1).drew(after: base, base)
        expectNoDifference(resized, true)
    }

    @Test(arguments: layouts) func measuresContrastAcrossEdgesAndClipsToImageBounds(depth: Int, bitmap: CGBitmapInfo) async throws {
        let image = try CGImage.drawn(width: 17, height: 4, layout: bitmap, bitsPerComponent: depth, fill: .black) { context in
            context.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
            context.fill(CGRect(x: 8, y: 0, width: 9, height: 4))
        }
        let regions = [CGRect(x: 0, y: 0, width: 8, height: 4), CGRect(x: 7, y: 1, width: 2, height: 1), CGRect(x: 16, y: 0, width: 10, height: 4), CGRect(x: 20, y: 0, width: 1, height: 1)]
        let contrasts = try await image.contrasts(in: regions, using: context)
        let expected: [Float] = [0, 0.7152, 0, 0]
        #expect(contrasts.elementsEqual(expected) { measured, target in abs(measured - target) < 0.001 })
        let contrastsOfNone = try await image.contrasts(in: [])
        expectNoDifference(contrastsOfNone, [])
    }

    @Test(arguments: layouts) func aSmallerPictureKeepsItsCornersDepthAndShape(depth: Int, bitmap: CGBitmapInfo) async throws {
        let image = try CGImage.drawn(width: 257, height: 63, layout: bitmap, bitsPerComponent: depth, fill: .black) { context in
            context.setFillColor(.white)
            context.fill(CGRect(x: 0, y: 32, width: 129, height: 31))
        }
        let untouched = try await image.scaled(longestSide: 512)
        #expect(untouched === image)
        let scaled = try await image.scaled(longestSide: 64, using: context)
        expectNoDifference([scaled.width, scaled.height, scaled.bitsPerComponent], [64, 16, depth])
        let pixels = try Raster(scaled)
        expectNoDifference([(4, 2), (60, 2), (4, 13), (60, 13)].map { x, y in pixels[x, y].x > 127 }, [true, false, false, false])
        expectNoDifference(pixels.values.count { pixel in pixel.w < 254 }, 0)
        await #expect(throws: RenderingError.unmet(.parameters)) { _ = try await image.scaled(longestSide: 0) }
    }

    @Test func aSmallerPictureStatesTheHeadroomOfTheLargeOneAndKeepsItsHighlights() async throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        let pixels = [SIMD4<Float16>](repeating: SIMD4(2, 2, 2, 1), count: 8 * 4)
        let bytes = pixels.withUnsafeBytes { bytes in unsafe Data(bytes) }
        let provider = try #require(CGDataProvider(data: bytes as CFData))
        let bright = try #require(
            unsafe CGImage(
                headroom: 4, width: 8, height: 4, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: 64, space: space,
                bitmapInfo: .init(alpha: .premultipliedLast, component: .float, byteOrder: .order16Little), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let scaled = try await bright.scaled(longestSide: 4, using: context)
        expectNoDifference([scaled.width, scaled.height, scaled.bitsPerComponent], [4, 2, 16])
        expectNoDifference(scaled.contentHeadroom, 4)
        let shown = try await context.floatPixels(of: CIImage(cgImage: scaled), in: CGRect(x: 0, y: 0, width: 4, height: 2), colorSpace: space)
        let expected = [SIMD4<Float>](repeating: SIMD4(2, 2, 2, 1), count: 8)
        expectNoDifference(zip(shown, expected).map { pixel, target in pixel.snapped(to: target, within: 0.01) }, expected)
    }
}
