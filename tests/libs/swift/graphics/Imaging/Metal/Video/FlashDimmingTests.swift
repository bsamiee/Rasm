internal import CoreVideo
internal import CustomDump
internal import Foundation
internal import IOSurface
internal import Imaging
internal import Rendering
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private func surface(side: Int = 256, format: OSType = kCVPixelFormatType_32BGRA, pixel: UInt32 = 0xFF00_0000) throws -> IOSurfaceRef {
    let properties: [CFString: Int] = [kIOSurfaceWidth: side, kIOSurfaceHeight: side, kIOSurfaceBytesPerElement: 4, kIOSurfacePixelFormat: Int(format)]
    let surface = try #require(IOSurfaceCreate(properties as CFDictionary))
    try #require(IOSurfaceLock(surface, [], nil) == 0)
    unsafe IOSurfaceGetBaseAddress(surface).initializeMemory(as: UInt32.self, repeating: pixel, count: IOSurfaceGetAllocSize(surface) / MemoryLayout<UInt32>.stride)
    try #require(IOSurfaceUnlock(surface, [], nil) == 0)
    return surface
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct FlashDimmingTests {
    private func dim(_ frame: IOSurfaceRef, into target: IOSurfaceRef) throws {
        var flashes = FlashDimming()
        _ = try flashes.dim(frame, into: target, shownAt: 0)
    }

    @Test func leavesAStillPictureUndimmed() throws {
        let (picture, target) = try (surface(), surface(pixel: .max))
        var flashes = FlashDimming()
        let levels = try (0..<30).map { frame in try flashes.dim(picture, into: target, shownAt: Double(frame) / 30).dimming }
        expectNoDifference(levels, Array(repeating: 0, count: levels.count))
    }

    @Test(.enabled(if: try FlashDimming().accepts(surface()), "The host cannot process BGRA video surfaces")) func repeatedFlashesDarkenTheBrightFrames() throws {
        let (dark, bright, target) = try (surface(), surface(pixel: .max), surface())
        var flashes = FlashDimming()
        let frames = try (0..<60).map { index in try flashes.dim((index / 2).isMultiple(of: 2) ? dark : bright, into: target, shownAt: Double(index) / 30) }
        let last = try #require(frames.last)
        #expect(last.dimming > 0)
        #expect(IOSurfaceGetID(last.shown) == IOSurfaceGetID(target))
        try #require(IOSurfaceLock(last.shown, .readOnly, nil) == 0)
        let value = unsafe IOSurfaceGetBaseAddress(last.shown).load(as: UInt8.self)
        try #require(IOSurfaceUnlock(last.shown, .readOnly, nil) == 0)
        #expect(value < 255)
    }

    @Test func refusesATargetThatCannotHoldTheFrame() throws {
        let picture = try surface()
        #expect(throws: RenderingError.unmet(.matchingExtent)) { try dim(picture, into: surface(side: 128)) }
        #expect(throws: RenderingError.unmet(.parameters)) { try dim(picture, into: surface(format: kCVPixelFormatType_32RGBA)) }
        #expect(throws: RenderingError.unmet(.disjointStorage)) { try dim(picture, into: picture) }
    }
}
