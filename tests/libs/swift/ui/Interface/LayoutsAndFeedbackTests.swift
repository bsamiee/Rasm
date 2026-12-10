internal import AppKit
internal import Appearance
internal import CoreText
internal import CustomDump
internal import Foundation
internal import Interface
internal import SnapshotTestSupport
internal import SnapshotTesting
internal import SwiftUI
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct LayoutsAndFeedbackTests {
    @MainActor
    @Test
    func layoutThatFitsSelectsHorizontalWhenWideAndFallsBackWhenNarrow() {
        let adaptive = LayoutThatFits(
            in: .horizontal,
            HStackLayout(spacing: 8),
            VStackLayout(alignment: .leading, spacing: 4),
        ) {
            Color.clear.frame(width: 120, height: 24)
            Color.clear.frame(width: 120, height: 24)
        }

        let environment = ViewSnapshotEnvironment.deterministic
        let wideHost = environment.hostingView(for: adaptive.frame(width: 300), layout: .sizeThatFits)
        let narrowHost = environment.hostingView(for: adaptive.frame(width: 150), layout: .sizeThatFits)

        let wideFits = wideHost.fittingSize.height <= 30
        let narrowStacked = narrowHost.fittingSize.height >= 48
        #expect(wideFits)
        #expect(narrowStacked)
    }

    @MainActor
    @Test
    func alignedColumnsShareWidthsAcrossIndependentRows() {
        let grid = VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Text(verbatim: "Short")
                    .alignedColumn(0, alignment: .leading, sizing: .fit)
                Text(verbatim: "Value A")
                    .alignedColumn(1, alignment: .trailing, sizing: .flexible)
            }
            HStack(spacing: 12) {
                Text(verbatim: "Much Longer Label")
                    .alignedColumn(0, alignment: .leading, sizing: .fit)
                Text(verbatim: "B")
                    .alignedColumn(1, alignment: .trailing, sizing: .flexible)
            }
        }
        .alignedColumnGroup()

        let environment = ViewSnapshotEnvironment.deterministic
        let host = environment.hostingView(for: grid, layout: .fixed(width: 320, height: 80))
        let image = environment.renderImage(of: grid, layout: .fixed(width: 320, height: 80))

        expectNoDifference(host.bounds.size, CGSize(width: 320, height: 80))
        expectNoDifference(image.size, CGSize(width: 320, height: 80))
    }

    @MainActor
    @Test
    func alignmentGuidesResolveLiveCapHeightAndPixelSnapping() {
        let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        let capHeight = VerticalTextMetrics.capHeight(of: font)
        let capHeightValid = capHeight > 5 && capHeight < 14
        #expect(capHeightValid)

        expectNoDifference(VerticalTextMetrics.snappedToPixel(10.3, pixelLength: 0.5), 10.5)
        expectNoDifference(VerticalTextMetrics.snappedToPixel(10.2, pixelLength: 0.5), 10.0)
        expectNoDifference(VerticalTextMetrics.snappedToPixel(10.6, pixelLength: 1.0), 11.0)
        expectNoDifference(VerticalTextMetrics.snappedToPixel(7.25, pixelLength: 0), 7.25)

        let row = HStack(alignment: .firstTextMidline, spacing: 8) {
            Circle().frame(width: 14, height: 14)
            Text(verbatim: "Aligned Headline")
                .firstTextMidlineGuide(capHeight: capHeight)
                .alignmentGuideOffset(.leading, offset: 2)
                .alignmentGuideOffset(.top, offset: 1)
        }
        let image = ViewSnapshotEnvironment.deterministic.renderImage(of: row, layout: .fixed(width: 220, height: 36))
        expectNoDifference(image.size, CGSize(width: 220, height: 36))
    }

    @MainActor
    @Test
    func meterReadingAndProgressStylesComputeExactBoundariesAndRenderHeadlessly() {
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

        let palette = Palette.default
        let segments = [
            MeterSegment(id: "a", title: "Code", value: 40, tint: palette.accent),
            MeterSegment(id: "b", title: "Assets", value: 35, tint: palette.success),
        ]
        let stack = VStack(spacing: 12) {
            ProgressView(value: 0.65) {
                Text(verbatim: "Weekly")
            } currentValueLabel: {
                Text(verbatim: "65%")
            }
            .progressViewStyle(.meter(warningThreshold: 0.8))

            ProgressView(value: 0.75) {
                Text(verbatim: "Storage")
            }
            .progressViewStyle(.segmented(segments: segments, capacity: 100))

            ProgressView(value: 0.4) {
                Text(verbatim: "Sync")
            }
            .progressViewStyle(.ring())

            ProgressView(value: 0.5) {
                Text(verbatim: "Indexing")
            }
            .progressViewStyle(.inlineTask(onCancel: { @MainActor in }))
        }
        .padding(12)

        let image = ViewSnapshotEnvironment.deterministic.renderImage(of: stack, layout: .fixed(width: 300, height: 220))
        expectNoDifference(image.size, CGSize(width: 300, height: 220))
    }

    @MainActor
    @Test
    func asyncActionBadgeAndNoticeRenderAndEnforceContractsHeadlessly() {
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
        center.register(key) { triggerCount += 1 }
        #expect(center.trigger("refresh", in: namespace))
        expectNoDifference(triggerCount, 1)
        center.unregister(key)
        #expect(!center.trigger(key))

        let notice = Notice(
            "Sync paused",
            message: "Reconnect to resume updates.",
            severity: .warning,
            details: "Background token expired.",
            progress: 0.4,
            action: Notice.Action("Retry") {},
        )
        expectNoDifference(notice.progress, 0.4)

        let stack = VStack(alignment: .leading, spacing: 8) {
            AsyncActionButton("Refresh") {}
                .buttonStyle(.surface)
                .actionTriggerCenter(center)

            HStack(spacing: 6) {
                Badge("Active", tone: .success, appearance: .subtle, showsStatusDot: true)
                Badge("Warning", tone: .warning, appearance: .filled)
                Badge("Tag", tone: .accent, appearance: .outline, isSelected: true, onRemove: {})
                Badge("Glass", tone: .info, appearance: .glass)
                Badge(count: 142, maximum: 99)
            }

            NoticeBanner(notice, onDismiss: {})
        }
        .padding(12)

        let image = ViewSnapshotEnvironment.deterministic.renderImage(of: stack, layout: .fixed(width: 380, height: 260))
        expectNoDifference(image.size, CGSize(width: 380, height: 260))
    }
}
