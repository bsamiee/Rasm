internal import AppKit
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

    @Test(arguments: [(10.3, 0.5, 10.5), (10.2, 0.5, 10), (10.6, 1, 11), (7.25, 0, 7.25)] as [(CGFloat, CGFloat, CGFloat)]) func lengthsRoundToTheNearestDevicePixel(
        length: CGFloat, pixel: CGFloat, expected: CGFloat
    ) { expectNoDifference(length.rounded(toPixel: pixel), expected) }

    // --- [FEEDBACK]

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
