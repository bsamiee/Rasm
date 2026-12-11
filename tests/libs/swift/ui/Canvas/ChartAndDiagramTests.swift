@testable internal import Canvas
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import SwiftUI
internal import TestSupport
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite("Charts & Diagrams")
struct ChartAndDiagramTests {
    @Test("HistogramBin bins finite values and filters non-finite entries")
    func histogramBinCounts() {
        let bins = HistogramBin.counts([1, 2, 2, 4, .nan, .infinity, 5], binCount: 4)
        #expect(!bins.isEmpty)
        expectNoDifference(bins.reduce(0) { sum, bin in sum + bin.count }, 5)

        let constantBins = HistogramBin.counts([10, 10, 10])
        expectNoDifference(constantBins.count, 1)
        expectNoDifference(constantBins.first?.count, 3)

        #expect(HistogramBin.counts([.nan, .infinity]).isEmpty)
    }

    @Test("ActivityCalendar computes deterministic week slices from testEpoch")
    func activityCalendarProjection() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .testGMT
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

    @Test("SeriesChartModel disambiguates duplicate series names, tracks seriesCount, and bridges gaps")
    func seriesChartModelGroupingAndGaps() {
        let first = ChartSeries("CPU", samples: [.init(0.0, 10), .init(1.0, nil), .init(2.0, 30)])
        let duplicate = ChartSeries("CPU", samples: [.init(0.0, 20)])
        let existingSuffixed = ChartSeries("CPU (2)", samples: [.init(0.0, 25)])

        let model = SeriesChartModel([first, duplicate, existingSuffixed], style: .line(), baseline: nil, showsExtrema: true)
        expectNoDifference(model.observations.count, 4)
        expectNoDifference(model.gaps.count, 2)
        expectNoDifference(model.seriesCount, 3)
        expectNoDifference(Set(model.observations.map(\.series)), ["CPU", "CPU (2)", "CPU (3)"])
    }

    @Test("GraphEdgeGeometry computes Bezier and arc-length orthogonal midpoints")
    func graphEdgeRoutingGeometry() {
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
