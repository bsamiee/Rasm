internal import CoreGraphics
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Canvas

// --- [TESTS] ---------------------------------------------------------------------------

struct ChartTests {
    @Test func relabelingDataDoesNotChangeThePlotSeriesOrJoinAcrossMissingSamples() {
        func chart(_ title: String) -> SeriesChartModel<Double> {
            let samples: [ChartSeries<Double>.Sample] = [.init(0, 10), .init(1, nil), .init(2, 30)]
            return SeriesChartModel([ChartSeries(title, samples: samples), ChartSeries(title, samples: [.init(0, 20)])], style: .line(), baseline: nil, showsExtrema: false)
        }
        let before = chart("Temperature")
        let localized = chart("Température")
        expectNoDifference(localized.observations.map(\.series), before.observations.map(\.series))
        expectNoDifference(Set(localized.observations.map(\.series)).count, 2)
        expectNoDifference(Set(localized.observations.map(\.run)).count, 3)
        expectNoDifference(localized.gaps.map(\.position), [0, 2])
    }

    @Test func dateChartSpeaksTheDayOfItsOwnTimeZone() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Tokyo"))
        let midnight = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 24)))
        let samples: [ChartSeries<Date>.Sample] = [.init(midnight, 1), .init(midnight + 3_600, 2)]
        let model = SeriesChartModel([ChartSeries("Load", samples: samples)], style: .line(), baseline: nil, showsExtrema: false)
        let projection = model.accessibilityProjection(
            positionTitle: "Time", valueTitle: "Load", locale: .testPOSIX, calendar: calendar, valueGuides: [], layoutDirection: .leftToRight, isContinuous: true)
        let spoken: String? =
            switch projection.data().axis {
            case .numeric(_, _, let format): format(0)
            case .categorical: nil
            }
        #expect(spoken?.contains("24") == true)
    }

    @Test func barChartsReserveExplicitIDsEvenWhenEarlierSeriesHaveTheSameTitleOrID() {
        let samples: [ChartSeries<Double>.Sample] = [.init(0, 10)]
        let data = [ChartSeries("CPU", samples: samples), ChartSeries("CPU", samples: samples, id: 0), ChartSeries("CPU", samples: samples, id: 0)]
        let chart = SeriesChartModel(data, style: .bars(axis: .horizontal), baseline: nil, showsExtrema: false)
        let ids = chart.observations.map(\.series)
        expectNoDifference(ids.dropFirst().first, 0)
        expectNoDifference(Set(ids).count, data.count)
        #expect(chart.verticalDomain)
    }

    @Test func heatmapPaletteCannotLoseEveryUsableColorAfterStyleEdits() {
        var style = ChartStyle.Heatmap(intensityStops: [0.2, 0.8])
        style.intensityStops = [-2, .nan, 0.7, 2]
        expectNoDifference(style.intensityStops, [0, 0.7, 1])
        style.intensityStops = []
        #expect(!style.intensityStops.isEmpty)
    }

    @Test func histogramBinCounts() {
        let bins = HistogramBin.counts([1, 2, 2, 4, .nan, .infinity, 5], binCount: 4)
        #expect(!bins.isEmpty)
        expectNoDifference(bins.reduce(0) { sum, bin in sum + bin.count }, 5)

        let constantBins = HistogramBin.counts([10, 10, 10])
        expectNoDifference(constantBins.count, 1)
        expectNoDifference(constantBins.first?.count, 3)

        #expect(HistogramBin.counts([.nan, .infinity]).isEmpty)
    }

    @Test(arguments: [nil, Int.max]) func histogramStaysWithinItsLargestNumberOfBins(binCount: Int?) {
        let bins = HistogramBin.counts([0, 1e-9, 2e-9, 1e9], binCount: binCount, maximumBinCount: 50)
        #expect(bins.count <= 52)
        expectNoDifference(bins.reduce(0) { sum, bin in sum + bin.count }, 4)
    }

    @Test func burstOfSamplesScrollsNoFartherThanTheLimit() {
        let samples: [ChartSeries<Double>.Sample] = [.init(0, 1), .init(1e-6, 2), .init(1_000_000, 3)]
        let model = SeriesChartModel([ChartSeries("Load", samples: samples)], style: .line(minimumPointSpacing: 8), baseline: nil, showsExtrema: false)
        expectNoDifference(model.visibleLength(in: 500, limit: 100_000), 5_000)
    }

    @Test func activityCalendarProjection() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        calendar.locale = .testPOSIX

        let start = Date.testEpoch
        let end = try #require(calendar.date(byAdding: .day, value: 13, to: start))
        let activityCalendar = try #require(ActivityCalendar(start...end, calendar: calendar))
        #expect(activityCalendar.weekCount >= 2)
        #expect(activityCalendar.week(at: 0) != nil)
        #expect(activityCalendar.week(at: activityCalendar.weekCount) == nil)

        let singleDay = try #require(ActivityCalendar(start...start, calendar: calendar))
        expectNoDifference(singleDay.weekCount, 1)
    }
}
