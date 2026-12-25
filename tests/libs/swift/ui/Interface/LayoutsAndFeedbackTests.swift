internal import AppKit
internal import Color
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct LayoutsAndFeedbackTests {

    // --- [LAYOUT]

    @MainActor @Test(arguments: [(CGFloat(248), CGFloat(24)), (247, 52)]) func layoutThatFitsChangesOrientationAtItsMinimumWidth(width: CGFloat, height: CGFloat) {
        let adaptive = LayoutThatFits(in: .horizontal, HStackLayout(spacing: 8), VStackLayout(alignment: .leading, spacing: 4)) {
            Color.clear.frame(width: 120, height: 24)
            Color.clear.frame(width: 120, height: 24)
        }

        let host = Offscreen().host(adaptive.frame(width: width))
        expectNoDifference(host.bounds.size, CGSize(width: width, height: height))
    }

    @MainActor @Test func alignedColumnsShareTheirWidthAcrossSeparateRows() {
        var starts: [CGFloat: CGFloat] = [:]
        let rows = VStack(alignment: .leading, spacing: 6) {
            ForEach([CGFloat(32), 80], id: \.self) { width in
                HStack(spacing: 12) {
                    Color.clear.frame(width: width, height: 16).alignedColumn(0)
                    Color.clear.frame(width: 20, height: 16).onGeometryChange(for: CGFloat.self) { geometry in
                        geometry.frame(in: .named("rows")).minX
                    } action: { start in
                        starts[width] = start
                    }.alignedColumn(1, fills: true)
                }
            }
        }.alignedColumns().coordinateSpace(.named("rows"))

        let host = Offscreen().host(rows, size: CGSize(width: 320, height: 80))
        withExtendedLifetime(host) { expectNoDifference(starts, [32: 92, 80: 92]) }
    }

    @Test(arguments: [(10.3, 0.5, 10.5), (10.2, 0.5, 10), (10.6, 1, 11), (7.25, 0, 7.25)] as [(CGFloat, CGFloat, CGFloat)]) func lengthsRoundToTheNearestDevicePixel(
        length: CGFloat, pixel: CGFloat, expected: CGFloat
    ) { expectNoDifference(length.rounded(toPixel: pixel), expected) }

    @MainActor @Test func aSymbolStandsBesideTheFirstLineOfWrappedText() {
        var centers: [Int: CGFloat] = [:]
        let row = { (lines: Int) in
            HStack(alignment: .firstTextMidline, spacing: 0) {
                Color.clear.frame(width: 4, height: 4).onGeometryChange(for: CGFloat.self) { geometry in
                    geometry.frame(in: .named("row")).midY
                } action: { center in
                    centers[lines] = center
                }
                Text(verbatim: Array(repeating: "Line", count: lines).joined(separator: "\n"))
            }.coordinateSpace(.named("row"))
        }
        let hosts = [1, 3].map { Offscreen().host(row($0)) }
        withExtendedLifetime(hosts) { expectNoDifference(centers[3], centers[1]) }
    }

    // --- [FEEDBACK]

    @Test(arguments: [(0.79, nil), (0.8, .warning), (0.97, .destructive), (-1, nil), (.nan, nil)] as [(Double, SolvedColorScheme.Role?)]) func aMeterShowsTheHighestThresholdItReached(
        fraction: Double, role: SolvedColorScheme.Role?
    ) {
        let options = MeterOptions(
            form: .track, edge: .leading, thickness: nil, tint: AnyShapeStyle(.red), insets: [], currency: .live, thresholds: [.destructive: 0.95, .warning: 0.8], labels: .stacked)
        expectNoDifference(options.threshold(reachedBy: fraction), role)
    }

    @Test func aFinishedMarqueeStartsAgainWhenAskedAndRestsWhenThePointerLeaves() {
        let run = MarqueeLaps.Run(distance: 120, travelTime: .seconds(4), pause: .seconds(1), returns: false)
        var laps = MarqueeLaps()
        expectNoDifference(laps.current(run), run)
        laps.finish(run)
        laps.ask(false)
        expectNoDifference(laps.current(run), nil)
        laps.ask(true)
        expectNoDifference(laps.current(run), run)
    }

    @Test(
        arguments: [([25, 50], 100, 0.75, [50, 150]), ([60, 80], 100, 1, [86, 200]), ([25, 50], nil, 1, [67, 200]), ([.nan, -5, .infinity, 10], 0, 0, [0, 0, 0, 0]), ([], 100, 0, [])]
            as [([Double], Double?, Double, [CGFloat])]) func segmentsShareTheFilledPixelsOfAMeter(values: [Double], capacity: Double?, fill: Double, boundaries: [CGFloat])
    {
        let reading = MeterReading(values: values, capacity: capacity)
        expectNoDifference(reading.fill, fill)
        expectNoDifference(reading.pixelBoundaries(totalPixels: 200), boundaries)
    }
}
