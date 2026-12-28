internal import CustomDump
internal import Fixtures
internal import Foundation
internal import OrderedCollections
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Canvas

// --- [FIXTURES] ------------------------------------------------------------------------

private func calendar(in zone: TimeZone = .gmt) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    (calendar.locale, calendar.timeZone) = (.testPOSIX, zone)
    return calendar
}

private func activity(_ counts: [Int]) throws -> ActivityCalendar {
    let days = counts.enumerated().map { index, count in ActivityDay(Date.testEpoch + 86_400 * Double(index), count: count) }
    return try #require(ActivityCalendar(.init(days: days, range: Date.testEpoch...Date.testEpoch + 86_400 * Double(max(0, counts.count - 1)), calendar: calendar())))
}

// --- [TESTS] ---------------------------------------------------------------------------

struct ChartTests {
    // --- [TEXT]

    @Test func dateChartSpeaksTheDayOfItsOwnTimeZone() throws {
        let tokyo = calendar(in: try #require(TimeZone(identifier: "Asia/Tokyo")))
        let midnight = try #require(tokyo.date(from: DateComponents(year: 2026, month: 12, day: 24)))
        let nextHour = try #require(tokyo.date(byAdding: .hour, value: 1, to: midnight))
        let text = SeriesText<Date>(positions: ChartDimension("Time"), values: ChartDimension("Load"), domain: [midnight, nextHour], locale: .testPOSIX, calendar: tokyo)
        let label = text.position(midnight)
        #expect(label.contains("24"))
        #expect(label != text.position(nextHour))
    }

    @Test @MainActor func tableKeepsNamesWithSeparatorsInOneColumn() {
        let data: ChartData<Double> = [ChartSeries("Heat, \"north\"\r\nwall", samples: [.init(0, 1.5), .init(1, nil), .init(2, -3)])]
        let export = ChartExport("Heat") {
            data.table(positions: "Hour", series: "Series", values: "Value")
        } picture: {
            EmptyView()
        }
        expectNoDifference(export.text, "Hour,Series,Value\r\n0.0,\"Heat, \"\"north\"\"\r\nwall\",1.5\r\n2.0,\"Heat, \"\"north\"\"\r\nwall\",-3.0")
    }

    // --- [HISTOGRAM]

    @Test func histogramCountsEverySampleItCanPlace() {
        let data = HistogramData([1, 2, 2, 4, .nan, .infinity, 5], binCount: 4)
        expectNoDifference(data.bins.map(\.count), [1, 2, 0, 2])
        expectNoDifference(data.excludedCount, 2)
        expectNoDifference(HistogramData([10, 10, 10]).bins.map(\.count), [3])
        expectNoDifference(HistogramData([.nan, .infinity]).bins, [])
    }

    @Test(arguments: [nil, Int.max]) func histogramStaysWithinItsLargestNumberOfBins(binCount: Int?) {
        let data = HistogramData([0, 1e-9, 2e-9, 1e9], binCount: binCount, maximumBinCount: 50)
        #expect(data.bins.count <= 52)
        expectNoDifference(data.bins.reduce(0) { total, bin in total + bin.count }, 4)
    }

    @Test(arguments: [[-Double.greatestFiniteMagnitude, 0, Double.greatestFiniteMagnitude], [1, 1.0.nextUp], [0, Double.leastNonzeroMagnitude]]) func histogramHoldsSpansNoStrideDivides(
        samples: [Double]
    ) {
        let data = HistogramData(samples)
        expectNoDifference(data.bins.reduce(0) { total, bin in total + bin.count }, samples.count)
        expectNoDifference(samples.filter { sample in data.index(containing: sample) == nil }, [])
    }

    // --- [ACTIVITY]

    @Test func busyDaysStandApartFromQuietOnes() throws {
        let counts = [0, 1, 2, 4, 37, 90]
        let model = try activity(counts)
        let levels = counts.map(model.levels(steps: 5, thresholds: nil))
        #expect(levels[0] == 0)
        #expect(levels[4] > levels[3])
        #expect(levels.max() == 4)
        expectNoDifference(counts.map(model.levels(steps: 3, thresholds: [50, 10])), [0, 1, 1, 1, 2, 2])
        expectNoDifference(counts.map(model.levels(steps: 1, thresholds: nil)), [0, 0, 0, 0, 0, 0])
    }

    @Test(arguments: [([-2, Double.nan, 0.7, 2], [0, 0.7, 1]), ([Double.infinity], [0, 0.25, 0.5, 0.75, 1])]) func rampKeepsTheStopsItCanMix(stops: [Double], usable: [Double]) {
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
}
