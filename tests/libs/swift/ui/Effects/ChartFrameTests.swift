internal import ChartsLayout
internal import CoreGraphics
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct ChartFrameTests {
    @Test func theLastSlotFitsEvenWhenTheExclusiveEndDoesNotFitInUInt32() {
        let last = Int(UInt32.max)
        #expect(ChartColumn.slotCount(first: last, count: 1, capacity: 0) == last + 1)
        #expect(ChartColumn.slotCount(first: last, count: 2, capacity: 0) == nil)
        #expect(ChartColumn.slotCount(first: last, count: 1, capacity: last) == nil)
        #expect(ChartColumn.slotCount(first: last - 1, count: 2, capacity: last) == last)
    }

    private static let area = CGRect(x: 20, y: 10, width: 600, height: 300)

    @Test(arguments: [(0.0, UInt32.max), (0.25 - 0x1p32, 0), (0x1p32 - 0.25, 0xFFFF_FFFE)] as [(Double, UInt32)]) func aSingletonBucketKeepsItsSignedEpochAcrossWrap(origin: Double, anchor: UInt32) {
        let axis = ChartAxis(from: 0, to: 0)
        let geometry = ChartFrame(across: axis, up: axis).record(in: Self.area)
        let buckets = chart_buckets(over: geometry, page: 1, most: chart_most_buckets, from: origin)
        #expect(buckets.count == 3)
        #expect(buckets.size == 1)
        #expect(buckets.first == -1)
        #expect(buckets.number == anchor)
    }

    @Test(arguments: [(0, 5), (1, 4), (.infinity, 5)] as [(Float, UInt32)]) func aReductionWithoutRoomReservesNoOutput(page: Float, most: UInt32) {
        let axis = ChartAxis(from: 1, to: 2)
        let geometry = ChartFrame(across: axis, up: axis).record(in: Self.area)
        let buckets = chart_buckets(over: geometry, page: page, most: most, from: 0)
        #expect(buckets.count == 0)
        #expect(buckets.size(count: 1, role: .waveform) == 0)
    }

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

    @Test(arguments: [(0x1p30, 0x1p30 + 0.25, 0x1p30 + 0.5), (1 - 0x1p-52, 1 - 0x1p-53, 1)] as [(Double, Double, Double)]) func oppositeAxesKeepTheMiddleOfANarrowInterval(
        low: Double, middle: Double, high: Double
    ) {
        let frame = ChartFrame(across: ChartAxis(from: low, to: high), up: ChartAxis(from: high, to: low))
        let points = [CGPoint(x: 20, y: 10), CGPoint(x: 320, y: 160), CGPoint(x: 620, y: 310)]
        let values = [low, middle, high].map { value in SIMD2(repeating: value) }
        #expect(points.map { point in frame.values(at: point, in: Self.area) } == values)
        #expect(values.map { value in frame.place(of: value, in: Self.area) } == points)
    }

    @Test(arguments: [(1, 100, 10), (-1, -100, -10), (100, 1, 10), (-100, -1, -10)] as [(Double, Double, Double)]) func equalRatiosOccupyEqualDistances(start: Double, end: Double, middle: Double) {
        let axis = ChartAxis(from: start, to: end, transfer: .logarithmic)
        let frame = ChartFrame(across: axis, up: axis)
        let point = frame.place(of: SIMD2(repeating: middle), in: Self.area)
        #expect(abs(point.x - 320) < 1e-4)
        #expect(abs(point.y - 160) < 1e-4)
        let values = frame.values(at: CGPoint(x: 320, y: 160), in: Self.area)
        #expect(abs(values.x - middle) < 1e-5)
        #expect(abs(values.y - middle) < 1e-5)
    }

    @Test(arguments: [SIMD2(5, -2), SIMD2(0, 0), SIMD2(1e6, 0.5)] as [SIMD2<Double>]) func singletonAxesPlaceTheirValueAtTheCenterOfTheLattice(_ point: SIMD2<Double>) {
        let frame = ChartFrame(across: ChartAxis(from: point.x, to: point.x), up: ChartAxis(from: point.y, to: point.y))
        let lattice = ChartCells(size: 100).lattice(on: frame.record(in: Self.area))
        #expect(SIMD2(lattice.columns, lattice.rows) == SIMD2(4, 4))
        #expect(lattice.cell(at: point, in: frame) == SIMD2(lattice.columns / 2, lattice.rows / 2))
    }
}
