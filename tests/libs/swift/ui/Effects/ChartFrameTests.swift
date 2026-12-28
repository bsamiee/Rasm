internal import CoreGraphics
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct ChartFrameTests {
    private static let area = CGRect(x: 20, y: 10, width: 600, height: 300)

    @Test(arguments: [0, 5, -3, 1e-30, 1e30, .greatestFiniteMagnitude, .leastNonzeroMagnitude] as [Float]) func aSeriesOfOneValueIsDrawnInTheMiddle(_ value: Float) {
        let axis = ChartAxis(from: Double(value), to: Double(value))
        #expect(ChartFrame(across: axis, up: axis).place(of: SIMD2(repeating: Double(value)), in: Self.area) == CGPoint(x: Self.area.midX, y: Self.area.midY))
    }

    @Test(arguments: [(2, 6), (0, 0.001), (-1e30, 1e30), (1_798_000_000, 1_798_000_060)] as [(Double, Double)]) func aSpanWithAnExtentIsKept(_ lowest: Double, _ highest: Double) {
        let axis = ChartAxis(from: lowest, to: highest)
        let frame = ChartFrame(across: axis, up: axis)
        #expect(frame.place(of: SIMD2(repeating: lowest), in: Self.area) == CGPoint(x: Self.area.minX, y: Self.area.maxY))
        #expect(frame.place(of: SIMD2(repeating: highest), in: Self.area) == CGPoint(x: Self.area.maxX, y: Self.area.minY))
    }

    @Test(arguments: [SIMD2(5, -2), SIMD2(0, 0), SIMD2(1e6, 0.5)] as [SIMD2<Double>]) func pointsAtOnePlaceFallIntoACellOfTheirGrid(_ point: SIMD2<Double>) {
        let frame = ChartFrame(across: ChartAxis(from: point.x, to: point.x), up: ChartAxis(from: point.y, to: point.y))
        #expect(ChartCells().lattice(on: frame.record(in: Self.area)).cell(at: point, in: frame) != nil)
    }
}
