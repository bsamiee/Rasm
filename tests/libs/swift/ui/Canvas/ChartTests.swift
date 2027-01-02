internal import Accessibility
internal import AppKit
internal import Charts
internal import CoreGraphics
internal import CoreTransferable
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import ImageIO
internal import OrderedCollections
internal import SwiftUI
internal import TestSupport
internal import Testing
internal import UniformTypeIdentifiers

@testable internal import Canvas
@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private struct LeftwardChart: View {
    @Edited var point: SIMD2<Double>
    var logarithmic = false
    let found: (ChartHandle<Int>, ChartProxy, ChartPlotFrames?) -> Void

    var body: some View {
        let scale = NumericScale(in: 0...100, step: 1)
        let handle = ChartHandle(id: 0, point: $point, x: AdjustableAxis("Across", on: scale), y: AdjustableAxis("Up", on: scale), reset: nil)
        Chart { ForEach([logarithmic ? 1.0 : 0.0, 100], id: \.self) { place in PointMark(x: .value("Across", place), y: .value("Up", place)) } }.chartXScale(
            domain: .automatic(includesZero: false, reversed: true), type: logarithmic ? .log : .linear
        ).chartOverlay { proxy in GeometryReader { geometry in Color.clear.onChange(of: geometry.size, initial: true) { found(handle, proxy, ChartPlotFrames(proxy, in: geometry)) } } }
    }

    static func withPlot(logarithmic: Bool = false, _ body: (ChartHandle<Int>, ChartProxy, ChartPlotFrames) throws -> Void) throws {
        var measured: (ChartHandle<Int>, ChartProxy, ChartPlotFrames?)?
        let chart = Self(point: Edited(.constant(SIMD2(20, 80))), logarithmic: logarithmic) { handle, proxy, frames in measured = (handle, proxy, frames) }
        try withExtendedLifetime(Offscreen().host(chart, size: CGSize(width: 300, height: 200))) {
            let (handle, proxy, frames) = try #require(measured)
            try body(handle, proxy, #require(frames))
        }
    }
}

@Suite("Chart scales and sampled data") struct ChartSamplingTests {
    @Test func decadesFollowBothEndsOfTheScale() {
        #expect(ChartScale<Double>.logarithmic(in: 0.4...127).ticks == [1, 10, 100])
        #expect(ChartScale<Double>.logarithmic(in: 1...16, base: 2).ticks == [1, 2, 4, 8, 16])
        #expect(ChartScale<Double>.logarithmic(in: 1.2...8).ticks == nil)
        #expect(ChartScale<Double>.logarithmic(in: -1...1).ticks == nil)
    }

    @Test(arguments: [Axis.horizontal, .vertical]) func barOrientationUsesTheOtherAxisForPositions(_ axis: Axis) {
        let style = SeriesPlotStyle.bars(axis: axis)
        #expect(style.layout.position != axis)
        #expect(style.layout.position.dimensions.cross == axis)
        #expect(style.layout.line == nil)
        #expect(!style.layout.usesNativeStack)
    }

    @Test func denselySampledTicksKeepSeparateDecades() {
        let ticks = ChartScale<Double>.wholeTicks(in: 0.5...16, unit: 0.5, intervals: 1, dense: 3)
        #expect(ticks.map(\.count) == [1, 2, 3, 4, 8, 16, 32])
        #expect(ticks.map(\.value) == [0.5, 1, 1.5, 2, 4, 8, 16])
        #expect(ChartScale<Double>.wholeTicks(in: 1...10, unit: 0, intervals: 2).isEmpty)
    }

    @Test @MainActor func changedResolutionRebinsIdenticalInput() {
        let samples = HistogramCache<[Double], Int>()
        let points = [0.5, 1]
        #expect(samples.bins(for: points, step: 0.5) { [2] } == [2])
        #expect(samples.bins(for: points, step: 0.5) { [] } == [2])
        #expect(samples.bins(for: points, step: 1) { [1] } == [1])
        #expect(samples.bins(for: [], step: 1) { [] } == [])
    }
}

private func gregorian(in zone: String = "GMT") throws -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    (calendar.locale, calendar.timeZone, calendar.firstWeekday) = (.testPOSIX, try #require(TimeZone(identifier: zone)), 1)
    return calendar
}

private func activity(_ counts: [Int]) throws -> ActivityCalendar {
    let days = counts.enumerated().map { index, count in ActivityDay(Date.testEpoch + 86_400 * Double(index), count: count) }
    return try #require(ActivityCalendar(.init(days: days, range: Date.testEpoch...Date.testEpoch + 86_400 * Double(max(0, counts.count - 1)), calendar: gregorian())))
}

private func activity(in zone: String, from first: DateComponents, through last: DateComponents, counts: [DateComponents: Int] = [:]) throws -> ActivityCalendar {
    let calendar = try gregorian(in: zone)
    func date(_ components: DateComponents) throws -> Date { try #require(calendar.date(from: components)) }
    let days = try counts.map { components, count in try ActivityDay(date(components), count: count, label: "Holiday") }
    return try #require(ActivityCalendar(.init(days: days, range: date(first)...date(last), calendar: calendar)))
}

extension SeriesText where Position == Date {
    fileprivate convenience init(_ moments: OrderedSet<Date>, in calendar: Calendar) {
        self.init(positions: .init("Time"), values: .init("Load"), domain: moments, locale: .testPOSIX, calendar: calendar)
    }
}

extension DateComponents { fileprivate static func day(_ year: Int, _ month: Int, _ day: Int, hour: Int? = nil) -> Self { Self(year: year, month: month, day: day, hour: hour) } }

// --- [TESTS] ---------------------------------------------------------------------------

struct ChartTests {

    // --- [TEXT]

    @Test(arguments: [("GMT", 0.125, 0.875), ("GMT", 0.125125, 0.12525), ("Asia/Tokyo", 0, 3_600)]) func neighboringMomentsNeverReadAlike(zone: String, first: Double, second: Double) throws {
        let moments = [first, second].map { offset in Date.testEpoch + offset }
        let text = try SeriesText<Date>(OrderedSet(moments), in: gregorian(in: zone))
        #expect(text.position(moments[0]) != text.position(moments[1]))
    }

    @Test(arguments: [0, 30]) func theHourThatComesTwiceReadsApart(minute: Int) throws {
        let calendar = try gregorian(in: "America/Chicago")
        let first = try #require(try gregorian().date(from: DateComponents(year: 2025, month: 11, day: 2, hour: 6, minute: minute)))
        let text = SeriesText<Date>([first, first + 3_600], in: calendar)
        #expect(calendar.component(.hour, from: first) == calendar.component(.hour, from: first + 3_600))
        #expect(text.position(first) != text.position(first + 3_600))
    }

    @Test func aMomentReadsAsTheDayOfItsOwnTimeZone() throws {
        let calendar = try gregorian(in: "Asia/Tokyo")
        let midnight = try #require(calendar.date(from: .day(2026, 12, 24)))
        let text = SeriesText<Date>([midnight, midnight + 86_400], in: calendar)
        let adjacent = SeriesText<Date>([midnight, midnight + 3_600], in: calendar)
        #expect(adjacent.position(midnight) != adjacent.position(midnight + 3_600))
        let expected = Date.FormatStyle(date: .abbreviated, time: .omitted, locale: .testPOSIX, calendar: calendar, timeZone: calendar.timeZone)
        expectNoDifference(text.domain.map(text.position), text.domain.map(expected.format))
    }

    @MainActor @Test func repeatedCategoriesKeepTheirKeysAndTheirSpokenOrder() throws {
        let data: ChartData<String> = [ChartSeries("Heat", samples: [.init("B", 1), .init("A", 2), .init("B", 3)])]
        let positions = ChartDimension<String>("Zone") { _, _ in "Room" }
        let text = try SeriesText(positions: positions, values: .init("Load"), domain: data.positions, locale: .testPOSIX, calendar: gregorian())
        let speech = data.speech(as: text, style: .points, columns: 4, range: 1...3, description: nil, direction: .leftToRight)
        let chart = speech.makeChartDescriptor()
        let axis = try #require(chart.xAxis as? AXCategoricalDataAxisDescriptor)
        expectNoDifference(axis.categoryOrder, ["1: Room", "2: Room"])
        expectNoDifference(chart.series.map(\.dataPoints.count), [3])
        let readings = SeriesReadings(data, positions: positions, values: text.values, calendar: text.calendar)
        expectNoDifference(Array(readings.positions), ["B", "A"])
        expectNoDifference(readings.neighbor(of: "B", toward: .right), "A")
        expectNoDifference(readings.reading(of: "B", in: .testPOSIX)?.entries.map(\.text), ["1", "3"])
    }

    // --- [EXPORT]

    @MainActor @Test(arguments: [(false, []), (true, ["1.0,\"Heat, \"\"north\"\"\r\nwall\","])] as [(Bool, [String])]) func aTableQuotesItsTextAndLeavesAGapEmpty(
        includingGaps: Bool, gap: [String]
    ) throws {
        let rows = ["Hour,Series,Value", "0.0,\"Heat, \"\"north\"\"\r\nwall\",1.5"] + gap + ["2.0,\"Heat, \"\"north\"\"\r\nwall\",-3.0"]
        let export = Self.export(includingGaps: includingGaps)
        let expected = rows.joined(separator: "\r\n")
        expectNoDifference(export.text, expected)
        expectNoDifference(try export.data(as: .commaSeparatedText), Data(expected.utf8))
    }

    @MainActor @Test(arguments: [(320, 180), (960, 540)]) func aPictureAndAPageTakeTheSizeOfTheirStyle(width: Int, height: Int) throws {
        let export = Self.export(.init(width: CGFloat(width), height: CGFloat(height), scale: 2))
        let source = try #require(CGImageSourceCreateWithData(try export.data(as: .png) as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        expectNoDifference([image.width, image.height], [width * 2, height * 2])
        let provider = try #require(CGDataProvider(data: try export.data(as: .pdf) as CFData))
        let page = try #require(CGPDFDocument(provider)?.page(at: 1))
        expectNoDifference(page.getBoxRect(.mediaBox), CGRect(x: 0, y: 0, width: width, height: height))
    }

    @MainActor @Test func aCopyThatCannotBeDrawnLeavesThePasteboardAsItWas() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let export = Self.export()
        try export.copy(to: pasteboard)
        let failure = try #require(throws: CocoaError.self) { try Self.export(.init(width: 0, height: 100, scale: 2)).copy(to: pasteboard) }
        expectNoDifference(failure.code, .fileWriteUnknown)
        expectNoDifference(pasteboard.string(forType: .string), export.text)
        expectNoDifference(pasteboard.data(forType: .init(UTType.commaSeparatedText.identifier)), Data(export.text.utf8))
        #expect(pasteboard.data(forType: .pdf)?.isEmpty == false)
        #expect(pasteboard.data(forType: .png)?.isEmpty == false)
    }

    @MainActor @Test func transferAndPrintKeepTheChosenTableAndPageAfterReplacement() async throws {
        var current = Self.export(.init(width: 160, height: 72, scale: 2))
        let held = current
        current = Self.export(.init(width: 320, height: 90, scale: 1), includingGaps: false)
        let plain = try await held.exported(as: .utf8PlainText)
        let rows = try await held.exported(as: .commaSeparatedText)
        expectNoDifference(plain, rows)
        expectNoDifference(plain, try held.data(as: .utf8PlainText))
        let replacement = try current.data(as: .commaSeparatedText)
        #expect(rows != replacement)
        expectNoDifference(rows, Data(held.text.utf8))
        let pixels = try await held.exported(as: .png)
        let source = try #require(CGImageSourceCreateWithData(pixels as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        expectNoDifference([image.width, image.height], [320, 144])
        let page = try await held.exported(as: .pdf)
        let provider = try #require(CGDataProvider(data: page as CFData))
        let paper = try #require(CGPDFDocument(provider)?.page(at: 1))
        expectNoDifference(paper.getBoxRect(.mediaBox).size, CGSize(width: 160, height: 72))
    }

    @Test func aDatedTableKeepsWhatItsTimestampRoundsAway() throws {
        let moments = [0.125125, 0.12525].map(Date.init(timeIntervalSinceReferenceDate:))
        let table = ChartData([ChartSeries("Pulse", samples: [.init(moments[0], 4), .init(moments[1], nil)])]).table(
            positions: "Time", series: "Series", values: "Value", includingGaps: true, locale: .testPOSIX)
        let columns = table.map(\.count)
        try #require(columns == [4, 4, 4])
        expectNoDifference(table.first, ["Time", "Series", "Value", "Seconds since 2001-01-01 00:00 UTC"])
        let rows = table.dropFirst()
        expectNoDifference(rows.map { $0[0] }, Array(repeating: "2001-01-01T00:00:00.125Z", count: 2))
        expectNoDifference(rows.map { row in row[2] }, ["4.0", ""])
        expectNoDifference(rows.map { row in Double(row[3]) }, moments.map(\.timeIntervalSinceReferenceDate))
    }

    private static let wall: ChartData<Double> = [ChartSeries("Heat, \"north\"\r\nwall", samples: [.init(0, 1.5), .init(1, nil), .init(2, -3)])]

    @MainActor private static func export(_ style: ChartStyle.Export = .init(), includingGaps: Bool = true) -> ChartExport {
        ChartExport("Heat", style: style) {
            wall.table(positions: "Hour", series: "Series", values: "Value", includingGaps: includingGaps, locale: .testPOSIX)
        } picture: {
            Rectangle().fill(.blue)
        }
    }

    // --- [HISTOGRAM]

    @Test(arguments: [([1, 2, 2, 4, .nan, .infinity, 5], 4, [1, 2, 0, 2], 2), ([10, 10, 10], nil, [3], 0), ([.nan, .infinity], nil, [], 2)] as [([Double], Int?, [Int], Int)])
    func aHistogramCountsEverySampleItCanPlace(samples: [Double], binCount: Int?, counts: [Int], excluded: Int) {
        let data = HistogramData(samples, binCount: binCount)
        expectNoDifference(data.bins.map(\.count), counts)
        expectNoDifference(data.excludedCount, excluded)
    }

    @Test func aBoundaryBelongsToTheBinAboveItAndTheLastEndToTheLast() {
        let data = HistogramData([0, 2, 4], binCount: 2)
        expectNoDifference([-1, 0, 2, 4, 5].map(data.index(containing:)), [nil, 0, 1, 1, nil])
    }

    @Test(arguments: [nil, Int.max]) func aHistogramStaysWithinItsLargestNumberOfBins(binCount: Int?) {
        let data = HistogramData([0, 1e-9, 2e-9, 1e9], binCount: binCount, maximumBinCount: 50)
        #expect(data.bins.count <= 50)
        expectNoDifference([data.bins.first?.range.lowerBound, data.bins.last?.range.upperBound], [0, 1e9])
        expectNoDifference(data.bins.lazy.map(\.count).reduce(0, +), 4)
    }

    @Test(arguments: [[-Double.greatestFiniteMagnitude, 0, Double.greatestFiniteMagnitude], [1, 1.0.nextUp], [0, Double.leastNonzeroMagnitude]]) func aHistogramHoldsSpansNoStrideDivides(
        samples: [Double]
    ) {
        let data = HistogramData(samples)
        expectNoDifference(data.bins.lazy.map(\.count).reduce(0, +), samples.count)
        expectNoDifference(samples.filter { sample in data.index(containing: sample) == nil }, [])
    }

    // --- [ACTIVITY]

    @Test(arguments: [(3, [50, 10], [0, 1, 1, 1, 2, 2]), (5, nil, [0, 1, 2, 3, 4, 4]), (1, nil, [0, 0, 0, 0, 0, 0])] as [(Int, [Int]?, [Int])]) func aDayTakesTheLevelOfItsThresholdOrQuantile(
        steps: Int, limits: [Int]?, levels: [Int]
    ) throws {
        let counts = [0, 1, 2, 4, 37, 90]
        expectNoDifference(try counts.map(activity(counts).levels(steps: steps, thresholds: limits)), levels)
    }

    @Test func aCountOnTheThresholdUsesTheHigherLevel() throws {
        let counts = [9, 10, 49, 50]
        expectNoDifference(try counts.map(activity(counts).levels(steps: 4, thresholds: [50, 10])), [1, 2, 2, 3])
    }

    @Test(arguments: [([-2, Double.nan, 0.7, 2], [0, 0.7, 1]), ([Double.infinity], [0, 0.25, 0.5, 0.75, 1])]) func aRampKeepsTheStopsItCanMix(stops: [Double], usable: [Double]) {
        expectNoDifference(ChartStyle.Heatmap(intensityStops: stops).usableStops, usable)
    }

    @Test func everyDayOfTheRangeHasOneCell() throws {
        let model = try activity(Array(repeating: 1, count: 400))
        let days = (0..<model.weekCount).flatMap(model.days(inWeek:))
        expectNoDifference(days, model.entries.keys.elements)
        expectNoDifference(days.filter { day in model.week(of: day).map(model.days(inWeek:))?.contains(day) != true }, [])
        expectNoDifference(model.days(inWeek: model.weekCount), [])
        expectNoDifference(try activity([1]).weekCount, 1)
    }

    @Test func aDayWhoseMidnightIsSkippedStartsLaterAndStillLeadsToTheNext() throws {
        let model = try activity(in: "America/Santiago", from: .day(2025, 9, 7, hour: 1), through: .day(2025, 9, 8), counts: [.day(2025, 9, 8): 7])
        let (sunday, monday) = (model.dates.lowerBound, model.lastDay)
        let readings = ActivityReadings(model: model, locale: .testPOSIX)
        expectNoDifference(monday.timeIntervalSince(sunday), 23 * 3_600)
        expectNoDifference(model.days(inWeek: 0), [sunday, monday])
        expectNoDifference([sunday, monday].map { day in readings.adjacent(to: day, direction: .increment) }, [monday, nil])
        expectNoDifference([sunday, monday].map { day in readings.adjacent(to: day, direction: .decrement) }, [nil, sunday])
        expectNoDifference([readings.label(of: monday), readings.value(of: monday)], ["Holiday", "7"])
        expectNoDifference(readings.neighbor(of: sunday, toward: .down), monday)
    }

    private static var apia: ActivityCalendar { get throws { try activity(in: "Pacific/Apia", from: .day(2011, 12, 18), through: .day(2011, 12, 31)) } }

    @Test func aDayTheCalendarLeftOutHasNoCellAndIsPassedOver() throws {
        let model = try Self.apia
        let readings = ActivityReadings(model: model, locale: .testPOSIX)
        let (before, week) = (model.days(inWeek: 0), model.days(inWeek: 1))
        try #require(before.count == 7)
        try #require(week.map { model.calendar.component(.day, from: $0) } == [25, 26, 27, 28, 29, 31])
        expectNoDifference([6, 7].map { weekday in model.date(week: 1, weekday: weekday) }, [nil, model.lastDay])
        expectNoDifference([readings.neighbor(of: week[4], toward: .down), readings.neighbor(of: week[5], toward: .up)], [week[5], week[4]])
        expectNoDifference([5, 6].map { day in readings.neighbor(of: before[day], toward: .right) }, [nil, week[5]])
        expectNoDifference(readings.neighbor(of: week[5], toward: .left), before[6])
    }

    @Test func aWeekScrolledPartlyOutOfTheWindowIsReadAtTheMiddleOfWhatShows() throws {
        let readings = ActivityReadings(model: try activity(Array(repeating: 1, count: 21)), locale: .testPOSIX, ratio: 0.5, window: 0.5...2.25)
        expectNoDifference([0, 1, 2].map(readings.exposed), [0.5...0.75, 1.25...1.75, nil])
    }

    @MainActor @Test(arguments: [LayoutDirection.leftToRight, .rightToLeft]) func pointerHitsOnlyTheFilledPartOfAnExistingDay(direction: LayoutDirection) throws {
        let model = try Self.apia
        let readings = ActivityReadings(model: model, locale: .testPOSIX, ratio: 0.5)
        var measured: ChartProxy?
        let chart = ActivityMarks(readings: readings, colors: [], weeks: 0...(model.weekCount - 1)).chartOverlay { proxy in Color.clear.onChange(of: proxy.plotSize, initial: true) { measured = proxy }
        }
        let host = Offscreen(layoutDirection: direction).host(chart, size: CGSize(width: 300, height: 200))
        try withExtendedLifetime(host) {
            let proxy = try #require(measured)
            func hit(_ week: Double, _ weekday: Int) throws -> Date? {
                let point = try #require(proxy.position(for: (x: week, y: ChartBand(weekday))))
                return readings.position(at: point, in: proxy)
            }
            expectNoDifference(try hit(1.5, 7), model.lastDay)
            expectNoDifference(try hit(1.5, 6), nil)
            expectNoDifference(try hit(1.125, 7), nil)
            expectNoDifference(try hit(0.5, 7), model.days(inWeek: 0).last)
        }
    }

    // --- [INSPECTION]

    @Test func sortedSamplesKeepTheEarlierTieAndRejectMissingPositions() {
        let samples = [SIMD2(1.0, 11), SIMD2(3, 33), SIMD2(3, 44), SIMD2(7, 77)]
        let readings = SampledChartReadings(samples, position: \.x, series: [(\.y, AnyShapeStyle(.primary))]) { sample, _ in ChartReading(heading: String(sample.y), entries: []) }
        #expect(readings.nearest(to: 0) == 0)
        #expect(readings.nearest(to: 2) == 0)
        #expect(readings.nearest(to: 2, preferUpperOnTie: true) == 1)
        #expect(readings.nearest(to: 3) == 1)
        #expect(readings.nearest(to: 8) == 3)
        #expect(readings.nearest(to: .nan) == nil)
        #expect(readings.reading(of: 2, in: .testPOSIX)?.heading == "44.0")
        #expect(readings.reading(of: 4, in: .testPOSIX) == nil)
        let empty = SampledChartReadings([Double](), position: \.self) { _, _ in ChartReading(heading: "", entries: []) }
        #expect(empty.nearest(to: 1) == nil)
    }

    @MainActor @Test func readingsCompareScreenDistancesOnAReversedLogarithmicAxis() throws {
        try LeftwardChart.withPlot(logarithmic: true) { _, proxy, _ in
            let readings = SampledChartReadings([SIMD2(1.0, 40), SIMD2(100, 60)], position: \.x, series: [(\.y, AnyShapeStyle(.primary))]) { _, _ in ChartReading(heading: "", entries: []) }
            let cursor = try #require(proxy.position(for: (20.0, 50.0)))
            #expect(readings.nearest(to: 20) == 0)
            #expect(readings.position(at: cursor, in: proxy) == 1)
            #expect(readings.coordinate(of: 1, in: proxy) == proxy.position(forX: 100.0))
            #expect(readings.marks(of: 1, in: proxy).first?.coordinate == proxy.position(forY: 60.0))
            #expect(readings.marks(of: -1, in: proxy).isEmpty)
            let rows = SampledChartReadings([SIMD3(40.0, 1, 100), SIMD3(60, 2, 10)], position: \.x, along: .vertical, series: [(\.y, AnyShapeStyle(.primary)), (\.z, AnyShapeStyle(.secondary))]) {
                _, _ in ChartReading(heading: "", entries: [])
            }
            #expect(rows.axes == .vertical)
            #expect(rows.coordinate(of: 1, in: proxy) == proxy.position(forY: 60.0))
            #expect(rows.marks(of: 0, in: proxy).map(\.coordinate) == [1.0, 100].compactMap { proxy.position(forX: $0) })
        }
    }

    @MainActor @Test func logScatterSeparatesTheStripAndKeepsCoincidentIdentities() throws {
        let samples = [SIMD2(10.0, 10), SIMD2(0, 50), SIMD2(10, 90), SIMD2(10, 90), SIMD2(100, 12), SIMD2(20, .nan)]
        let data = samples.enumerated().map { index, value in
            ChartPoint(id: index, at: value, style: .init(symbol: .diamond), size: CGFloat(index + 1), annotation: Text(verbatim: String(index))) { locale in
                ChartReading(heading: index.formatted(.number.locale(locale)), entries: [])
            }
        }
        let scale = ChartScale<Double>(.logarithmic)
        let scatter = ScatterReadings(data, x: scale, y: scale)
        expectNoDifference(scatter.strip.map(\.id), [1, 5])
        expectNoDifference(Array(scatter.positions), [0, 2, 3, 4])
        expectNoDifference(scatter.coincident(with: 2).map(\.id), [2, 3])
        #expect(scatter.points[2]?.size == 3)
        expectNoDifference(scatter.neighbor(of: 0, toward: .up), 2)
        expectNoDifference(scatter.neighbor(of: 2, toward: .right), 3)
        expectNoDifference(scatter.neighbor(of: 3, toward: .down), 0)
        #expect(scatter.reading(of: 3, in: .testPOSIX)?.heading == "3")
        try LeftwardChart.withPlot(logarithmic: true) { _, proxy, _ in
            let cursor = try #require(proxy.position(for: (10.0, 80.0)))
            #expect(scatter.position(at: cursor, in: proxy) == 2)
        }
    }

    @MainActor @Test func scatterNavigationUsesAxisFractionsAndLeavesOffScalePointsReachable() {
        let values = [SIMD2(0.0, 0), SIMD2(1, 0.8), SIMD2(100, 0.1), SIMD2(1001, 1)]
        let data = values.enumerated().map { index, value in
            ChartPoint(id: index, at: value, suggestion: (SIMD2(value.x, 2), Text("Use"), { _ in })) { _ in ChartReading(heading: String(index), entries: []) }
        }
        let scatter = ScatterReadings(data, x: .init(), y: .init(), horizontal: 0...1000, vertical: 0...1)
        expectNoDifference(scatter.strip.map(\.id), [3])
        expectNoDifference(scatter.neighbor(of: 0, toward: .up), 2)
        #expect(scatter.points[1]?.suggestion == nil)
        #expect(scatter.neighbor(of: 3, toward: .down) == nil)
    }

    @MainActor @Test func scatterKeepsOneIdentityAcrossTheStripAndThePlotAndScalesToProposals() throws {
        var accepted: [Int] = []
        func point(_ id: Int, x: Double, suggested: Double) -> ChartPoint<Int> {
            ChartPoint(id: id, at: SIMD2(x, 4), size: .infinity, suggestion: (SIMD2(x, suggested), Text("Use"), { accepted.append($0) })) { _ in ChartReading(heading: String(id), entries: []) }
        }
        let rows = [point(1, x: 0, suggested: 4), point(1, x: 3, suggested: 6), point(2, x: 5, suggested: 0), point(3, x: 8, suggested: 12)]
        let log = ChartScale<Double>(.logarithmic)
        let scatter = ScatterReadings(rows, x: log, y: log)
        #expect(scatter.strip.map(\.id) == [1])
        #expect(Array(scatter.positions) == [2, 3])
        #expect(scatter.points[2]?.size == nil)
        #expect(scatter.points[2]?.suggestion == nil)
        #expect(scatter.vertical == 4...12)
        let selected = try #require(scatter.points[3])
        selected.accept(ifSelected: 2)
        #expect(accepted.isEmpty)
        selected.accept(ifSelected: 3)
        #expect(accepted == [3])
    }

    @Test func aReversedHistogramClipsBeforeProjectionAndReservesAGap() {
        let area = CGRect(x: 0, y: 0, width: 100, height: 30)
        let bar = HistogramData.bar(1..<8, height: 0.5, in: area, domain: 3...10, spacing: 1) { 100 - 10 * $0 }
        #expect(bar == CGRect(x: 20, y: 15, width: 49, height: 15))
        let horizontal = HistogramData.bar(3..<8, height: 0.5, in: area, domain: 3...10, spacing: 1, from: .leading, direction: .rightToLeft) { $0 }
        #expect(horizontal == CGRect(x: 50, y: 3, width: 50, height: 4))
        #expect(HistogramData.bar(1..<3, height: 1, in: area, domain: 3...10, spacing: 0) { $0 } == nil)
    }

    @MainActor @Test func histogramGuidesFollowTheBinEdgeAndSkipGaps() throws {
        let data = try #require(HistogramData(bins: [.init(range: 1..<3, count: 2), .init(range: 5..<8, count: 1)]))
        #expect(data.place(of: .after(2)) == 3)
        #expect(data.place(of: .after(3)) == nil)
        #expect(data.place(of: .at(4)) == 4)
        #expect(data.place(of: .value(1)) == 1)
        #expect(data.place(of: .at(.nan)) == nil)
        let guides = [ChartGuide<Double>(.after(2), label: "End"), ChartGuide(.value(1))]
        let layers = ChartLayers(
            underlay: { RuleMark(x: .value("Low", 4.0)).foregroundStyle(Color(red: 1, green: 0, blue: 0)).lineStyle(StrokeStyle(lineWidth: 3)) },
            overlay: { RuleMark(x: .value("High", 6.0)).foregroundStyle(Color(red: 0, green: 1, blue: 0)).lineStyle(StrokeStyle(lineWidth: 3)) })
        let plots = VStack {
            Histogram(data, guides: guides, layers: layers)
            Chart { HistogramMarks(data, guides: guides, height: { Double($0.count) / 3 }) }
            SeriesChart(Self.wall, positions: .init("Offset"), values: .init("Heat"), layers: layers)
        }
        let image = try Offscreen().raster(of: plots, size: CGSize(width: 480, height: 540))
        #expect(image.values.contains(SIMD4(255, 0, 0, 255)))
        #expect(image.values.contains(SIMD4(0, 255, 0, 255)))
    }

    // --- [DOMAINS]

    @Test(arguments: [([2, 3], nil, 1...4), ([120], 0...100, 0...121)] as [([Double], ClosedRange<Double>?, ClosedRange<Double>)]) @MainActor func anEditedAxisLeavesRoomForItsKnotsToMove(
        knots: [Double], suggestion: ClosedRange<Double>?, fitted: ClosedRange<Double>
    ) {
        let limits = ChartDomains.AxisLimits(horizontal: [NumericScale(in: 0...200, step: 1)])
        expectNoDifference(limits.fitted(knots, on: .horizontal, suggesting: suggestion), fitted)
        expectNoDifference(limits.fitted(knots, on: .vertical, suggesting: suggestion), nil)
    }

    @MainActor @Test func aHandleOnAnAxisThatGrowsLeftwardReadsBackItsPlaceAndTurnsItsKeys() throws {
        try LeftwardChart.withPlot { handle, proxy, shown in
            let place = try #require(handle.location(of: SIMD2(20, 80), on: proxy, in: shown, inset: 0, direction: .leftToRight))
            #expect(place.x > shown.container.midX)
            #expect(place.y < shown.container.midY)
            try #require(handle.tracks.count == 2)
            try zip(handle.tracks, [20.0, 80]).forEach { track, value in
                let measured = try #require(handle.value(at: place, on: track, of: proxy, in: shown))
                #expect(abs(measured - value) <= 1e-6)
            }
            let mapping = ChartDomains.Mapping(proxy, in: shown)
            let turned = [LayoutDirection.leftToRight, .rightToLeft].map { direction in handle.directions(for: mapping, in: direction).reversed }
            expectNoDifference(turned, [.horizontal, []])
            let end = CGPoint(x: shown.container.maxX, y: shown.container.maxY)
            #expect(shown.includes(end))
            #expect(!shown.includes(CGPoint(x: end.x.nextUp, y: end.y)))
            #expect(!shown.includes(CGPoint(x: end.x, y: end.y.nextUp)))
        }
    }

    @MainActor @Test func aReversedLogarithmicTrackInvertsTheDisplayedDistance() throws {
        try LeftwardChart.withPlot(logarithmic: true) { handle, proxy, shown in
            let track = try #require(handle.tracks.first)
            let first = try #require(proxy.position(forX: 1.0))
            let last = try #require(proxy.position(forX: 100.0))
            #expect(first > last)
            let center = (first + last) / 2
            let cursor = shown.location(of: CGPoint(x: center, y: 0))
            let midpoint = try #require(handle.value(at: cursor, on: track, of: proxy, in: shown))
            #expect(abs(midpoint - 10) < 1e-6)
            let right = shown.location(of: CGPoint(x: center + (first - last) * 0.075, y: 0))
            let value = try #require(handle.value(at: right, on: track, of: proxy, in: shown))
            #expect(abs(value - pow(10.0, 0.85)) < 1e-6)
            let projected = try #require(handle.coordinate(of: value, on: track, in: proxy))
            #expect(abs(projected + shown.plot.minX - right.x) < 1e-6)
        }
    }

    @MainActor @Test(arguments: [false, true]) func aPairOfCoordinatesIsOneReversibleEdit(cancel: Bool) async throws {
        let original = SIMD2(20.0, 80.0)
        var writes: [SIMD2<Double>] = []
        var point: EditSession<SIMD2<Double>>?
        let source = Binding(get: { writes.last ?? original }, set: { writes.append($0) })
        let chart = LeftwardChart(point: Edited(source)) { handle, _, _ in point = handle.point }.editCommit(.atEnd).undoable("Point")
        try await Offscreen().withWindow(chart, size: CGSize(width: 300, height: 200)) { window in
            let undo = try #require(window.undoManager)
            let session = try #require(point)
            let hold = try #require(session.claim())
            hold.part(\.x).set(90)
            hold.part(\.y).set(10)
            let final = SIMD2(90.0, 10.0)
            expectNoDifference(session.value, final)
            #expect(writes.isEmpty)
            hold.end(reverting: cancel)
            hold.set(.zero)
            hold.end()
            expectNoDifference(writes, cancel ? [] : [final])
            #expect(undo.canUndo == !cancel)
            undo.undo()
            expectNoDifference(source.wrappedValue, original)
            #expect(!undo.canUndo)
            #expect(undo.canRedo == !cancel)
        }
    }

    @MainActor @Test(arguments: [false, true]) func aHorizontalPressKeepsItsRequestedHeightAcrossConstrainedReadbacks(cancel: Bool) throws {
        try LeftwardChart.withPlot { handle, proxy, frames in
            let origin = SIMD2(20.0, 80.0)
            var point = origin
            var requests: [SIMD2<Double>] = []
            let root = EditSession(Binding(get: { point }, set: { point = $0 }))
            let constrained = root.map(\.self) { next, _ in
                requests.append(next)
                return SIMD2(next.x, next.y - 1)
            }
            let handle = ChartHandle(id: 0, point: constrained, x: handle.tracks[0], y: handle.tracks[1], adjustment: root)
            let mapping = ChartDomains.Mapping(proxy, in: frames)
            let domains = ChartDomains()
            let grip = ChartGrip(handle, active: nil, proxy: proxy, mapping: mapping, direction: .leftToRight, size: 10, reach: 16, radius: nil)
            let start = try #require(grip.control?.center)
            let contact = Contact(start: start, location: start, localLocation: start, velocity: .zero, timestamp: 0, duration: 0, modifiers: [])
            let config = Drag.Configuration(minimumDistance: 0)
            let held = ChartPress(contact, grip: grip, center: start, suggestion: nil, domains: domains, mapping: mapping, drag: config, metrics: .init())
            try #require(domains.begin(mapping, for: held.source))
            var drag = Drag(configuration: config)
            _ = drag.receive(.began(location: start, timestamp: 0))
            let first = try #require(handle.location(of: SIMD2(30, 80), on: proxy, in: frames, inset: 0, direction: .leftToRight))
            let second = try #require(handle.location(of: SIMD2(40, 80), on: proxy, in: frames, inset: 0, direction: .leftToRight))
            let packets: [Drag.Event] = [.changed(location: first, timestamp: 1), .changed(location: second, timestamp: 2), .ended(location: second, timestamp: 3)]
            try packets.forEach { packet in
                let sample = try #require(drag.receive(packet)?.sample)
                #expect(held.advance(sample, for: grip, on: proxy, by: .init(), while: { true }))
                #expect(grip.adjustment.claim() == nil)
                #expect(held.matches(grip, in: proxy, mapping: mapping))
            }
            expectNoDifference(requests, [SIMD2(30, 80), SIMD2(40, 80)])
            #expect(held.hasMoved)
            held.end(reverting: cancel)
            expectNoDifference(point, cancel ? origin : SIMD2(40, 79))
            #expect(!domains.isEditing)
            grip.adjustment.part(\.x).set(50)
            #expect(point.x == 50)
            #expect(requests.count == 2)
        }
    }

    @MainActor @Test(arguments: [false, true]) func aMountedDragChoosesTheSelectedOverlappingGripAndCancelsItsClick(cancel: Bool) throws {
        let origin = SIMD2(50.0, 50.0)
        var point = origin
        var choice: Int? = 1
        var clicks: [Int] = []
        var center: CGPoint?
        var reset: Int?
        let root = EditSession(Binding(get: { point }, set: { point = $0 }))
        let axis = AdjustableAxis("Value", on: NumericScale(in: 0...100, step: 1))
        let handles: [ChartHandle<Int>] = [1, 2].map { id in ChartHandle(id: id, point: root, x: axis, y: axis, reset: (Text("Reset"), { reset = id })) }
        let chart = Chart { PointMark(x: .value("X", 50.0), y: .value("Y", 50.0)) }.chartXScale(domain: 0.0...100).chartYScale(domain: 0.0...100).chartBackground { proxy in
            GeometryReader { geometry in
                Color.clear.onChange(of: geometry.size, initial: true) {
                    center = ChartPlotFrames(proxy, in: geometry).flatMap { handles[0].location(of: origin, on: proxy, in: $0, inset: 0, direction: .leftToRight) }
                }
            }
        }.chartHandles(handles, selection: Binding(get: { choice }, set: { choice = $0 }), onClick: { id, _, _ in clicks.append(id) }).chartStyle {
            $0.inspection.handleDrag = .init(allowsSimultaneousRecognition: true)
        }
        let size = CGSize(width: 400, height: 300)
        let window = OffscreenWindow(size: size)
        defer { window.close() }
        window.contentView = Offscreen().host(chart, size: size)
        let pointer = try #require(window.contacts.first { $0.drag?.allowsSimultaneousRecognition == true })
        let start = try #require(center)
        try pointer.drag(from: start, to: start, modifiers: .option)
        #expect(reset == 1)
        try pointer.drag(from: start, to: CGPoint(x: start.x + 40, y: start.y), cancel: cancel) {
            #expect(root.isActive)
            #expect(root.claim() == nil)
            #expect(point.x > origin.x)
        }
        #expect(clicks.isEmpty)
        #expect(choice == 1)
        #expect(!root.isActive)
        #expect((point == origin) == cancel)
    }

    @MainActor @Test func aStaleReleaseCannotUnpinEitherChart() throws {
        try LeftwardChart.withPlot { _, proxy, frames in
            let mapping = ChartDomains.Mapping(proxy, in: frames)
            let (left, right) = (ChartDomains(), ChartDomains())
            let (first, second) = (UUID(), UUID())
            let a = ChartDomains.Bounds(x: 0...100, y: 0...100, length: 10, leading: 30)
            let b = ChartDomains.Bounds(x: 1...50, y: 2...20, length: nil, leading: nil)
            left.measure(mapping, bounds: a) { _ in }
            right.measure(mapping, bounds: b) { _ in }
            #expect(left.begin(mapping, for: first))
            #expect(!left.begin(mapping, for: second))
            #expect(right.begin(mapping, for: second))
            left.measure(mapping, bounds: b) { _ in }
            left.end(second)
            right.end(first)
            expectNoDifference(left.held, a)
            expectNoDifference(right.held, b)
            left.end(first)
            expectNoDifference(left.held, nil)
            expectNoDifference(right.held, b)
            right.end(second)
            expectNoDifference(right.held, nil)
        }
    }
}
