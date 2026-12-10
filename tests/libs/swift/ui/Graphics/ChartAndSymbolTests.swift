import CoreGraphics
import CustomDump
import Foundation
@testable import Graphics
import SwiftUI
import Synchronization
import TestSupport
import Testing
import UniformTypeIdentifiers

// --- [SUITE] ---------------------------------------------------------------------------

@Suite("Charts, Diagrams & Symbols")
struct ChartAndSymbolTests {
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
        #expect(activityCalendar.weekCount >= 2)
        #expect(activityCalendar.week(at: 0) != nil)
        #expect(activityCalendar.week(at: activityCalendar.weekCount) == nil)

        #expect(ActivityCalendar(end...start, calendar: calendar) == nil)
    }

    @Test("SeriesChartModel disambiguates duplicate series names and bridges missing gaps")
    func seriesChartModelGroupingAndGaps() {
        let first = ChartSeries(
            "CPU",
            samples: [
                .init(0.0, 10),
                .init(1.0, nil),
                .init(2.0, 30),
            ],
        )
        let duplicate = ChartSeries(
            "CPU",
            samples: [
                .init(0.0, 20)
            ],
        )

        let model = SeriesChartModel([first, duplicate], style: .line(), baseline: nil, showsExtrema: true)
        expectNoDifference(model.observations.count, 3)
        expectNoDifference(model.gaps.count, 2)
        expectNoDifference(Set(model.observations.map(\.series)), ["CPU", "CPU (2)"])
    }

    @Test("FileIconCache resolves UTType hierarchy deterministically and evicts LRU entries")
    func fileIconCacheHierarchyAndLRU() async {
        let resolvedTypes = Mutex<[UTType]>([])
        let cache = FileIconCache(capacity: 2) { request in
            switch request {
                case .contentType(let type, _):
                    resolvedTypes.withLock { list in list.append(type) }
                    return .drawing(SymbolDrawing(bounds: CGRect(x: 0, y: 0, width: Double(type.identifier.count), height: 10), layers: []))
                case .file(_, let type, _):
                    resolvedTypes.withLock { list in list.append(type) }
                    return .drawing(SymbolDrawing(bounds: CGRect(x: 0, y: 0, width: Double(type.identifier.count), height: 10), layers: []))
            }
        }

        let codeDrawing = SymbolDrawing(bounds: CGRect(x: 0, y: 0, width: 16, height: 16), layers: [])
        let dataDrawing = SymbolDrawing(bounds: CGRect(x: 0, y: 0, width: 8, height: 8), layers: [])
        let rules = FileIconRules(
            types: [
                .data: .drawing(dataDrawing),
                .sourceCode: .drawing(codeDrawing),
            ]
        )

        let swiftMatch = rules.icon(for: .swiftSource)
        expectNoDifference(swiftMatch, .drawing(codeDrawing))

        _ = await cache.icon(for: .json)
        _ = await cache.icon(for: .png)
        expectNoDifference(await cache.count, 2)
        expectNoDifference(resolvedTypes.withLock { list in list }, [.json, .png])

        _ = await cache.icon(for: .json)
        expectNoDifference(resolvedTypes.withLock { list in list }, [.json, .png])

        _ = await cache.icon(for: .pdf)
        expectNoDifference(await cache.count, 2)
        #expect(await cache.cachedIcon(for: .png) == nil)
        #expect(await cache.cachedIcon(for: .json) != nil)
        #expect(await cache.cachedIcon(for: .pdf) != nil)
        expectNoDifference(resolvedTypes.withLock { list in list }, [.json, .png, .pdf])
    }

    @Test("GraphEdgeGeometry computes Bezier midpoint and orthogonal routing vertices")
    func graphEdgeRoutingGeometry() {
        let bezier = GraphEdgeGeometry(
            start: .zero,
            end: CGPoint(x: 100, y: 0),
            startEdge: .trailing,
            endEdge: .leading,
            style: .bezier(),
        )
        #expect(abs(bezier.midpoint.x - 50) < 1e-6)
        #expect(abs(bezier.midpoint.y) < 1e-6)
        #expect(!bezier.path.isEmpty)

        let orthogonal = GraphEdgeGeometry(
            start: .zero,
            end: CGPoint(x: 120, y: 80),
            startEdge: .trailing,
            endEdge: .leading,
            style: .orthogonal(cornerRadius: 8),
        )
        let vertices = orthogonal.orthogonalVertices()
        expectNoDifference(vertices.count, 6)
        expectNoDifference(vertices.first, .zero)
        expectNoDifference(vertices.last, CGPoint(x: 120, y: 80))
        #expect(!orthogonal.path.isEmpty)
    }
}
