internal import CoreGraphics
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Canvas

// --- [TESTS] ---------------------------------------------------------------------------

struct ChartAndDiagramTests {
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

    @Test func activityCalendarProjection() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        calendar.locale = .testPOSIX

        let start = Date.testEpoch
        let end = try #require(calendar.date(byAdding: .day, value: 13, to: start))
        let activityCalendar = try #require(ActivityCalendar(start...end, calendar: calendar))
        let hasAtLeastTwo = activityCalendar.weekCount >= 2
        let firstWeekExists = activityCalendar.week(at: 0) != nil
        let outOfBoundsNil = activityCalendar.week(at: activityCalendar.weekCount) == nil
        #expect(hasAtLeastTwo)
        #expect(firstWeekExists)
        #expect(outOfBoundsNil)

        let singleDay = try #require(ActivityCalendar(start...start, calendar: calendar))
        expectNoDifference(singleDay.weekCount, 1)
    }

    @Test func graphEdgeRoutingGeometry() {
        let bezier = GraphEdgeGeometry(start: .zero, end: CGPoint(x: 100, y: 0), startEdge: .trailing, endEdge: .leading, style: .bezier())
        let bezierOK = abs(bezier.midpoint.x - 50) < 1e-6 && abs(bezier.midpoint.y - 0) < 1e-6
        #expect(bezierOK)
        #expect(!bezier.path.isEmpty)

        let orthogonal = GraphEdgeGeometry(start: .zero, end: CGPoint(x: 120, y: 80), startEdge: .trailing, endEdge: .leading, style: .orthogonal(cornerRadius: 8))
        let vertices = orthogonal.orthogonalVertices()
        expectNoDifference(vertices.count, 6)
        expectNoDifference(vertices.first, .zero)
        expectNoDifference(vertices.last, CGPoint(x: 120, y: 80))
        #expect(!orthogonal.path.isEmpty)

        let corner = GraphEdgeGeometry(start: .zero, end: CGPoint(x: 100, y: 100), startEdge: .trailing, endEdge: .top, style: .orthogonal(cornerRadius: 0))
        expectNoDifference(corner.orthogonalVertices().count, 5)
        let cornerMidOK = abs(corner.midpoint.x - 100) < 1e-6 && abs(corner.midpoint.y - 0) < 1e-6
        #expect(cornerMidOK)
    }
}
