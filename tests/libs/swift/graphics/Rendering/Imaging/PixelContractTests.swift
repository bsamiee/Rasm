internal import CoreGraphics
internal import CoreImage
internal import CustomDump
internal import Foundation
internal import Metal
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

struct PixelContractTests {
    private static let edr = PixelContract(dynamicRange: .edr(headroom: 4))

    private let context = CIContext(options: [.useSoftwareRenderer: true])

    private func column(_ levels: [Float], headroom: Float = 0) throws -> CIImage {
        let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let pixels = levels.map { level in SIMD4(level, level, level, 1) }
        let bytes = pixels.withUnsafeBufferPointer { buffer in unsafe Data(buffer: buffer) }
        let image = CIImage(bitmapData: bytes, bytesPerRow: MemoryLayout<SIMD4<Float>>.stride, size: CGSize(width: 1, height: levels.count), format: .RGBAf, colorSpace: space)
        return image.settingContentHeadroom(headroom)
    }

    private func drawn(_ image: CIImage, for role: ColorRole, under contract: PixelContract) async throws -> [Float] {
        try await context.samples(SIMD4<Float>.self, of: image, in: image.extent, format: .RGBAf) { destination throws(RenderingError) in try contract.configureDestination(destination, for: role) }
            .map(\.x)
    }

    // --- [DESTINATIONS]

    @Test(arguments: ColorRole.allCases) func everyRoleIsDrawnFromItsTopRow(role: ColorRole) async throws {
        let levels = try await drawn(column([1, 0]), for: role, under: .sdr)
        expectNoDifference(levels.map { level in level > 0.5 }, [true, false])
    }

    @Test(arguments: [(.sdr, 1), (edr, 8)] as [(PixelContract, Float)]) func onlyADisplayOfExtendedRangeIsGivenMoreThanWhite(contract: PixelContract, brightest: Float) async throws {
        let levels = try await drawn(column([8]), for: .drawable, under: contract)
        #expect(abs(levels[0] - brightest) < 0.05)
    }

    @Test(arguments: [(.bgra8Unorm, 8), (.rgba16Float, 16), (.rgba32Float, 32)] as [(MTLPixelFormat, Int)]) func aBitmapKeepsTheDepthOfItsDrawable(format: MTLPixelFormat, bits: Int) async throws {
        let contract = PixelContract(drawablePixelFormat: format, colorSpace: .displayP3, dynamicRange: .sdr)
        let image = try column([1])
        let bitmap = try await context.cgImage(of: image, in: image.extent, format: contract.ciFormat(for: .drawable), colorSpace: contract.colorSpace(for: .drawable))
        expectNoDifference(bitmap.bitsPerComponent, bits)
    }

    // --- [HIGHLIGHTS]

    @Test(arguments: [(.nan, 1), (.infinity, 1), (-5, 1), (0.25, 1), (4, 4)] as [(Float, Float)]) func aHeadroomNoDisplayHasCountsAsNone(stated: Float, used: Float) {
        expectNoDifference(PixelContract(dynamicRange: .edr(headroom: stated)).dynamicRange, .edr(headroom: used))
    }

    @Test(arguments: [nil, .compress()] as [HighlightMapping?]) func highlightsStayAboveWhiteWhereAPictureStatesItsHeadroom(mapping: HighlightMapping?) async throws {
        let image = try PixelContract.sdr.outputImage(column([1, 8], headroom: 8), for: .drawable, highlights: mapping)
        let levels = try await context.floatPixels(of: image, in: image.extent).map(\.x)
        #expect(levels[0] < 0.95)
        #expect(abs(levels[1] - 1) < 0.05)
    }

    @Test(arguments: [(.sdr, nil, 1), (edr, .clip(peakHeadroom: 3), 3), (edr, nil, 8)] as [(PixelContract, HighlightMapping?, Float)]) func onlyLevelsAboveThePeakAreCut(
        contract: PixelContract, mapping: HighlightMapping?, brightest: Float
    ) async throws {
        let image = try contract.outputImage(column([1, 8]), for: .drawable, highlights: mapping)
        let levels = try await context.floatPixels(of: image, in: image.extent).map(\.x)
        #expect(abs(levels[0] - 1) < 0.01)
        #expect(abs(levels[1] - brightest) < 0.05)
    }

    @Test(arguments: [.compress(), .compress(sourceHeadroom: .nan, peakHeadroom: 2), .compress(sourceHeadroom: 8, peakHeadroom: 0.5)] as [HighlightMapping])
    func noPictureIsCompressedFromOrToAHeadroomBelowWhite(mapping: HighlightMapping) throws {
        let image = try column([8])
        #expect(throws: RenderingError.unmet(.headroom(1...Float.greatestFiniteMagnitude))) { try PixelContract.sdr.mapHighlights(image, using: mapping) }
    }

    @Test(arguments: [6, 8]) func ditheringMovesNoLevelByMoreThanAStep(bitDepth: Int) async throws {
        let image = try column(Array(repeating: 0.5, count: 64))
        let levels = try await context.floatPixels(of: PixelContract.sdr.applySubLSBDithering(to: image, bitDepth: bitDepth), in: image.extent).map(\.x)
        #expect(Set(levels).count > 1)
        expectNoDifference(levels.filter { level in abs(level - 0.5) * Float(1 << bitDepth) > 1 }, [])
    }
}
