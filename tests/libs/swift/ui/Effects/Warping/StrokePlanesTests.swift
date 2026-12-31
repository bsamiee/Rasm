internal import CustomDump
internal import ImagingLayout
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct StrokePlanesTests {
    private static func stroke(_ place: Float) -> imaging_warp_stroke {
        var stroke = imaging_warp_stroke()
        stroke.center = SIMD2(place, 0.5)
        return stroke
    }

    @Test func aMovingTipIsLaidOverTheStrokesAlreadyLaid() {
        let fixed = (0..<999).map { index in Self.stroke(Float(index) / 999) }
        let (begun, first) = StrokePlanes.Layout().laying(fixed + [Self.stroke(2)])
        let (moved, second) = begun.laying(fixed + [Self.stroke(3)])
        expectNoDifference(first.map(\.strokes), [0..<999, 999..<1000])
        expectNoDifference(second.map(\.strokes), [999..<1000])
        expectNoDifference(moved.laying(fixed + [Self.stroke(3)]).stages.count, 0)
    }
}
