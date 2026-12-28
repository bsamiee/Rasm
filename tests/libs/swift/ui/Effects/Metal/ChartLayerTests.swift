internal import CoreGraphics
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import TestSupport
internal import Testing
internal import Vector
internal import VectorLayout
internal import simd

@testable internal import Effects

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Sheet {
    static let size = CGSize(width: 64, height: 64)
    static let red = SIMD4<Float>(1, 0, 0, 1)
    static let blue = SIMD4<Float>(0, 0, 1, 1)
    static let context = EffectContext(destination: .extendedLinearSRGB)
    static let unit = ChartFrame(across: ChartAxis(from: 0, to: 1), up: ChartAxis(from: 0, to: 1))

    let device: any MTLDevice

    init() throws { device = try GPU.current.device }

    func hit(_ layers: [any ChartLayer], at across: Double, _ up: Double, on frame: ChartFrame = unit) async throws -> ChartHit? {
        try await frame.hit(at: frame.place(of: SIMD2(across, up), in: CGRect(origin: .zero, size: Self.size)), of: layers, size: Self.size, on: Renderer.shared(for: device))
    }

    func color(_ layers: [any ChartLayer], at across: Double, _ up: Double, on frame: ChartFrame = unit, in context: EffectContext = context) async throws -> SIMD4<Float> {
        try await colors(layers, at: [SIMD2(across, up)], on: frame, in: context)[0]
    }

    func colors(_ layers: [any ChartLayer], at values: [SIMD2<Double>], on frame: ChartFrame = unit, in context: EffectContext = context) async throws -> [SIMD4<Float>] {
        let (output, session) = (try device.output(.rgba32, Int(Self.size.width), Int(Self.size.height)), ComputeEffectSession(device: device))
        let ring = try FrameRing(device: device, depth: .double)
        let ticket = try await ring.submit { graph throws(RenderingError) in try frame.encode(layers, into: output, size: Self.size, in: context, session: session, graph: &graph) }
        _ = try await ticket.completion()
        let picture = try output.raster(.rgba32)
        return values.map { value in frame.place(of: value, in: CGRect(origin: .zero, size: Self.size)) }.map { place in picture[Int(place.x), Int(place.y)] }
    }

    func marks(_ across: [Double], _ up: [Double], radius: Double = 6, color: ChartChannel = .color(.light(red)), crowding: MarkLayer.Crowding? = nil) throws -> MarkLayer {
        MarkLayer(MarkLayer.Rows(across: try ChartColumn(across, on: device), up: try ChartColumn(up, on: device), radius: .number(radius), color: color), crowding: crowding)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ChartLayerTests {
    @Test(arguments: [(0.25, 0.25, 0), (0.75, 0.75, 2), (0.25, 0.75, nil)] as [(Double, Double, Int?)]) func aClickNamesTheMarkOnTop(across: Double, up: Double, row: Int?) async throws {
        let sheet = try Sheet()
        let hit = try await sheet.hit([sheet.marks([0.25, 0.75, 0.75], [0.25, 0.75, 0.75])], at: across, up)
        #expect(hit?.row == row)
    }

    @Test func aClickNamesTheUpperOfTwoLayers() async throws {
        let sheet = try Sheet()
        let bar = BarLayer(BarLayer.Rows(across: (low: .number(0), high: .number(1)), up: (low: .number(0), high: try ChartColumn([Float(0.5)], on: sheet.device))))
        let layers: [any ChartLayer] = [bar, try sheet.marks([0.25], [0.25])]
        let (over, beside) = (try await sheet.hit(layers, at: 0.25, 0.25), try await sheet.hit(layers, at: 0.75, 0.25))
        #expect(over?.layer == 1)
        #expect(beside?.layer == 0)
        #expect(beside?.row == 0)
    }

    @Test func aMomentInTheseYearsStandsAtItsPixel() async throws {
        let sheet = try Sheet()
        let start = 1_798_000_000.0
        let frame = ChartFrame(across: ChartAxis(from: start, to: start + 64), up: ChartAxis(from: 0, to: 1))
        let marks = try sheet.marks([start + 16.5, start + 48.5], [0.5, 0.5], radius: 1.5)
        let (seen, beside) = (try await sheet.hit([marks], at: start + 48.5, 0.5, on: frame), try await sheet.hit([marks], at: start + 45.5, 0.5, on: frame))
        #expect(seen?.row == 1)
        #expect(beside == nil)
    }

    @Test func aSignalKeepsItsLatestValuesAndLeavesAnEarlierPictureAlone() async throws {
        let sheet = try Sheet()
        let signal = try ChartSignal<Float>(keeping: 4, on: sheet.device)
        let first = try signal.append([0.1, 0.3, 0.5, 0.7])
        let next = try signal.append([0.9, 0.2])
        func layer(_ column: ChartColumn) -> MarkLayer { MarkLayer(MarkLayer.Rows(across: column, up: .number(0.5), radius: .number(2))) }
        let (early, late) = (try await sheet.hit([layer(first)], at: 0.1, 0.5), try await sheet.hit([layer(next)], at: 0.2, 0.5))
        let dropped = try await sheet.hit([layer(next)], at: 0.1, 0.5)
        #expect(early?.row == 0)
        #expect(late?.row == 3)
        #expect(dropped == nil)
    }

    @Test(arguments: [ChartCells.Measure.count, .value(.number(3), .sum)]) func aCellShowsWhatItsRowsAddUpTo(measure: ChartCells.Measure) async throws {
        let sheet = try Sheet()
        let (across, up) = (try ChartColumn([Float](repeating: 0.3, count: 8), on: sheet.device), try ChartColumn([Float](repeating: 0.3, count: 8), on: sheet.device))
        let most: Float = measure == .count ? 8 : 24
        let bins = BinLayer(across: across, up: up, colors: ColorScale(0...most, colors: [Sheet.red, Sheet.blue]), cells: ChartCells(size: 16, measure: measure))
        let (filled, empty) = (try await sheet.color([bins], at: 0.3, 0.3), try await sheet.color([bins], at: 0.8, 0.8))
        let (read, beside) = (try await sheet.hit([bins], at: 0.3, 0.3), try await sheet.hit([bins], at: 0.8, 0.8))
        #expect(simd_distance(filled, Sheet.blue) < 0.01)
        #expect(empty == .zero)
        #expect(read?.value == Double(most))
        #expect(read?.rows == 8)
        #expect(read?.across == 0.25...0.5)
        #expect(beside == nil)
    }

    @Test func aCellOfTwoCategoriesMixesTheirColorsByTheirRows() async throws {
        let sheet = try Sheet()
        let place = try ChartColumn([Float](repeating: 0.3, count: 4), on: sheet.device)
        let categories = try ChartColumn([UInt8(0), 0, 0, 1], on: sheet.device)
        let bins = BinLayer(across: place, up: place, colors: ColorScale(0...4, colors: [SIMD4(1, 1, 1, 1)]), cells: ChartCells(size: 16, measure: .categories(categories, colors: [.light(Sheet.red), .light(Sheet.blue)])))
        let mixed = try await sheet.color([bins], at: 0.3, 0.3)
        #expect(simd_distance(mixed, SIMD4(0.75, 0, 0.25, 1)) < 0.01)
    }

    @Test(arguments: [(EffectColor.stated(.primary), true), (.light(Sheet.red), false)]) func aBarFollowsItsAppearanceUnlessItsColorIsGivenInNumbers(color: EffectColor, follows: Bool) async throws {
        let sheet = try Sheet()
        let bar = BarLayer(BarLayer.Rows(across: (low: .number(0), high: .number(1)), up: (low: .number(0), high: .number(1)), color: .color(color)))
        let day = try await sheet.color([bar], at: 0.5, 0.5, in: EffectContext(colorScheme: .light, destination: .extendedLinearSRGB))
        let night = try await sheet.color([bar], at: 0.5, 0.5, in: EffectContext(colorScheme: .dark, destination: .extendedLinearSRGB))
        #expect((day != night) == follows)
    }

    @Test(arguments: [(2, true), (40, false)]) func marksGiveWayWhereManyMeet(count: Int, isShown: Bool) async throws {
        let sheet = try Sheet()
        let places = [Double](repeating: 0.3, count: count)
        let layer = try sheet.marks(places, places, crowding: MarkLayer.Crowding(.init(handover: SIMD2(8, 16), thinning: 0), cells: ChartCells(size: 16)))
        let hit = try await sheet.hit([layer], at: 0.3, 0.3)
        #expect((hit != nil) == isShown)
    }

    @Test(arguments: [(0.25, 1), (0.75, 2)]) func aClickOnATreemapNamesTheInnermostTile(across: Double, row: Int) async throws {
        let sheet = try Sheet()
        let halves = [TreemapTile(across: 0...0.5, up: 0...1, color: .light(Sheet.red)), TreemapTile(across: 0.5...1, up: 0...1, color: .light(Sheet.blue))]
        let layer = try BarLayer([TreemapTile(across: 0...1, up: 0...1, color: .light(.one), children: halves)], on: sheet.device)
        let hit = try await sheet.hit([layer], at: across, 0.5)
        #expect(hit?.row == row)
    }

    @Test(arguments: [(0.25, 0), (0.75, 1)]) func aMarkOneStateLacksFadesWhileTheOthersMove(across: Double, row: Int) async throws {
        let sheet = try Sheet()
        var layer = try sheet.marks([0.25, 0.75], [0.5, 0.5])
        (layer.earlier, layer.progress) = (try sheet.marks([0.25], [0.5]).rows, 0.5)
        let hit = try await sheet.hit([layer], at: across, 0.5)
        let color = try await sheet.color([layer], at: across, 0.5)
        #expect(hit?.row == row)
        #expect(abs(color.w - (row == 0 ? 1 : 0.5)) < 0.01)
    }

    @Test(arguments: [(SIMD2<Float>(1, 0), Double.pi / 2), (SIMD2(0, -1), 0), (SIMD2(0, 1), .pi)]) func anArrowPointsWhereItsFieldRuns(vector: SIMD2<Float>, turn: Double) async throws {
        let sheet = try Sheet()
        let vectors = try sheet.device.texture(.rgba32, 8, 8) { _, _ in SIMD4(vector.x, vector.y, 0, 1) }
        let field = FlowField(ChartPicture(vectors, across: 0...1, up: 0...1), second: .down)
        let arrows = ArrowLayer(field, spacing: 32, lengths: 0...1, radius: 6, colors: ColorScale(0...1, colors: [Sheet.red]))
        let ahead = SIMD2(sin(turn), cos(turn)) * 0.14
        let (tip, tail) = (try await sheet.color([arrows], at: 0.25 + ahead.x, 0.25 + ahead.y), try await sheet.color([arrows], at: 0.25 - ahead.x, 0.25 - ahead.y))
        let read = try await sheet.hit([arrows], at: 0.25, 0.25)
        #expect(tip.w > 0.5)
        #expect(tail.w < 0.5)
        #expect(read?.value == 1)
        #expect(abs((read?.turn?.radians ?? .nan) - turn) < 1e-6)
    }

    @Test func aTrailRunsAheadWithTimeAndReturnsToWhereItWas() async throws {
        let sheet = try Sheet()
        let vectors = try sheet.device.texture(.rgba32, 8, 8) { x, _ in x < 4 ? SIMD4(1, 0, 0, 1) : SIMD4(.nan, .nan, 0, 1) }
        let field = FlowField(ChartPicture(vectors, across: 0...1, up: 0...1))
        func trails(at time: Double) -> TrailLayer {
            TrailLayer(field, time: time, speed: 0.2, spacing: 8, life: 1...1, tail: 0.5, stroke: VectorStroke(width: 2), colors: ColorScale(0...1, colors: [Sheet.red]))
        }
        let places = (0..<16).flatMap { row in (0..<16).map { column in SIMD2(Double(column) + 0.5, Double(row) + 0.5) / 16 } }
        let (first, later, again) = (
            try await sheet.colors([trails(at: 3)], at: places), try await sheet.colors([trails(at: 3.4)], at: places), try await sheet.colors([trails(at: 3)], at: places)
        )
        let unmeasured = zip(places, first).filter { place, _ in place.x > 0.7 }.map(\.1)
        #expect(first.contains { color in color.w > 0.5 })
        #expect(first != later)
        #expect(first == again)
        #expect(unmeasured.allSatisfy { color in color == .zero })
    }

    @Test(arguments: [(2.0, 0.25, 0), (6, 0.75, 1), (2, 0.75, nil), (4, 0.25, nil)] as [(Double, Double, Int?)]) func aClickNamesTheLineAndAMissingSampleLeavesAGap(
        across: Double, up: Double, line: Int?
    ) async throws {
        let sheet = try Sheet()
        let lower: [Float] = [0.25, 0.25, 0.25, 0.25, .nan, .nan, 0.25, 0.25, 0.25]
        let upper = [Float](repeating: .nan, count: 5) + [0.75, 0.75, 0.75, 0.75]
        let series = SeriesLayer(try [lower, upper].map { samples in SeriesLayer.Line(try ChartColumn(samples, on: sheet.device), width: 4) })
        let frame = ChartFrame(across: ChartAxis(from: 0, to: 8), up: ChartAxis(from: 0, to: 1))
        let hit = try await sheet.hit([series], at: across, up, on: frame)
        #expect(hit?.item == line)
        #expect(hit.map(\.row) == line.map { _ in Int(across) })
        #expect(hit.map(\.value) == line.map { _ in up })
    }

    @Test func aLiveLineKeepsCountingWhereItsSignalForgetsTheOldest() async throws {
        let sheet = try Sheet()
        let signal = try ChartSignal<Float>(keeping: 4, on: sheet.device)
        let series = SeriesLayer([SeriesLayer.Line(try signal.append([0, 0, 0.1, 0.3, 0.5, 0.7]), width: 4)])
        let samples = try await series.samples(at: 4, on: Renderer.shared(for: sheet.device))
        #expect(samples.first??.across == 4...4)
        #expect(samples.first??.value == Double(Float(0.5)))
    }

    @Test func linesOfChalkAndOfEvenInkShareALayer() async throws {
        let sheet = try Sheet()
        func line(_ level: Float, _ medium: vector_medium?) throws -> SeriesLayer.Line {
            SeriesLayer.Line(try ChartColumn([Float](repeating: level, count: 9), on: sheet.device), width: 12, medium: medium, color: .light(Sheet.red))
        }
        let layer = SeriesLayer([try line(0.25, .chalk), try line(0.75, nil)])
        let frame = ChartFrame(across: ChartAxis(from: 0, to: 8), up: ChartAxis(from: 0, to: 1))
        let along = Array(stride(from: 1.0, to: 7, by: 0.25))
        let chalk = try await sheet.colors([layer], at: along.map { place in SIMD2(place, 0.25) }, on: frame).map(\.w)
        let even = try await sheet.colors([layer], at: along.map { place in SIMD2(place, 0.75) }, on: frame).map(\.w)
        #expect(even.allSatisfy { ink in ink > 0.99 })
        #expect(chalk.contains { ink in ink > 0.05 })
        #expect(chalk.contains { ink in ink < 0.95 })
    }

    @Test func aTranslucentLineKeepsOneToneWhereItCrossesItself() async throws {
        let sheet = try Sheet()
        let samples = (0..<4_096).map { index in Float(index % 2) }
        let series = SeriesLayer([SeriesLayer.Line(try ChartColumn(samples, on: sheet.device), width: 2, color: .light(SIMD4(1, 0, 0, 0.5)))])
        let color = try await sheet.color([series], at: 2_048, 0.5, on: ChartFrame(across: ChartAxis(from: 0, to: 4_096), up: ChartAxis(from: 0, to: 1)))
        #expect(simd_distance(color, SIMD4(0.5, 0, 0, 0.5)) < 0.01)
    }

    @Test func aBandFillsFromItsLineToItsLevel() async throws {
        let sheet = try Sheet()
        let line = SeriesLayer.Line(try ChartColumn([Float](repeating: 0.75, count: 9), on: sheet.device), width: 1)
        let layer = SeriesLayer([line], bands: [SeriesLayer.Band(upper: 0, level: 0.25, colors: ColorScale(0...1, colors: [Sheet.blue]))])
        let frame = ChartFrame(across: ChartAxis(from: 0, to: 8), up: ChartAxis(from: 0, to: 1))
        let (inside, beneath) = (try await sheet.color([layer], at: 4, 0.5, on: frame), try await sheet.color([layer], at: 4, 0.1, on: frame))
        #expect(simd_distance(inside, Sheet.blue) < 0.01)
        #expect(beneath == .zero)
    }

    @Test(arguments: [(0.25, true), (0.75, false)]) func aWaveformChangesColorAtItsPlayhead(share: Double, isPlayed: Bool) async throws {
        let sheet = try Sheet()
        let samples = (0..<1_024).map { index in index % 2 == 0 ? Float(0.8) : -0.8 }
        let wave = WaveformLayer(try ChartColumn(samples, on: sheet.device), bar: 4, gap: 0, playhead: 0.5, played: .light(Sheet.red), remaining: .light(Sheet.blue))
        let frame = ChartFrame(across: ChartAxis(from: 0, to: 1_024), up: ChartAxis(from: -1, to: 1))
        let (loud, silent) = (try await sheet.color([wave], at: share * 1_024, 0.2, on: frame), try await sheet.color([wave], at: share * 1_024, 0.95, on: frame))
        #expect(simd_distance(loud, isPlayed ? Sheet.red : Sheet.blue) < 0.02)
        #expect(silent == .zero)
    }
}
