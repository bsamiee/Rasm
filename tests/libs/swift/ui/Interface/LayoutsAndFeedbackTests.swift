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
                    }.alignedColumn(1, width: .filling)
                }
            }
        }.alignedColumns().coordinateSpace(.named("rows"))

        let host = Offscreen().host(rows, size: CGSize(width: 320, height: 80))
        withExtendedLifetime(host) { expectNoDifference(starts, [32: 92, 80: 92]) }
    }

    @MainActor @Test(arguments: [(280, 120, 160), (200, 120, 80), (150, 110, 40)] as [(CGFloat, CGFloat, CGFloat)]) func theColumnOfLeastPriorityGivesWayFirst(
        available: CGFloat, name: CGFloat, detail: CGFloat
    ) {
        var shown: [Int: CGFloat] = [:]
        let cell = { (column: Int, ideal: CGFloat) in
            Color.clear.frame(minWidth: 0, idealWidth: ideal, maxWidth: ideal, minHeight: 10).onGeometryChange(for: CGFloat.self) { geometry in
                geometry.size.width
            } action: { width in
                shown[column] = width
            }
        }
        let row = HStack(spacing: 0) {
            cell(0, 120).alignedColumn(0, width: .shared(priority: 1))
            cell(1, 160).alignedColumn(1, width: .shared(minimum: 40))
        }.alignedColumns()
        let host = Offscreen().host(row, size: CGSize(width: available, height: 20))
        withExtendedLifetime(host) { expectNoDifference(shown, [0: name, 1: detail]) }
    }

    @MainActor @Test func balancedLinesKeepTheirNumberAndTakeLessWidth() {
        let text = Text(verbatim: "Drop a folder here to add every file inside it now").font(.system(size: 13))
        let (wrapped, balanced) = (Offscreen().host(text.frame(width: 260)).fittingSize, Offscreen().host(text.balancedLines().fittedWidth(maxWidth: 260)).fittingSize)
        expectNoDifference(balanced.height, wrapped.height)
        #expect(balanced.width < 230)
    }

    @Test func layersComeApartAboutTheMiddleOfTheirView() {
        let size = CGSize(width: 100, height: 60)
        let middle = CGPoint(x: 50, y: 30)
        let placed = { (level: CGFloat, offset: DepthOffset) in LayerPlacement(offset: offset, level: level).effectValue(size: size) }
        #expect(placed(1, DepthOffset()).isIdentity)
        let translated = placed(2, DepthOffset(translation: CGSize(width: 4, height: -3)))
        #expect(middle.applying(translated) == CGPoint(x: 58, y: 24))
        let turned = placed(0, DepthOffset(roll: .degrees(90), anchor: .topLeading))
        let rotated = CGPoint(x: 10, y: 0).applying(turned)
        #expect(hypot(rotated.x, rotated.y - 10) < 1e-9)
        let (near, far) = (placed(1, DepthOffset(distance: 200)), placed(-1, DepthOffset(distance: 200)))
        #expect([near, far].allSatisfy { placement in hypot(middle.applying(placement).x - 50, middle.applying(placement).y - 30) < 1e-9 })
        #expect(CGPoint.zero.applying(near).x < 0)
        #expect(CGPoint.zero.applying(far).x > 0)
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
    ) { expectNoDifference(MeterOptions(thresholds: [.destructive: 0.95, .warning: 0.8]).threshold(reachedBy: fraction), role) }

    @Test(arguments: [(0.6, .warning), (0.8, .destructive)] as [(Double, SolvedColorScheme.Role)]) func ofTwoThresholdsAtOnePlaceTheFirstCountsUntilAHigherOneIsReached(
        fraction: Double, role: SolvedColorScheme.Role
    ) {
        var options = MeterOptions()
        options.thresholds = [(key: .warning, value: 0.6), (key: .destructive, value: 0.6), (key: .destructive, value: 0.8)]
        expectNoDifference(options.threshold(reachedBy: fraction), role)
    }

    @Test func aFinishedMarqueeStartsAgainWhenAskedAndRestsWhenThePointerLeaves() {
        func run(_ repeats: Int) -> MarqueeLaps.Run { .init(distance: 120, travelTime: .seconds(4), pause: .seconds(1), returns: false, repeats: repeats) }
        var laps = MarqueeLaps()
        expectNoDifference(laps.current(run(1)), run(1))
        laps.finish(run(1))
        laps.ask(false)
        expectNoDifference(laps.current(run(1)), nil)
        expectNoDifference(laps.current(run(2))?.duration, .seconds(10))
        laps.ask(true)
        expectNoDifference(laps.current(run(1)), run(1))
    }

    @Test(
        arguments: [
            ([25, 50], 100, 0.75, [50, 150]), ([60, 80], 100, 1, [86, 200]), ([25, 50], nil, 1, [67, 200]), ([.nan, -5, .infinity, 10], 0, 0, [0, 0, 0, 0]), ([], 100, 0, []),
            ([.greatestFiniteMagnitude, .greatestFiniteMagnitude], .greatestFiniteMagnitude, 1, [100, 200])
        ] as [([Double], Double?, Double, [CGFloat])]) func segmentsShareTheFilledPixelsOfAMeter(values: [Double], capacity: Double?, fill: Double, boundaries: [CGFloat])
    {
        let reading = MeterReading(values: values, capacity: capacity)
        expectNoDifference(reading.fill, fill)
        expectNoDifference(reading.pixelBoundaries(totalPixels: 200), boundaries)
    }
}
