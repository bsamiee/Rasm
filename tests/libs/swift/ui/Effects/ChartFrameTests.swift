internal import CoreGraphics
internal import Testing
internal import simd

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct ChartFrameTests {
    private static let area = CGRect(x: 20, y: 10, width: 600, height: 300)

    @Test(
        arguments: [
            (ChartAxis(from: 0, to: 10), 2.5), (ChartAxis(from: 10, to: 0), 2.5), (ChartAxis(from: 1, to: 1_000, transfer: .logarithmic), 10),
            (ChartAxis(from: 1_798_000_000, to: 1_798_000_060), 1_798_000_015)
        ] as [(ChartAxis, Double)]) func aValueReadAtItsPlaceIsItself(axis: ChartAxis, value: Double)
    {
        let frame = ChartFrame(across: axis, up: ChartAxis(from: 0, to: 1))
        let read = frame.values(at: frame.place(of: SIMD2(value, 0.25), in: Self.area), in: Self.area)
        #expect(abs(read.x - value) <= abs(axis.highest - axis.lowest) * 1e-5)
        #expect(abs(read.y - 0.25) < 1e-5)
    }

    @Test func theLowEndUpStandsAtTheBottom() {
        let frame = ChartFrame(across: ChartAxis(from: 0, to: 1), up: ChartAxis(from: 0, to: 1))
        #expect(frame.place(of: .zero, in: Self.area) == CGPoint(x: Self.area.minX, y: Self.area.maxY))
    }

    @Test(arguments: [0.1, 0.5, 0.9]) func aPannedAxisKeepsItsOriginSoCellsKeepTheirPlace(shift: Double) {
        let held = ChartAxis(from: 1_798_000_000, to: 1_798_000_060)
        let panned = ChartAxis(from: held.lowest + shift, to: held.highest + shift)
        #expect(panned.origin == held.origin)
    }
}
