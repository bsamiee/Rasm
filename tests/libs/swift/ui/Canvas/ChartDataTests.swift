internal import Algorithms
internal import Charts
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import OrderedCollections
internal import Testing

@testable internal import Canvas

// --- [FIXTURES] ------------------------------------------------------------------------

private func samples(_ positions: some Sequence<Double>, _ value: (Double) -> Double?) -> [ChartSeries<Double>.Sample] { positions.map { position in .init(position, value(position)) } }

private func slice(_ data: ChartData<Double>, style: SeriesPlotStyle) -> SeriesMarks<Double>.Slice {
    SeriesMarks<Double>.Slice(data, style: style, visible: nil, columns: 100, size: CGSize(width: 200, height: 100), filling: 0.8)
}

private func entries(of data: ChartData<Double>, at position: Double, style: SeriesPlotStyle = .line()) -> [ChartReading.Entry]? {
    SeriesReadings(data, positions: .init("Input"), values: .init("Weight"), style: style).reading(of: position, in: .testPOSIX)?.entries
}

extension ChartData { fileprivate var stack: [ClosedRange<Double>] { bars(inBands: false, stacking: .standard, filling: 1).map(\.along) } }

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

    // --- [GAPS]

    @Test func blanksAtEitherEndKeepTheirRowsInTheCompleteTable() {
        let data: ChartData<Double> = [ChartSeries("Edge", samples: samples([0, 1, 2, 3, 4]) { $0 == 2 ? 10 : nil })]
        expectNoDifference(Array(data.positions), [0, 1, 2, 3, 4])
        let tables = [false, true].map { gaps in data.table(positions: "X", series: "S", values: "Y", includingGaps: gaps, locale: .testPOSIX) }
        expectNoDifference(tables.map { rows in rows.map { row in row[0] } }, [["X", "2.0"], ["X", "0.0", "1.0", "2.0", "3.0", "4.0"]])
    }

    @Test func aSeriesOfGapsReadsAsMissingAndTakesNoColor() {
        let data: ChartData<Double> = [ChartSeries("Blank", samples: samples([0, 1]) { _ in nil })]
        expectNoDifference(data.names, [:])
        expectNoDifference([0, 1].map { position in entries(of: data, at: position) }, Array(repeating: [.init(name: "Blank", text: "Missing")], count: 2))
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
        expectNoDifference(entries(of: data, at: 2, style: .points), [.init(name: "Weight", text: "4"), .init(name: "Weight", text: "6")])
        expectNoDifference(entries(of: data, at: 3, style: .points), [.init(name: "Weight", text: "Missing")])
    }

    @Test func equalPointsAreTwoObservations() {
        let drawn = slice([ChartSeries("Weight", samples: [.init(2, 4), .init(2, 4)])], style: .points)
        expectNoDifference(Set(drawn.points.map(\.observation.source)).count, 2)
    }

    // --- [THINNING]

    @Test(arguments: [false, true]) func thinnedLineKeepsEveryColumnsEndsAndExtremes(descends: Bool) {
        var generator = SeededGenerator(seed: 7)
        let values = (0..<40_000).map { index in index.isMultiple(of: 97) ? nil : Double.random(in: -1...1, using: &generator) }
        let ordered = descends ? Array(values.indices.reversed()) : Array(values.indices)
        let data = ChartData([ChartSeries("Noise", samples: ordered.map { index in .init(Double(index), values[index]) })])
        let marks = data.lineMarks(in: nil, columns: 100)
        #expect(marks.count <= 3 * 4 * 101)
        func extremes(_ drawn: [ChartData<Double>.Observation]) -> [Int: [Double]] {
            Dictionary(grouping: drawn) { Int($0.position / 39_999 * 100) }.compactMapValues { column in column.map(\.value).minAndMax().map { [$0.min, $0.max] } }
        }
        expectNoDifference(extremes(marks.lines + marks.points), extremes(data.samples(in: nil)))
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
            ("neighbors outside the view", (0..<1_000).map(Double.init), 100...110, (99...111).map(Double.init)), ("a line that crosses the view", [0, 20], 5...10, [0, 20]),
            ("an excursion out of the view", [5, 6, 50, 60, 8, 10], 4...12, [5, 6, 50, 60, 8, 10])
        ] as [(String, [Double], ClosedRange<Double>, [Double])]) func aZoomedLineKeepsWhatReachesIntoItsView(name: String, positions: [Double], view: ClosedRange<Double>, drawn: [Double])
    {
        let marks = ChartData([ChartSeries(name, samples: samples(positions, \.self))]).lineMarks(in: view, columns: 50)
        expectNoDifference(marks.lines.map(\.position), drawn)
        expectNoDifference(marks.bridges, [])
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

    @Test func integersPastTheLimitOfADoubleKeepTheirSpacing() {
        let base: Int64 = 9_007_199_254_740_992
        let pair: ChartData<Int64> = [ChartSeries("Ticks", samples: [.init(base, 1), .init(base + 1, 2)])]
        let shifted = ChartData([ChartSeries("Ticks", samples: [.init(Int64(0), 0), .init(base, 1), .init(base + 1, 2)])]).relative(to: base)
        expectNoDifference([pair, shifted].map { data in [base, base + 1].map(data.offset(of:)) }, [[0, 1], [0, 1]])
        expectNoDifference([pair, shifted].map { data in data.position(at: 1) }, [base + 1, base + 1])
        expectNoDifference(pair.boundary(after: base), 0.5)
        expectNoDifference(shifted.position(at: Double(Int64.max)), nil)
    }

    @Test(arguments: [([0, 1, 30], 240), ([0, 1e-6 / 86_400, 365], 100_000)] as [([Double], CGFloat)]) func aScrolledPlotIsAsWideAsItsClosestStepUpToALimit(days: [Double], width: CGFloat) {
        let data = ChartData([ChartSeries("Days", samples: days.map { .init(Date.testEpoch + 86_400 * $0, 1) })])
        expectNoDifference(data.scrollWidth(spacing: 8, limit: 100_000), width)
    }

    // --- [APPENDING]

    @Test(arguments: [(99, false, 0), (0, true, 2)]) func anAppendReadsItsSamplesOnceAndOnlyForASeriesItHolds(id: Int, isTaken: Bool, reads: Int) {
        var data: ChartData<Double> = [ChartSeries("A", samples: [.init(0, 1)])]
        var pulled = 0
        let incoming = AnyIterator {
            pulled += 1
            return pulled <= 2 ? ChartSeries<Double>.Sample(Double(pulled), 1) : nil
        }
        #expect(data.append(incoming, to: id) == isTaken)
        expectNoDifference(min(pulled, 2), reads)
        expectNoDifference(data.positions.count, 1 + reads)
    }

    @Test func aLateSampleReadsAndStacksInTheOrderOfItsSeries() {
        var data: ChartData<Double> = [ChartSeries("A", samples: [.init(0, 1)]), ChartSeries("B", samples: [.init(1, 7)])]
        data.append([.init(1, nil), .init(1, 2)], to: 0)
        expectNoDifference(entries(of: data, at: 1), [.init(name: "A", text: "Missing"), .init(name: "A", text: "2"), .init(name: "B", text: "7")])
        expectNoDifference(data.stack, [0...1, 0...2, 2...9])
    }

    @Test func aCategoryKeepsThePlaceItWasFirstSeenIn() {
        var data: ChartData<String> = [ChartSeries("A", samples: [.init("West", 1)]), ChartSeries("B", samples: [.init("East", 7)])]
        data.append([.init("North", 2), .init("East", 1)], to: 0)
        expectNoDifference(Array(data.positions), ["West", "East", "North"])
    }

    @Test(
        arguments: [[(0, [1, 2]), (0, [3, 5]), (0, [4])], [(0, [3]), (0, [2, 1])], [(0, []), (0, [1, 1, 2])], [(0, [0, 10]), (0, [11, 30])], [(1, [1, 7]), (0, [1, 3]), (1, []), (0, [2, 1])]]
            as [[(series: Int, positions: [Double])]]) func appendedSamplesReadLikeOnesGivenAtOnce(batches: [(series: Int, positions: [Double])])
    {
        func data(_ batches: [(series: Int, positions: [Double])]) -> ChartData<Double> {
            ChartData([0, 1].map { id in ChartSeries("Live", samples: samples(batches.filter { $0.series == id }.flatMap(\.positions)) { $0 + Double(id) }) })
        }
        let whole = data(batches)
        let grown = batches.reduce(into: data([])) { grown, batch in grown.append(samples(batch.positions) { $0 + Double(batch.series) }, to: batch.series) }
        expectNoDifference(grown.positions, whole.positions)
        expectNoDifference(grown.readings, whole.readings)
        expectNoDifference(grown.smallestStep, whole.smallestStep)
        expectNoDifference(grown.stack, whole.stack)
        expectNoDifference(grown.lineMarks(in: nil, columns: 100), whole.lineMarks(in: nil, columns: 100))
    }
}
