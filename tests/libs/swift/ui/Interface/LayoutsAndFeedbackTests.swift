internal import AppKit
internal import CoreGraphics
internal import CoreText
internal import CustomDump
internal import Foundation
internal import QuartzCore
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private final class AppearanceSampleView: NSView {
    override var isFlipped: Bool { true }

    override func draw(_: NSRect) {
        let bounds = self.bounds
        NSColor.textColor.setFill()
        NSBezierPath.fill(CGRect(origin: bounds.origin, size: CGSize(width: bounds.width / 2, height: bounds.height / 2)))
    }
}

private struct AppearanceSample: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let appKitScheme = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua])
        HStack(spacing: 0) {
            Rectangle().fill(appKitScheme == .darkAqua ? .white : .black)
            Rectangle().fill(colorScheme == .dark ? .white : .black)
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct LayoutsAndFeedbackTests {

    // --- [LAYOUT]

    @MainActor @Test(arguments: [(CGFloat(248), CGFloat(24)), (247, 52)]) func layoutThatFitsChangesOrientationAtItsMinimumWidth(width: CGFloat, height: CGFloat) {
        let adaptive = LayoutThatFits(in: .horizontal, HStackLayout(spacing: 8), VStackLayout(alignment: .leading, spacing: 4)) {
            Color.clear.frame(width: 120, height: 24)
            Color.clear.frame(width: 120, height: 24)
        }

        let host = ViewRendering().host(adaptive.frame(width: width))
        expectNoDifference(host.bounds.size, CGSize(width: width, height: height))
    }

    @MainActor @Test func alignedColumnsShareWidthsAcrossIndependentRows() {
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
        withExtendedLifetime(host) { expectNoDifference(starts, [32: 92, 80: 92]) }
    }

    @Test func verticalTextMetricsUseTheFontCapHeightAndSnapToDisplayPixels() {
        let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        let capHeight = VerticalTextMetrics.capHeight(of: font)
        expectNoDifference(capHeight, CTFontGetCapHeight(font))

        expectNoDifference(VerticalTextMetrics.snappedToPixel(10.3, pixelLength: 0.5), 10.5)
        expectNoDifference(VerticalTextMetrics.snappedToPixel(10.2, pixelLength: 0.5), 10.0)
        expectNoDifference(VerticalTextMetrics.snappedToPixel(10.6, pixelLength: 1.0), 11.0)
        expectNoDifference(VerticalTextMetrics.snappedToPixel(7.25, pixelLength: 0), 7.25)
    }

    // --- [CAPTURE]

    @MainActor @Test(arguments: [ColorScheme.light, .dark]) func appKitCapturePreservesFlippedBoundsAppearanceAndTransparency(scheme: ColorScheme) throws {
        let size = CGSize(width: 17.25, height: 11.5)
        let host = AppearanceSampleView(frame: CGRect(x: 2, y: 5, width: 40, height: 20))
        host.bounds = CGRect(origin: CGPoint(x: 7, y: 3), size: size)
        host.appearance = try #require(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
        let child = NSView(frame: CGRect(x: host.bounds.midX, y: host.bounds.midY, width: size.width / 2, height: size.height / 2))
        child.wantsLayer = true
        child.layer?.backgroundColor = NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 0.5).cgColor
        host.addSubview(child)

        let previousContext = NSGraphicsContext.current
        let image = try ViewRendering(scale: 1.5).image(of: host)
        #expect(NSGraphicsContext.current === previousContext)
        let raster = unsafe image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let bitmap = NSBitmapImageRep(cgImage: try #require(raster))
        expectNoDifference(image.size, host.bounds.size)
        expectNoDifference(bitmap.pixelsWide, 26)
        expectNoDifference(bitmap.pixelsHigh, 18)

        let textPixel = try #require(bitmap.colorAt(x: 6, y: 4)?.usingColorSpace(.sRGB))
        let clearPixel = try #require(bitmap.colorAt(x: 6, y: 13))
        let childPixel = try #require(bitmap.colorAt(x: 19, y: 13)?.usingColorSpace(.sRGB))
        expectNoDifference(textPixel.alphaComponent, 1)
        expectNoDifference(textPixel.redComponent > 0.5, scheme == .dark)
        expectNoDifference(clearPixel.alphaComponent, 0)
        #expect(childPixel.blueComponent > childPixel.greenComponent + childPixel.redComponent)
        #expect(abs(childPixel.alphaComponent - 0.5) <= 1 / CGFloat(UInt8.max))
    }

    @MainActor @Test(arguments: [(CGFloat(0.5), 9, 6), (1.5, 26, 18), (3, 52, 35)], [ColorScheme.light, .dark]) func swiftUICaptureScopesAppKitAndSwiftUIAppearance(
        resolution: (scale: CGFloat, width: Int, height: Int), scheme: ColorScheme
    ) throws {
        let size = CGSize(width: 17.25, height: 11.5)
        let rendering = ViewRendering(scale: resolution.scale, colorScheme: scheme)
        let ambient = try #require(NSAppearance(named: scheme == .dark ? .aqua : .darkAqua))
        var capture: Result<NSImage, any Error>?
        ambient.performAsCurrentDrawingAppearance {
            capture = Result { try rendering.image(of: AppearanceSample(), size: size) }
            expectNoDifference(NSAppearance.currentDrawing().name, ambient.name)
        }

        let image = try #require(capture).get()
        let raster = unsafe image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let bitmap = NSBitmapImageRep(cgImage: try #require(raster))
        expectNoDifference(image.size, size)
        expectNoDifference(bitmap.pixelsWide, resolution.width)
        expectNoDifference(bitmap.pixelsHigh, resolution.height)

        let centerY = bitmap.pixelsHigh / 2
        let appKitPixel = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 4, y: centerY)?.usingColorSpace(.sRGB))
        let swiftUIPixel = try #require(bitmap.colorAt(x: bitmap.pixelsWide * 3 / 4, y: centerY)?.usingColorSpace(.sRGB))
        expectNoDifference(appKitPixel.alphaComponent, 1)
        expectNoDifference(swiftUIPixel.alphaComponent, 1)
        expectNoDifference(appKitPixel.redComponent > 0.5, scheme == .dark)
        expectNoDifference(swiftUIPixel.redComponent > 0.5, scheme == .dark)
    }

    @MainActor @Test func swiftUICaptureKeepsTheIntrinsicPointSize() throws {
        let size = CGSize(width: 13.25, height: 7.5)
        let image = try ViewRendering(scale: 0.75).image(of: Color.blue.frame(width: size.width, height: size.height))
        let representation = unsafe image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let raster = try #require(representation)
        expectNoDifference(image.size, size)
        expectNoDifference(raster.width, 10)
        expectNoDifference(raster.height, 6)
    }

    @MainActor @Test(arguments: [CGSize(width: 0, height: 12), CGSize(width: 1 << 32, height: 1 << 31)]) func captureRejectsUnrepresentableBounds(size: CGSize) {
        let renderer = ViewRendering(scale: 1)
        let bounds = CGRect(origin: .zero, size: size)
        let error = ViewRendering.CaptureError.invalidBounds(bounds, scale: 1)
        #expect(throws: error) { try renderer.image(of: Color.blue, size: size) }
        #expect(throws: error) { try renderer.image(of: NSView(frame: bounds)) }
    }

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
