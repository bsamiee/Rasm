internal import CoreGraphics
internal import CoreImage
internal import CoreMedia
internal import Fixtures
internal import Rendering
internal import ShadingLayout
internal import Testing

@testable internal import Imaging

// --- [TESTS] ---------------------------------------------------------------------------

struct ClipTimingTests {
    @Test func theFirstOutwardCrossingEndsARampEvenWhenItReturns() {
        let speed = ClipSpeed(keys: [(.zero, 2), (.seconds(4), -2)])
        #expect(speed.seconds(from: 0, to: 1.5) == 1)
        #expect(speed.knots(in: 0..<4, sampleRate: 1).contains(2))
    }

    @Test func adjacentTicksAcrossAnAssetRelativeMarkChooseDifferentPictures() throws {
        let timeline = ImageTimeline.frames(at: [.seconds(2), .milliseconds(2_040), .milliseconds(2_120)], until: .milliseconds(2_200))
        let marks = [CMTime(value: 4_079_999, timescale: 2_000_000), CMTime(value: 4_080_000, timescale: 2_000_000), CMTime(value: 51, timescale: 25)]
        let indices = try marks.map { stamp in timeline.index(at: try #require(stamp.duration)) }
        #expect(indices == [0, 1, 1])
    }

    @Test func fittingAnOddImageIntoASubsampledFrameKeepsItsLastColumn() throws {
        let input = CGRect(x: 0, y: 0, width: 5, height: 3)
        let area = CGRect(x: 0, y: 0, width: 4, height: 2)
        let edge = CIImage(color: .white).cropped(to: input.divided(atDistance: 1, from: .maxXEdge).slice)
        let frame = edge.composited(over: CIImage(color: .black).cropped(to: input)).placed(in: area, fit: .stretched)
        let image = try #require(CIContext(options: [.useSoftwareRenderer: true]).createCGImage(frame, from: area))
        let pixels = try Raster<SIMD4<UInt8>>(image)
        #expect(pixels[3, 0].x > pixels[2, 0].x)
        #expect(pixels[3, 1].x > pixels[2, 1].x)
    }

    @Test func reversedLayersIdentifyTheirEyesAndConflictingTagsAreRefused() throws {
        let layers: [Int64: ImageFrame.Eye] = [19: .right, 7: .left]
        let right: [CMTag] = [.videoLayerID(19)]
        let left: [CMTag] = [.stereoView(.leftEye), .videoLayerID(7)]
        #expect(try right.eye(in: layers) == .right)
        #expect(try left.eye(in: layers) == .left)
        let invalid: [[CMTag]] = [[], [.videoLayerID(4)], left + right, left + [.stereoView(.leftEye)], right + [.stereoView(.leftEye)]]
        invalid.forEach { tags in #expect(throws: RenderingError.self) { try tags.eye(in: layers) } }
    }
}
