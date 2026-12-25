internal import Rendering
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct PlotDomainTests {
    @Test(arguments: [0, 5, -3, 1e-30, 1e30, .greatestFiniteMagnitude, .leastNonzeroMagnitude] as [Float]) func aSeriesOfOneValueIsDrawnInTheMiddle(_ value: Float) throws {
        let axis = try (value...value).axis()
        #expect(axis.y.isNormal)
        #expect(abs((value - axis.x) / axis.y - 0.5) < 0.001)
    }

    @Test(arguments: [(2...6, SIMD2(2, 4)), (0...0.001, SIMD2(0, 0.001)), (-1e30...1e30, SIMD2(-1e30, 2e30))] as [(ClosedRange<Float>, SIMD2<Float>)]) func aSpanWithAnExtentIsKept(
        _ span: ClosedRange<Float>, _ axis: SIMD2<Float>
    ) throws { #expect(try span.axis() == axis) }

    @Test(arguments: [1...(1 as Float).nextUp, 0...Float.leastNonzeroMagnitude, 16_777_216...(16_777_216 as Float).nextUp]) func aSpanTooSmallToDivideByIsDrawnAsOneValue(
        _ span: ClosedRange<Float>
    ) throws {
        let axis = try span.axis()
        #expect(axis.y > span.upperBound * 0.05)
        #expect(axis.x < span.lowerBound)
    }

    @Test(arguments: [-.infinity...0, 0...(.infinity), -.greatestFiniteMagnitude...(.greatestFiniteMagnitude)] as [ClosedRange<Float>]) func aSpanWithoutMeaningIsRefused(_ span: ClosedRange<Float>) {
        #expect(throws: RenderingError.unmet(.parameters)) { try span.axis() }
    }

    @Test func aRegionGivenFromItsFarCornerCoversTheSameArea() throws { #expect(try PlotRegion(minimum: SIMD2(4, 1), extent: SIMD2(-3, 2)) == PlotRegion(minimum: SIMD2(1, 1), extent: SIMD2(3, 2))) }

    @Test(arguments: [(SIMD2(5, -2), SIMD2(8, 8)), (SIMD2(0, 0), SIMD2(0, 3)), (SIMD2(1e6, 0.5), SIMD2(64, 16))] as [(SIMD2<Float>, SIMD2<UInt32>)]) func pointsAtOnePlaceFallIntoACellOfTheirGrid(
        _ point: SIMD2<Float>, _ dimensions: SIMD2<UInt32>
    ) throws {
        let grid = try ChartVisualization.DensityGrid(origin: point, dimensions: dimensions, cellSize: 0)
        let cell = (point - grid.origin) / grid.cellSize
        #expect(cell.x >= 0 && cell.y >= 0 && cell.x < Float(grid.dimensions.x) && cell.y < Float(grid.dimensions.y))
    }

    @Test func aRampWithoutColorsDrawsNothing() throws { #expect(try VisualizationRamp([]).stops == [.zero]) }

    @Test func aLightWithoutADirectionAddsNoLight() throws {
        let light = try RasterVisualization.TerrainLight(toward: .zero, weight: 2)
        #expect(light.weight == 0)
        #expect(light.toward == SIMD3(0, 0, 1))
    }

    @Test(arguments: [(0...0, 0, 0), (0...0, 3, 1), (0...10, 5, 0.5), (0...10, 25, 2.5), (-.infinity...5, 1, 0)] as [(ClosedRange<Float>, Float, Float)]) func aGoalOfZeroIsFullOnceAnythingIsDone(
        _ goal: ClosedRange<Float>, _ done: Float, _ share: Float
    ) { #expect(goal.share(of: done) == share) }

    @Test func overlappingGlyphsAreEachRevealedOnce() {
        let kept = [9..<19, 0..<10, 12..<14, 19..<25, 30..<30, 26..<(.infinity)].enumerated().map { index, span in (index, span as Range<Float>) }.separated { $0.1 }
        #expect(kept.map(\.span) == [0..<10, 10..<19, 19..<25])
        #expect(kept.map(\.element.0) == [1, 0, 3])
    }
}
