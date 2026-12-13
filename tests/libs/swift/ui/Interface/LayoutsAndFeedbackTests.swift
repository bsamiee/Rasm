internal import AppKit
internal import CoreText
internal import CustomDump
internal import Foundation
internal import SwiftUI
internal import Testing
internal import TestingSupport

@testable internal import Interface

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite struct LayoutsAndFeedbackTests {
    @MainActor @Test func layoutThatFitsSelectsHorizontalWhenWideAndFallsBackWhenNarrow() {
        let adaptive = LayoutThatFits(in: .horizontal, HStackLayout(spacing: 8), VStackLayout(alignment: .leading, spacing: 4)) {
            Color.clear.frame(width: 120, height: 24)
            Color.clear.frame(width: 120, height: 24)
        }

        let renderer = ViewRendering()
        let wideHost = renderer.host(adaptive.frame(width: 300))
        let narrowHost = renderer.host(adaptive.frame(width: 150))

        #expect(wideHost.fittingSize.height == 24)
        #expect(narrowHost.fittingSize.height == 52)
    }

    @MainActor @Test func alignedColumnsShareWidthsAcrossIndependentRows() throws {
        var starts: [CGFloat: CGFloat] = [:]
        let grid = VStack(alignment: .leading, spacing: 6) {
            ForEach([CGFloat(32), 80], id: \.self) { width in
                HStack(spacing: 12) {
                    Color.clear.frame(width: width, height: 16).alignedColumn(0)
                    Color.clear.frame(width: 20, height: 16).onGeometryChange(for: CGFloat.self) { geometry in
                        geometry.frame(in: .named("grid")).minX
                    } action: { position in
                        starts[width] = position
                    }.alignedColumn(1, sizing: .flexible)
                }
            }
        }.alignedColumnGroup().coordinateSpace(.named("grid"))

        let host = ViewRendering().host(grid, size: CGSize(width: 320, height: 80))
        try withExtendedLifetime(host) {
            #expect(try #require(starts[32]) == 92)
            #expect(try #require(starts[80]) == 92)
        }
    }

    @Test func verticalTextMetricsUseTheFontCapHeightAndSnapToDisplayPixels() {
        let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        let capHeight = VerticalTextMetrics.capHeight(of: font)
        #expect(capHeight == CTFontGetCapHeight(font))

        expectNoDifference(VerticalTextMetrics.snappedToPixel(10.3, pixelLength: 0.5), 10.5)
        expectNoDifference(VerticalTextMetrics.snappedToPixel(10.2, pixelLength: 0.5), 10.0)
        expectNoDifference(VerticalTextMetrics.snappedToPixel(10.6, pixelLength: 1.0), 11.0)
        expectNoDifference(VerticalTextMetrics.snappedToPixel(7.25, pixelLength: 0), 7.25)
    }

    @Test func meterReadingKeepsSegmentBoundariesAndClampsToCapacity() {
        let under = MeterReading(values: [25, 50], capacity: 100)
        expectNoDifference(under.total, 75)
        #expect(!under.isOverCapacity)
        expectNoDifference(under.fill, 0.75)
        expectNoDifference(under.pixelBoundaries(totalPixels: 200), [50, 150])

        let over = MeterReading(values: [60, 80], capacity: 100)
        #expect(over.isOverCapacity)
        expectNoDifference(over.fill, 1.0)

        let sanitized = MeterReading(values: [.nan, -5, .infinity, 10], capacity: 0)
        expectNoDifference(sanitized.values, [0, 0, 0, 10])
        expectNoDifference(sanitized.fill, 0)
        expectNoDifference(sanitized.pixelBoundaries(totalPixels: 100), [0, 0, 0, 0])
    }

    @MainActor @Test func actionProgressAndTriggersReflectChangesAndRegistrationLifetime() {
        let progress = ActionProgress(fractionCompleted: 1.5, statusMessage: "Uploading")
        expectNoDifference(progress.fractionCompleted, 1.0)
        progress.update(fraction: .nan, message: nil)
        expectNoDifference(progress.fractionCompleted, nil)
        progress.update(fraction: -0.2, message: "Starting")
        expectNoDifference(progress.fractionCompleted, 0.0)
        progress.reset()
        expectNoDifference(progress.fractionCompleted, nil)
        expectNoDifference(progress.statusMessage, nil)

        let center = ActionTriggerCenter()
        let namespace = Namespace().wrappedValue
        let key = ActionTriggerID("refresh", in: namespace)
        var triggerCount = 0
        #expect(!center.trigger(key))
        center.register(key) {
            triggerCount += 1
            return true
        }
        #expect(center.trigger("refresh", in: namespace))
        expectNoDifference(triggerCount, 1)
        center.unregister(key)
        #expect(!center.trigger(key))
    }
}
