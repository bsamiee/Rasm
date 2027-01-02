internal import CustomDump
internal import Fixtures
internal import Rendering
internal import Testing
internal import VectorLayout
internal import simd

@testable internal import Vector

// --- [FIXTURES] ------------------------------------------------------------------------

private func area(_ start: SIMD2<Float>, _ control: SIMD2<Float>, _ end: SIMD2<Float>) -> Float { (2 * simd_cross(start, control).z + 2 * simd_cross(control, end).z + simd_cross(start, end).z) / 6 }

private func point(on curve: [SIMD2<Float>], at ratio: Float) -> SIMD2<Float> {
    curve.count > 1 ? point(on: zip(curve, curve.dropFirst()).map { first, second in first + (second - first) * ratio }, at: ratio) : curve[0]
}

private func hand(at place: Float, pressing pressure: Float = 0.7, turned degrees: Float = 0) -> vector_pen_sample {
    let angle = degrees * .pi / 180
    return vector_pen_sample(place: SIMD2(place, 0), distance: place, pressure: pressure, altitude: 1, azimuth: angle, roll: angle, time: place / 400, values: .zero)
}

// --- [TESTS] ---------------------------------------------------------------------------

struct VectorPathTests {

    // --- [CURVES]

    @Test(
        arguments: [(SIMD2(0, 0), SIMD2(10, 20), SIMD2(20, 0)), (SIMD2(5, 2), SIMD2(35, 22), SIMD2(15, -8)), (SIMD2(5, 2), SIMD2(25, 22), SIMD2(5, 2)), (SIMD2(5, 2), SIMD2(15, 2), SIMD2(25, 12))]
            as [(SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)]) func aCurveIsCutWhereItTurnsBackAndKeepsItsArea(start: SIMD2<Float>, control: SIMD2<Float>, end: SIMD2<Float>)
    {
        let pieces = VectorSegment.monotonicQuadratics(from: start, control: control, to: end)
        let turning = pieces.filter { piece in simd_distance(piece.p1, simd_clamp(piece.p1, simd_min(piece.p0, piece.p2), simd_max(piece.p0, piece.p2))) > 1e-4 }
        let areas = pieces.map { piece in area(piece.p0, piece.p1, piece.p2) }
        #expect(turning.isEmpty)
        #expect(abs(areas.reduce(0, +) - area(start, control, end)) < 1e-2)
    }

    @Test(arguments: [1, 0.25, 0.01] as [Float]) func aCubicIsDrawnWithinItsTolerance(tolerance: Float) {
        let cubic: [SIMD2<Float>] = [SIMD2(0, 0), SIMD2(0, 80), SIMD2(80, -80), SIMD2(80, 0)]
        let pieces = VectorSegment.cubic(cubic[0], cubic[1], cubic[2], cubic[3]).quadratics(within: tolerance)
        let distances = (0...256).map { step -> Float in
            let position = Float(step) / 256 * Float(pieces.count)
            let index = min(Int(position), pieces.count - 1)
            let piece = pieces[index]
            return simd_distance(point(on: [piece.p0, piece.p1, piece.p2], at: position - Float(index)), point(on: cubic, at: Float(step) / 256))
        }
        #expect(distances.filter { distance in distance > tolerance + 1e-4 } == [])
    }

    @Test(arguments: [0, -1, .nan, .infinity] as [Float]) func aToleranceNoCurveCanKeepGivesNoPieces(tolerance: Float) {
        let pieces = VectorSegment.cubic(.zero, SIMD2(0, 10), SIMD2(10, -10), SIMD2(10, 0)).quadratics(within: tolerance)
        #expect(pieces.isEmpty)
    }

    @Test(arguments: [1, 0x1p-80, 0x1p80] as [Float]) func aCubicIsCutAtTheSamePlacesHoweverSmallOrLargeItIs(scale: Float) {
        let pieces = VectorSegment.cubic(.zero, SIMD2(0, scale), SIMD2(scale, -scale), SIMD2(scale, 0)).quadratics(within: scale / 100)
        expectNoDifference(pieces.map { piece in SIMD2<Double>(piece.p2) / Double(scale) }, [SIMD2(5.0 / 32, 9.0 / 32), SIMD2(0.5, 0), SIMD2(27.0 / 32, -9.0 / 32), SIMD2(1, 0)])
    }

    @Test func aCubicAtTheLargestCoordinateKeepsItsControlFinite() {
        let edge = Float.greatestFiniteMagnitude
        let pieces = VectorSegment.cubic(SIMD2(edge, 0), SIMD2(edge, 4), SIMD2(edge, 4), SIMD2(edge, 0)).quadratics(within: 1, depth: 0)
        expectNoDifference(pieces.map(\.p1), [SIMD2(edge, 6)])
    }

    // --- [LINES]

    @Test(
        arguments: [
            (0, [], [], []), (0.375, [SIMD2(0, 0), SIMD2(15, 0)], [1, 2], [0, 15]), (0.75, [SIMD2(0, 0), SIMD2(30, 0)], [1, 3], [0, 30]),
            (0.875, [SIMD2(0, 0), SIMD2(30, 0), SIMD2(30, 5)], [1, 3, 2], [0, 30, 35]), (1, [SIMD2(0, 0), SIMD2(30, 0), SIMD2(30, 10)], [1, 3, 1], [0, 30, 40])
        ] as [(Float, [SIMD2<Float>], [Float], [Float])]) func aLineShownInPartEndsAtItsShareOfTheWay(shown: Float, places: [SIMD2<Float>], widths: [Float], distances: [Float])
    {
        let points: [VectorLine.Point] = [.init(.zero), .init(.zero), .init(SIMD2(30, 0), width: 3), .init(SIMD2(30, 10))]
        let stations = VectorLine(points, stroke: VectorStroke(width: 1), color: .one, shown: shown).stations.flatMap(\.self)
        expectNoDifference(stations.map(\.point.place), places)
        expectNoDifference(stations.map(\.point.width), widths)
        expectNoDifference(stations.map(\.distance), distances)
    }

    @Test func trimmingAPressedStrokeKeepsTheBrushAtItsOriginalDistance() throws {
        let pen = VectorPenLine(path: VectorPath([.line(.zero, SIMD2(12, 0))]), samples: [hand(at: 0, pressing: 0), hand(at: 3, pressing: 1), hand(at: 12, pressing: 0)])
        let full = try VectorLine(pen, width: 2, color: .one) { point in point.x == 3 ? 4 : 1 }
        var trimmed = full
        trimmed.shown = 0.5
        let points = trimmed.stations.flatMap(\.self)
        expectNoDifference(points.map(\.distance), [0, 3, 6])
        expectNoDifference(points.map(\.point.width), [1, 4, 3])
        expectNoDifference(trimmed.stroke.style.stations, full.stroke.style.stations)
        #expect(full.stroke.style.stations.contains { $0.position == 0.25 })
    }

    @Test(arguments: [true, false]) func anOffsetOutsideTheColumnNamesItsStroke(dash: Bool) throws {
        let high = Int(UInt32.max) + 1
        let stroke = VectorStroke(width: 2)
        let error = try #require(throws: RenderingError.self) { try stroke.placed(firstDash: dash ? high : 9, firstStation: dash ? 9 : high, row: 3) }
        #expect(error.refusal?.place == (dash ? "strokes.first_dash[3]" : "strokes.first_station[3]"))
        #expect(error.refusal?.value == Double(high))
        let valid = try stroke.placed(firstDash: 3, firstStation: 9)
        #expect(valid.first_dash == 3 && valid.first_station == 9)
    }

    // --- [MARKS]

    @Test func marksStandAtTheirSpacingFromTheStartOfAPath() throws {
        let marks = try VectorPath([.line(.zero, SIMD2(10, 0))]).placements(every: 4)
        expectNoDifference(marks.map { mark in SIMD4(mark.place.x, mark.place.y, mark.tangent.x, mark.distance) }, [SIMD4(0, 0, 1, 0), SIMD4(4, 0, 1, 4), SIMD4(8, 0, 1, 8)])
    }

    // --- [CLEARANCE]

    @Test func whatIsClearedAwayLeavesALineAndAnArcOnTheirOwnCurves() throws {
        let radius: Float = 8
        var path = VectorPath([.line(SIMD2(0, 1), SIMD2(radius, 1))])
        path.move(to: SIMD2(radius, 0))
        path.addConic(to: SIMD2(0, radius), control: SIMD2(radius, radius), weight: Float(0.5).squareRoot())
        let distances = (0..<64).map { pixel in SIMD4<Float>(Float(pixel % 8) - 3.5, 0, 0, 0) }
        let kept = try path.clearing(distances, width: 8, by: 0)
        try #require(kept.count == 2)
        let places = kept.map { path in [path.points.first, path.points.last].compactMap(\.self) }
        let expected: [[SIMD2<Float>]] = [[SIMD2(4, 1), SIMD2(radius, 1)], [SIMD2(radius, 0), SIMD2(4, Float(48).squareRoot())]]
        expectNoDifference(zip(places, expected).map { ends, wanted in zip(ends, wanted).map { end, place in end.snapped(to: place, within: 1e-3) } }, expected)
        let arc = kept[1]
        #expect(kept[0].weights.isEmpty)
        #expect(arc.verbs == [.move] + arc.weights.map { _ in .conic })
        let middles = arc.weights.enumerated().map { index, weight -> Float in
            let (start, control, end) = (arc.points[2 * index], arc.points[2 * index + 1], arc.points[2 * index + 2])
            let sum: SIMD2<Float> = start + end + control * (2 * weight)
            return simd_length(sum) / (2 + 2 * weight)
        }
        #expect(!middles.isEmpty)
        #expect(middles.allSatisfy { middle in abs(middle - radius) < 1e-3 })
    }

    // --- [BLENDS]

    @Test(arguments: [(1, 1, [8]), (3, 1, [4, 8, 12]), (3, 2, [1, 4, 9])] as [(UInt32, Float, [Float])]) func aBlendStepsFromOnePathToAnotherByItsExponent(
        steps: UInt32, exponent: Float, heights: [Float]
    ) throws {
        let (bottom, top) = (VectorPath([.line(.zero, SIMD2(10, 0))]), VectorPath([.line(SIMD2(0, 16), SIMD2(10, 16))]))
        let ends = try bottom.blended(to: top, steps: steps, spacing: 1, exponent: exponent).map { path in [path.points.first, path.points.last].compactMap(\.self) }
        let expected = heights.map { height in [SIMD2(0, height), SIMD2(10, height)] }
        try #require(ends.map(\.count) == expected.map(\.count))
        expectNoDifference(zip(ends, expected).map { pair in zip(pair.0, pair.1).map { end, place in end.snapped(to: place, within: 64 * .ulpOfOne) } }, expected)
    }

    @Test func theFirstOfTwoPathsThatCannotBlendIsRefused() throws {
        let unplaced = VectorPath([.line(SIMD2(0, 0), SIMD2(.nan, 0))])
        let doubled = VectorPath([.line(SIMD2(.nan, 4), SIMD2(10, 0)), .line(SIMD2(0, 4), SIMD2(10, 4))])
        let refusal = try #require(throws: RenderingError.self) { try unplaced.blended(to: doubled, steps: 1, spacing: 1) }.refusal
        #expect(refusal?.place == "paths.points[1]")
    }

    // --- [HANDS]

    @Test func anEmptyHandHasNoFittedPath() { #expect(throws: RenderingError.unmet(.parameters)) { try VectorPenLine.fitted(to: []) } }

    @Test(arguments: [(-1, -1), (0, -1), (0, 1), (0, 0)]) func aNativeBlockNeedsItsEntireHeaderAndSpaceForItsPath(measured: Int, written: Int) {
        let header = unsafe MemoryLayout<vector_paths>.size
        #expect(throws: RenderingError.unavailable(.plan)) {
            try VectorPenLine.made { _, _, storage, size, _ in
                var block = unsafe vector_paths()
                unsafe block.path_count = 1
                let destination = unsafe size >= header ? storage : nil
                unsafe destination?.storeBytes(of: block, as: vector_paths.self)
                return unsafe storage == nil ? header + measured : size + written
            }
        }
    }

    @Test(arguments: [Float.zero, -1, .infinity, .nan]) func aConicRequiresAPositiveFiniteWeight(weight: Float) {
        let rows = [vector_path(verb_count: 2, sample_count: 0, seed: 0)]
        let verbs: [vector_verb] = [.move, .conic]
        let points: [SIMD2<Float>] = [.zero, SIMD2(0, 1), SIMD2(1, 1)]
        #expect(throws: RenderingError.unavailable(.plan)) { try VectorPath.paths(rows.span, verbs: verbs.span, points: points.span, weights: [weight].span) }
    }

    @Test(arguments: [(0, 1, 0), (1, 0, 0), (1, 2, 0), (1, 1, 1), (2, 1, 0)]) func aMoveNeedsOneVerbOnePointAndNoWeights(verbs: Int, points: Int, weights: Int) {
        let rows = [vector_path(verb_count: 1, sample_count: 0, seed: 0)]
        let moves = [vector_verb](repeating: .move, count: verbs)
        let places = [SIMD2<Float>](repeating: .zero, count: points)
        let conics = [Float](repeating: 1, count: weights)
        #expect(throws: RenderingError.unavailable(.plan)) { try VectorPath.paths(rows.span, verbs: moves.span, points: places.span, weights: conics.span) }
    }

    @Test(arguments: [(-1, [0, 10]), (4, [0, 10.0 / 3, 20.0 / 3, 10]), (5, [0, 5, 10])] as [(Float, [Float])]) func aHandIsReadNoFartherApartThanItsSpacing(spacing: Float, distances: [Float]) throws {
        let line = VectorPenLine(path: VectorPath(), samples: [hand(at: 0, pressing: 0, turned: 179), hand(at: 10, pressing: 1, turned: -179)])
        let read = try line.sampling(every: spacing) { place in SIMD4(place.x, 0, 0, 1) }.samples
        try #require(read.count == distances.count)
        let expected = distances.map { distance in SIMD4(distance, distance, distance / 10, distance) }
        let found = read.map { sample in SIMD4(sample.place.x, sample.distance, sample.pressure, sample.values.x) }
        expectNoDifference(zip(found, expected).map { sample, wanted in sample.snapped(to: wanted, within: 16 * .ulpOfOne) }, expected)
        #expect(read.filter { sample in abs(sample.azimuth) < 178 * .pi / 180 || abs(sample.roll) < 178 * .pi / 180 } == [])
    }

    @Test(arguments: [Float.leastNormalMagnitude, -.infinity, .infinity, .nan]) func anInvalidSpacingIsRefusedBeforeSampling(spacing: Float) {
        let line = VectorPenLine(path: VectorPath(), samples: [hand(at: 0), hand(at: 10)])
        #expect(throws: RenderingError.unmet(.parameters)) {
            try line.sampling(every: spacing) { _ in
                Issue.record("The field was read")
                return .zero
            }
        }
    }

    @Test func aHandIsMeasuredFromStrokesLongEnoughAlone() throws {
        let (first, second) = ((0..<4).map { step in hand(at: Float(step) * 20) }, (4..<8).map { step in hand(at: Float(step) * 20) })
        let usual = vector_hand.hatching
        #expect(try usual.measured(from: [first, second]).pressure == usual.pressure)
        #expect(try abs(usual.measured(from: [first + second]).pressure - 0.7) < 4 * .ulpOfOne)
    }
}
