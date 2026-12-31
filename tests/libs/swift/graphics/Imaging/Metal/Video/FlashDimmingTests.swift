internal import CoreVideo
internal import CustomDump
internal import Foundation
internal import IOSurface
internal import Imaging
internal import Rendering
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private func blackSurface(side: Int = 256, format: OSType = kCVPixelFormatType_32BGRA) throws -> IOSurfaceRef {
    let properties: [CFString: Int] = [kIOSurfaceWidth: side, kIOSurfaceHeight: side, kIOSurfaceBytesPerElement: 4, kIOSurfacePixelFormat: Int(format)]
    let surface = IOSurfaceCreate(properties as CFDictionary)
    return try #require(surface)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct FlashDimmingTests {
    private func dim(_ frame: IOSurfaceRef, into target: IOSurfaceRef) throws {
        var flashes = FlashDimming()
        _ = try flashes.dim(frame, into: target, shownAt: 0)
    }

    @Test func leavesAStillPictureUndimmed() throws {
        let (picture, target) = try (blackSurface(), blackSurface())
        var flashes = FlashDimming()
        let levels = try (0..<30).map { frame in try flashes.dim(picture, into: target, shownAt: Double(frame) / 30).dimming }
        expectNoDifference(levels, Array(repeating: 0, count: levels.count))
    }

    @Test func refusesATargetThatCannotHoldTheFrame() throws {
        let picture = try blackSurface()
        #expect(throws: RenderingError.unmet(.matchingExtent)) { try dim(picture, into: blackSurface(side: 128)) }
        #expect(throws: RenderingError.unmet(.parameters)) { try dim(picture, into: blackSurface(format: kCVPixelFormatType_32RGBA)) }
        #expect(throws: RenderingError.unmet(.disjointStorage)) { try dim(picture, into: picture) }
    }
}
