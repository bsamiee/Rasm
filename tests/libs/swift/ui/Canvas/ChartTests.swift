internal import AppKit
internal import Charts
internal import CoreGraphics
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import ImageIO
internal import Interface
internal import OrderedCollections
internal import SwiftUI
internal import TestSupport
internal import Testing
internal import UniformTypeIdentifiers

@testable internal import Canvas

// --- [FIXTURES] ------------------------------------------------------------------------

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

extension DateComponents { fileprivate static func day(_ year: Int, _ month: Int, _ day: Int, hour: Int? = nil) -> Self { Self(year: year, month: month, day: day, hour: hour) } }

extension ActivityCalendar { fileprivate func days(_ dates: [Date]) -> [Int] { dates.map { date in calendar.component(.day, from: date) } } }

private struct LeftwardChart: View {
    @Edited var point: SIMD2<Double>
    let found: (ChartHandle<Int>, ChartProxy, ChartPlotFrames?) -> Void

    var body: some View {
        let scale = NumericScale(in: 0...100, step: 1)
        let handle = ChartHandle(id: 0, point: $point, x: AdjustableAxis("Across", on: scale), y: AdjustableAxis("Up", on: scale), reset: nil)
        Chart { ForEach([0.0, 100], id: \.self) { place in PointMark(x: .value("Across", place), y: .value("Up", place)) } }.chartXScale(domain: .automatic(reversed: true)).chartOverlay { proxy in
            GeometryReader { geometry in
                Color.clear.onChange(of: geometry.size, initial: true) { found(handle, proxy, ChartPlotFrames(proxy, in: geometry)) }
            }
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct ChartTests {
    // --- [TEXT]

    @Test(arguments: [("GMT", 0.125, 0.875), ("GMT", 0.125125, 0.12525), ("Asia/Tokyo", 0, 3_600)]) func neighboringMomentsNeverReadAlike(zone: String, first: Double, second: Double) throws {
        let moments = [first, second].map { offset in Date.testEpoch + offset }
        let text = try SeriesText<Date>(positions: ChartDimension("Time"), values: ChartDimension("Load"), domain: OrderedSet(moments), locale: .testPOSIX, calendar: gregorian(in: zone))
        #expect(text.position(moments[0]) != text.position(moments[1]))
    }

    @Test func theHourThatComesTwiceReadsApart() throws {
        let calendar = try gregorian(in: "America/Chicago")
        let first = try #require(try gregorian().date(from: .day(2025, 11, 2, hour: 6)))
        let text = SeriesText<Date>(positions: ChartDimension("Time"), values: ChartDimension("Load"), domain: [first, first + 3_600], locale: .testPOSIX, calendar: calendar)
        #expect(calendar.component(.hour, from: first) == calendar.component(.hour, from: first + 3_600))
        #expect(text.position(first) != text.position(first + 3_600))
    }

    @Test func aMomentReadsAsTheDayOfItsOwnTimeZone() throws {
        let calendar = try gregorian(in: "Asia/Tokyo")
        let midnight = try #require(calendar.date(from: .day(2026, 12, 24)))
        let text = SeriesText<Date>(positions: ChartDimension("Time"), values: ChartDimension("Load"), domain: [midnight, midnight + 86_400], locale: .testPOSIX, calendar: calendar)
        #expect(text.position(midnight).contains("24"))
    }

    // --- [EXPORT]

    private static let wall: ChartData<Double> = [ChartSeries("Heat, \"north\"\r\nwall", samples: [.init(0, 1.5), .init(1, nil), .init(2, -3)])]

    @MainActor private static func export(_ style: ChartStyle.Export = .init(), includingGaps: Bool = true) -> ChartExport {
        ChartExport("Heat", style: style) {
            wall.table(positions: "Hour", series: "Series", values: "Value", includingGaps: includingGaps, locale: .testPOSIX)
        } picture: {
            Rectangle().fill(.blue)
        }
    }

    @MainActor @Test(arguments: [(false, []), (true, ["1.0,\"Heat, \"\"north\"\"\r\nwall\","])] as [(Bool, [String])]) func aTableQuotesItsTextAndLeavesAGapEmpty(includingGaps: Bool, gap: [String]) {
        let rows = ["Hour,Series,Value", "0.0,\"Heat, \"\"north\"\"\r\nwall\",1.5"] + gap + ["2.0,\"Heat, \"\"north\"\"\r\nwall\",-3.0"]
        expectNoDifference(Self.export(includingGaps: includingGaps).text, rows.joined(separator: "\r\n"))
    }

    @MainActor @Test func aPictureAndAPageTakeTheSizeOfTheirStyle() throws {
        let export = Self.export(.init(width: 320, height: 180, scale: 2))
        let source = try #require(CGImageSourceCreateWithData(try export.data(as: .png) as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        expectNoDifference([image.width, image.height], [640, 360])
        let provider = try #require(CGDataProvider(data: try export.data(as: .pdf) as CFData))
        let page = try #require(CGPDFDocument(provider)?.page(at: 1))
        expectNoDifference(page.getBoxRect(.mediaBox), CGRect(x: 0, y: 0, width: 320, height: 180))
    }

    @MainActor @Test func aCopyThatCannotBeDrawnLeavesThePasteboardAsItWas() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let export = Self.export()
        try export.copy(to: pasteboard)
        #expect(throws: CocoaError.self) { try Self.export(.init(width: 0, height: 100, scale: 2)).copy(to: pasteboard) }
        expectNoDifference(pasteboard.string(forType: .string), export.text)
        expectNoDifference(pasteboard.data(forType: .init(UTType.commaSeparatedText.identifier)), Data(export.text.utf8))
        let types = pasteboard.types ?? []
        expectNoDifference([NSPasteboard.PasteboardType.pdf, .png].filter { type in !types.contains(type) }, [])
    }

    @Test func aDatedTableKeepsWhatItsTimestampRoundsAway() {
        let moments = [0.125125, 0.12525].map(Date.init(timeIntervalSinceReferenceDate:))
        let rows = ChartData([ChartSeries("Pulse", samples: [.init(moments[0], 4), .init(moments[1], nil)])]).table(
            positions: "Time", series: "Series", values: "Value", includingGaps: true, locale: .testPOSIX
        ).dropFirst()
        expectNoDifference(rows.map { row in row[2] }, ["4.0", ""])
        expectNoDifference(rows.map { row in Double(row[3]) }, moments.map(\.timeIntervalSinceReferenceDate))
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
        expectNoDifference(data.bins.map(\.count).reduce(0, +), 4)
    }

    @Test(arguments: [[-Double.greatestFiniteMagnitude, 0, Double.greatestFiniteMagnitude], [1, 1.0.nextUp], [0, Double.leastNonzeroMagnitude]]) func aHistogramHoldsSpansNoStrideDivides(
        samples: [Double]
    ) {
        let data = HistogramData(samples)
        expectNoDifference(data.bins.map(\.count).reduce(0, +), samples.count)
        expectNoDifference(samples.filter { sample in data.index(containing: sample) == nil }, [])
    }

    // --- [ACTIVITY]

    @Test(arguments: [(3, [50, 10], [0, 1, 1, 1, 1, 2, 2]), (1, nil, [0, 0, 0, 0, 0, 0, 0])] as [(Int, [Int]?, [Int])]) func aDayTakesTheLevelOfTheLimitItReaches(
        steps: Int, limits: [Int]?, levels: [Int]
    ) throws {
        let counts = [0, 1, 2, 4, 9, 10, 90]
        expectNoDifference(try counts.map(activity(counts).levels(steps: steps, thresholds: limits)), levels)
    }

    @Test func busyDaysStandApartFromQuietOnesWithoutLimits() throws {
        let counts = [0, 1, 2, 4, 37, 90]
        let levels = try counts.map(activity(counts).levels(steps: 5, thresholds: nil))
        #expect(levels == levels.sorted())
        expectNoDifference([levels.first, levels.last], [0, 4])
        #expect(levels[4] > levels[3])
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

    @Test func aDayTheCalendarLeftOutHasNoCellAndIsPassedOver() throws {
        let model = try activity(in: "Pacific/Apia", from: .day(2011, 12, 18), through: .day(2011, 12, 31))
        let readings = ActivityReadings(model: model, locale: .testPOSIX)
        let (before, week) = (model.days(inWeek: 0), model.days(inWeek: 1))
        expectNoDifference(model.days(week), [25, 26, 27, 28, 29, 31])
        expectNoDifference([6, 7].map { weekday in model.date(week: 1, weekday: weekday) }, [nil, model.lastDay])
        expectNoDifference([readings.neighbor(of: week[4], toward: .down), readings.neighbor(of: week[5], toward: .up)], [week[5], week[4]])
        expectNoDifference([5, 6].map { day in readings.neighbor(of: before[day], toward: .right) }, [nil, week[5]])
        expectNoDifference(readings.neighbor(of: week[5], toward: .left), before[6])
    }

    @Test func aWeekScrolledPartlyOutOfTheWindowIsReadAtTheMiddleOfWhatShows() throws {
        let readings = ActivityReadings(model: try activity(Array(repeating: 1, count: 21)), locale: .testPOSIX, ratio: 0.5, window: 0.5...2.25)
        expectNoDifference([0, 1, 2].map(readings.exposed), [0.5...0.75, 1.25...1.75, nil])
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
        var found: (handle: ChartHandle<Int>, proxy: ChartProxy, frames: ChartPlotFrames?)?
        let host = Offscreen().host(LeftwardChart(point: Edited(.constant(SIMD2(20, 80)))) { handle, proxy, frames in found = (handle, proxy, frames) }, size: CGSize(width: 300, height: 200))
        try withExtendedLifetime(host) {
            let (handle, proxy, frames) = try #require(found)
            let shown = try #require(frames)
            let place = try #require(handle.location(of: SIMD2(20, 80), on: proxy, in: shown, inset: 0, direction: .leftToRight))
            #expect(place.x > shown.container.midX && place.y < shown.container.midY)
            let strays = try zip(handle.tracks, [20.0, 80]).map { track, value in abs(try #require(handle.value(at: place, on: track, of: proxy, in: shown)) - value) }
            expectNoDifference(strays.filter { stray in stray > 1e-6 }, [])
            let mapping = ChartDomains.Mapping(proxy, in: shown)
            let turned = [LayoutDirection.leftToRight, .rightToLeft].map { direction in handle.directions(for: mapping, in: direction).reversed }
            expectNoDifference(turned, [.horizontal, []])
        }
    }
}
