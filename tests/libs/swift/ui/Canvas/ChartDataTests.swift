internal import Algorithms
internal import Charts
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import OrderedCollections
internal import SwiftUI
internal import Testing

@testable internal import Canvas

// --- [FIXTURES] ------------------------------------------------------------------------

private func samples(_ positions: some Sequence<Double>, _ value: (Double) -> Double?) -> [ChartSeries<Double>.Sample] { positions.map { position in .init(position, value(position)) } }

private func slice(_ data: ChartData<Double>, style: SeriesPlotStyle) -> SeriesMarks<Double>.Slice {
    SeriesMarks<Double>.Slice(data, style: style, visible: nil, columns: 100, size: CGSize(width: 200, height: 100), filling: 0.8)
}

extension ChartData {
    fileprivate func readings(for style: SeriesPlotStyle = .line()) -> SeriesReadings<Position> {
        SeriesReadings(self, positions: .init("Input"), values: .init("Weight"), style: style, calendar: Calendar(identifier: .gregorian))
    }

    fileprivate func rows(includingGaps: Bool = true) -> [[String]] { table(positions: "X", series: "S", values: "Y", includingGaps: includingGaps, locale: .testPOSIX) }

    fileprivate var stack: [ClosedRange<Double>] { bars(inBands: false, stacking: .standard, filling: 1).map(\.along) }
}

extension SeriesReadings { fileprivate func entries(at position: Position.PrimitivePlottable) -> [ChartReading.Entry]? { reading(of: position, in: .testPOSIX)?.entries } }

extension ChartData.LineMarks { fileprivate var count: Int { lines.count + bridges.count + points.count } }

// --- [TESTS] ---------------------------------------------------------------------------

struct ChartDataTests {

    // --- [SERIES]

    @Test func seriesOfOneNameStayApartAndNoRunCrossesAMissingSample() {
        let data: ChartData<Double> = [ChartSeries("Heat", samples: [.init(0, 10), .init(1, nil), .init(2, 30)]), ChartSeries("Heat", samples: [.init(0, 20)])]
        let observed = data.samples(in: nil)
        expectNoDifference(observed.map(\.series), [0, 0, 1])
        expectNoDifference(Set(observed.map { SIMD2($0.series, $0.run) }).count, 3)
        let marks = data.lineMarks(in: nil, columns: 10)
        expectNoDifference(marks.bridges.map(\.position), [0, 2])
        expectNoDifference(Set(marks.points.map(\.run)).count, 3)
        expectNoDifference(data.readings[1]?.map { source in data.observation(source) }, [nil])
    }

    @Test func statedIdentifierIsKeptByItsFirstSeriesAlone() {
        let sample: [ChartSeries<Double>.Sample] = [.init(0, 10)]
        let data: ChartData<Double> = [ChartSeries("CPU", samples: sample), ChartSeries("CPU", samples: sample, id: 0), ChartSeries("CPU", samples: sample, id: 0)]
        expectNoDifference(data.series.map(\.id), [1, 0, 3])
    }

    @Test(arguments: [([2, 2], [0...2, 2...4]), ([-2, 2], [-2...0, 0...2]), ([2, nil, 3], [0...2, 2...5])] as [([Double?], [ClosedRange<Double>])]) func samplesAtOnePlaceStackInOrderBySign(
        values: [Double?], stack: [ClosedRange<Double>]
    ) { expectNoDifference(ChartData([ChartSeries("Run", samples: values.map { value in .init(1, value) })]).stack, stack) }

    @Test func aGroupedBarReservesOnlyDrawableSlotsAndKeepsItsSymbol() {
        let data: ChartData<Double> = [
            ChartSeries("A", samples: [.init(1, 2), .init(2, 4)], style: .init(symbol: .square)), ChartSeries("Empty", samples: [.init(1, nil)]),
            ChartSeries("B", samples: [.init(1, 3), .init(100, 5)])
        ]
        let bars = data.bars(inBands: false, stacking: nil, filling: 0.5)
        expectNoDifference(bars.map(\.observation.series), [0, 2, 0, 2])
        expectNoDifference(bars.map(\.across), [0.8125...0.9375, 1.0625...1.1875, 1.8125...1.9375, 100.0625...100.1875])
        expectNoDifference(data.symbols(differentiatesWithoutColor: false), [0: .square])
        expectNoDifference(data.symbols(differentiatesWithoutColor: true)[2], .diamond)
    }

    @Test(arguments: [false, true]) func barsRetainTheirOriginalReadingsAcrossStackingMethods(horizontal: Bool) {
        let data: ChartData<Double> = [ChartSeries("A", samples: [.init(1, 2)]), ChartSeries("B", samples: [.init(1, 6)])]
        let axis: Axis = horizontal ? .horizontal : .vertical
        let stacked = slice(data, style: .bars(axis: axis, stacking: .standard))
        expectNoDifference(stacked.bars.map(\.along), [0...2, 2...8])
        expectNoDifference(stacked.bars.map(\.center), horizontal ? [0, 0] : [1, 1])
        let overlaid = slice(data, style: .bars(axis: axis, stacking: .unstacked))
        expectNoDifference(overlaid.bars.map(\.along), [0...2, 0...6])
        expectNoDifference(overlaid.bars.map(\.across), stacked.bars.map(\.across))
        [MarkStackingMethod.standard, .unstacked, .center, .normalized].forEach { method in
            let style = SeriesPlotStyle.bars(axis: axis, stacking: method)
            #expect(style.layout.usesNativeStack == (method == .center || method == .normalized))
            expectNoDifference(data.readings(for: style).entries(at: 1), [.init(name: "A", text: "2"), .init(name: "B", text: "6")])
        }
    }

    // --- [GAPS]

    @Test func blanksAtEitherEndKeepTheirRowsInTheCompleteTable() {
        let data: ChartData<Double> = [ChartSeries("Edge", samples: samples([0, 1, 2, 3, 4]) { $0 == 2 ? 10 : nil })]
        expectNoDifference(Array(data.positions), [0, 1, 2, 3, 4])
        let tables = [false, true].map(data.rows(includingGaps:))
        expectNoDifference(tables.map { rows in rows.map { row in row[0] } }, [["X", "2.0"], ["X", "0.0", "1.0", "2.0", "3.0", "4.0"]])
        expectNoDifference(tables[1].dropFirst().map { row in row[2] }, ["", "", "10.0", "", ""])
    }

    @Test func aSeriesOfGapsReadsAsMissingAndTakesNoColor() {
        let keys = [0.0, 1, 2, 3]
        let data: ChartData<Double> = [ChartSeries("Blank", samples: samples(keys) { _ in nil })]
        let readings = data.readings()
        expectNoDifference(data.names, [:])
        expectNoDifference(Array(readings.positions), keys)
        expectNoDifference(keys.map { readings.neighbor(of: $0, toward: .right) }, [1, 2, 3, nil])
        expectNoDifference(keys.map(readings.entries(at:)), Array(repeating: [.init(name: "Blank", text: "Missing")], count: keys.count))
    }

    @Test func aSampleWithoutAPlaceBreaksItsLine() {
        let data: ChartData<Double> = [ChartSeries("Split", samples: [.init(0, 1), .init(.nan, 5), .init(2, 3)])]
        expectNoDifference(Array(data.positions), [0, 2])
        expectNoDifference(Set(data.samples(in: nil).map(\.run)).count, 2)
    }

    @Test(arguments: [[], [ChartSeries<Double>.Sample(.nan, 1)], [.init(1, .nan), .init(2, nil)]]) func nothingToDrawIsNoMark(samples: [ChartSeries<Double>.Sample]) {
        expectNoDifference(ChartData([ChartSeries("Empty", samples: samples)]).lineMarks(in: nil, columns: 100).count, 0)
    }

    // --- [POINTS]

    @Test func pointsDrawEveryObservationAndNoLineAcrossThem() {
        let data: ChartData<Double> = [ChartSeries("Weight", samples: [.init(2, 4), .init(2, 6), .init(3, nil), .init(4, 5)])]
        let drawn = slice(data, style: .points)
        expectNoDifference(drawn.points.map(\.observation.value), [4, 6, 5])
        expectNoDifference([drawn.lines.count, drawn.bridges.count, drawn.bars.count], [0, 0, 0])
        let readings = data.readings(for: .points)
        expectNoDifference(readings.entries(at: 2), [.init(name: "Weight", text: "4"), .init(name: "Weight", text: "6")])
        expectNoDifference(readings.entries(at: 3), [.init(name: "Weight", text: "Missing")])
    }

    @Test func equalPointsAreTwoObservations() {
        let drawn = slice([ChartSeries("Weight", samples: [.init(2, 4), .init(2, 4)])], style: .points)
        expectNoDifference(drawn.points.map(\.observation.source.ordinal), [0, 1])
    }

    // --- [THINNING]

    @Test(arguments: [false, true]) func thinnedLineKeepsEveryColumnsEndsAndExtremes(descends: Bool) {
        var generator = SeededGenerator(seed: 7)
        let values = (0..<40_000).map { index in index.isMultiple(of: 97) ? nil : Double.random(in: -1...1, using: &generator) }
        let ordered = descends ? Array(values.indices.reversed()) : Array(values.indices)
        let data = ChartData([ChartSeries("Noise", samples: ordered.map { index in .init(Double(index), values[index]) })])
        let marks = data.lineMarks(in: nil, columns: 100)
        #expect(marks.count <= 3 * 4 * 101)
        let drawn = (marks.lines + marks.points).sorted { first, second in first.ordinal < second.ordinal }
        func column(_ position: Double) -> Int { Int(position / Double(values.count - 1) * 100) }
        let source = Dictionary(grouping: ordered.lazy.filter { values[$0] != nil }) { column(Double($0)) }
        let columns = Dictionary(grouping: drawn) { column($0.position) }
        expectNoDifference(columns.keys.sorted(), source.keys.sorted())
        source.forEach { column, indices in
            let actual = columns[column] ?? []
            let range = indices.compactMap { values[$0] }.minAndMax()
            let limits = actual.map(\.value).minAndMax()
            expectNoDifference([actual.first?.position, actual.last?.position], [indices.first.map(Double.init), indices.last.map(Double.init)])
            expectNoDifference([limits?.min, limits?.max], [range?.min, range?.max])
        }
        expectNoDifference(drawn.filter { values[ordered[$0.ordinal]] != $0.value }, [])
    }

    @Test(arguments: [
        ("every sample stands alone", samples(stride(from: 0, to: 40_000, by: 1)) { $0.truncatingRemainder(dividingBy: 2) == 0 ? $0 : nil }),
        ("no order", samples((0..<40_000).map { Double($0 * 7_919 % 40_009) }, \.self)), ("one position", samples(repeatElement(3, count: 40_000), \.self)),
        ("a span no number holds", samples([-Double.greatestFiniteMagnitude] + stride(from: 0, to: 40_000, by: 1) + [Double.greatestFiniteMagnitude]) { _ in 1 })
    ]) func hugeSeriesNeverDrawsMoreThanItsColumnsHold(name: String, samples: [ChartSeries<Double>.Sample]) {
        #expect(ChartData([ChartSeries(name, samples: samples)]).lineMarks(in: nil, columns: 50).count <= 3 * 4 * 51)
    }

    @Test(
        arguments: [
            ((0..<1_000).map(Double.init), 100...110, [(99...111).map(Double.init)]), ([0, 20], 5...10, [[0, 20]]), ([5, 6, 50, 60, 8, 10], 4...12, [[5, 6, 50], [60, 8, 10]]),
            ([5, 6, 50, 55, 60, 8, 10], 4...12, [[5, 6, 50], [60, 8, 10]])
        ] as [([Double], ClosedRange<Double>, [[Double]])]) func aZoomedLineKeepsOnlyTheSubpathsReachingItsView(positions: [Double], view: ClosedRange<Double>, drawn: [[Double]])
    {
        let data = ChartData([ChartSeries("Path", samples: samples(positions, \.self))])
        let marks = data.lineMarks(in: view, columns: 50)
        let paths = marks.lines.chunked(on: \.run).map { group in group.1.map(\.position) }
        expectNoDifference(paths, drawn)
        expectNoDifference(marks.bridges, [])
    }

    @Test func shrinkingThePlotOnlyThinsTheDrawing() {
        let positions = (0...99).map(Double.init)
        let data = ChartData([ChartSeries("Live", samples: samples(positions, \.self))])
        let style = SeriesPlotStyle.line(area: true, points: .all, showsExtrema: true)
        let small = SeriesMarks<Double>.Slice(data, style: style, visible: nil, columns: 2, size: CGSize(width: 2, height: 40), filling: 1)
        #expect(small.lines.count <= 12)
        expectNoDifference(small.points.map(\.observation.source), small.lines.map(\.observation.source))
        expectNoDifference(small.points.filter { !$0.isDecoration }, [])
        let readings = data.readings(for: style)
        #expect(!small.lines.contains { $0.observation.position == 17 })
        expectNoDifference(readings.adjacent(to: 16, direction: .increment), 17)
        expectNoDifference(readings.entries(at: 17), [.init(name: "Live", text: "17")])
        expectNoDifference(data.rows().dropFirst().map { Double($0[2]) }, positions)
    }

    @Test(arguments: [(nil, [1, 0]), (2_000...2_100, [])] as [(ClosedRange<Double>?, [Double])]) func theFirstOfEqualExtremesIsMarkedWhereItIsInView(view: ClosedRange<Double>?, marked: [Double]) {
        let data = ChartData([ChartSeries("CPU", samples: samples((0..<4_000).map(Double.init)) { $0.truncatingRemainder(dividingBy: 2) == 0 ? 100 : 0 })])
        expectNoDifference(data.lineMarks(in: view, columns: 10, marksExtremes: true).points.map(\.position), marked)
    }

    // --- [READING_AND_SCROLLING]

    @Test(arguments: [(-5.0, 0.0), (0.9, 0), (1.1, 2), (6, 4), (7, 9), (40, 9)]) func pointerReadsTheNearestSample(offset: Double, position: Double) {
        expectNoDifference(ChartData([ChartSeries("Uneven", samples: samples([9, 0, 2, 4], \.self))]).nearest(to: offset), position)
    }

    @Test func aGuideStandsBetweenTheSampleItFollowsAndTheNext() {
        let start = Date.testEpoch
        let days = ChartData([ChartSeries("Days", samples: [4, 0, 1].map { .init(start + 86_400 * $0, 1) })])
        expectNoDifference([1, 4].map { day in days.boundary(after: start + 86_400 * day) }, [(start + 86_400 * 2.5).timeIntervalSinceReferenceDate, nil])
        expectNoDifference(ChartData([ChartSeries("Teams", samples: [.init("North", 1), .init("South", 2)])]).boundary(after: "South"), 1.5)
    }

    @Test(arguments: [false, true]) func integersPastTheLimitOfADoubleKeepTheirSpacing(descending: Bool) throws {
        let base: Int64 = 9_007_199_254_740_992
        let keys = [base, base + 1]
        let ordered = descending ? Array(keys.reversed()) : keys
        let samples = ordered.map { ChartSeries<Int64>.Sample($0, Double($0 - base + 1)) }
        let pair: ChartData<Int64> = [ChartSeries("Ticks", samples: samples)]
        let shifted = ChartData([ChartSeries("Ticks", samples: [.init(Int64(0), 0)] + samples)]).relative(to: base)
        try [pair, shifted].forEach { data in
            expectNoDifference(keys.map(data.offset(of:)), [0, 1])
            expectNoDifference(data.position(at: 1), base + 1)
            expectNoDifference(data.boundary(after: base), 0.5)
            expectNoDifference(data.position(at: Double(Int64.max)), nil)
            expectNoDifference(data.rows().suffix(2).map { $0[0] }, ordered.map { String($0) })
            let readings = data.readings()
            expectNoDifference(readings.adjacent(to: base, direction: .increment), base + 1)
            let headings = try keys.map { key in try #require(readings.reading(of: key, in: .testPOSIX)).heading }
            #expect(Set(headings).count == keys.count)
        }
    }

    @Test(arguments: [([0, 1, 30], 240), ([0, 1e-6 / 86_400, 365], 100_000)] as [([Double], CGFloat)]) func aScrolledPlotIsAsWideAsItsClosestStepUpToALimit(days: [Double], width: CGFloat) {
        let data = ChartData([ChartSeries("Days", samples: days.map { .init(Date.testEpoch + 86_400 * $0, 1) })])
        expectNoDifference(data.scrollWidth(spacing: 8, limit: 100_000), width)
    }

    // --- [APPENDING]

    @Test(arguments: [(99, false, 0), (0, true, 3)]) func anAppendReadsItsSamplesOnceAndOnlyForASeriesItHolds(id: Int, isTaken: Bool, pulls: Int) {
        var data: ChartData<Double> = [ChartSeries("A", samples: [.init(0, 1)])]
        var pulled = 0
        let incoming = AnyIterator {
            pulled += 1
            return pulled <= 2 ? ChartSeries<Double>.Sample(Double(pulled), 1) : nil
        }
        #expect(data.append(incoming, to: id) == isTaken)
        expectNoDifference(pulled, pulls)
        expectNoDifference(Array(data.positions), isTaken ? [0, 1, 2] : [0])
    }

    @Test func aLateSampleReadsAndStacksInTheOrderOfItsSeries() {
        var data: ChartData<Double> = [ChartSeries("A", samples: [.init(0, 1)]), ChartSeries("B", samples: [.init(1, 7)])]
        let accepted = data.append([.init(1, nil), .init(1, 2)], to: 0)
        #expect(accepted)
        let original = data
        let empty = data.append([], to: 0)
        #expect(empty)
        expectNoDifference(data.readings, original.readings)
        expectNoDifference(data.positions, original.positions)
        expectNoDifference(data.readings().entries(at: 1), [.init(name: "A", text: "Missing"), .init(name: "A", text: "2"), .init(name: "B", text: "7")])
        expectNoDifference(data.stack, [0...1, 0...2, 2...9])
    }

    @Test func aGapBetweenEqualOccurrencesKeepsItsPlaceInSpeechAndExport() {
        var data: ChartData<Double> = [ChartSeries("Heat", samples: [])]
        let appended = data.append([.init(1, 2), .init(1, nil), .init(1, 2)], to: 0)
        #expect(appended)
        expectNoDifference(data.readings().entries(at: 1)?.map(\.text), ["2", "Missing", "2"])
        expectNoDifference(data.rows().dropFirst().map { $0[2] }, ["2.0", "", "2.0"])
        expectNoDifference(data.stack, [0...2, 2...4])
    }

    @Test func aCategoryKeepsThePlaceItWasFirstSeenIn() {
        var data: ChartData<String> = [ChartSeries("A", samples: [.init("West", 1)]), ChartSeries("B", samples: [.init("East", 7)])]
        let accepted = data.append([.init("North", 2), .init("East", 1)], to: 0)
        #expect(accepted)
        expectNoDifference(Array(data.positions), ["West", "East", "North"])
    }

    @Test(
        arguments: [[(0, [1, 2]), (0, [3, 5]), (0, [4])], [(0, [3]), (0, [2, 1])], [(0, []), (0, [1, 1, 2])], [(0, [0, 10]), (0, [11, 30])], [(1, [1, 7]), (0, [1, 3]), (1, []), (0, [2, 1])]]
            as [[(series: Int, positions: [Double])]]) func appendedSamplesReadLikeOnesGivenAtOnce(batches: [(series: Int, positions: [Double])])
    {
        let additions = batches.map { id, positions in (id: id, samples: samples(positions) { $0 + Double(id) }) }
        let collected = Dictionary(grouping: additions, by: \.id)
        let series = [0, 1]
        let whole = ChartData(series.map { id in ChartSeries("Live", samples: collected[id, default: []].flatMap(\.samples)) })
        var grown = ChartData(series.map { _ in ChartSeries<Double>("Live", samples: []) })
        additions.forEach { batch in
            let accepted = grown.append(batch.samples, to: batch.id)
            #expect(accepted)
        }
        expectNoDifference(grown.positions, whole.positions)
        expectNoDifference(grown.readings, whole.readings)
        expectNoDifference(grown.smallestStep, whole.smallestStep)
        expectNoDifference(grown.stack, whole.stack)
        expectNoDifference(grown.lineMarks(in: nil, columns: 100), whole.lineMarks(in: nil, columns: 100))
    }
}
