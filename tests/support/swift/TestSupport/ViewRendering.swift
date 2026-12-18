package import AppKit
internal import CoreGraphics
package import Foundation
package import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

package struct ViewRendering: Equatable, Sendable {
    package enum CaptureError: Error, Equatable {
        case invalidBounds(CGRect, scale: CGFloat)
        case bitmapUnavailable
        case swiftUIContentUnavailable
    }

    let scale: CGFloat
    let colorScheme: ColorScheme
    let layoutDirection: LayoutDirection
    let dynamicTypeSize: DynamicTypeSize
    let locale: Locale
    let timeZone: TimeZone

    package init(
        scale: CGFloat = 2, colorScheme: ColorScheme = .dark, layoutDirection: LayoutDirection = .leftToRight, dynamicTypeSize: DynamicTypeSize = .large, locale: Locale = .testPOSIX,
        timeZone: TimeZone = .gmt
    ) {
        self.scale = switch scale {
        case let value where !value.isFinite: 2
        case ...0: 1
        default: scale
        }
        self.colorScheme = colorScheme
        self.layoutDirection = layoutDirection
        self.dynamicTypeSize = dynamicTypeSize
        self.locale = locale
        self.timeZone = timeZone
    }

    private var appearance: NSAppearance { NSAppearance(named: colorScheme == .light ? .aqua : .darkAqua) ?? .currentDrawing() }

    @MainActor package func host(_ view: some View, size: CGSize? = nil) -> NSView {
        let size = size?.sanitizedNonNegative
        let host = NSHostingView(rootView: configured(view, size: size))
        let appearance = self.appearance
        host.appearance = appearance
        host.userInterfaceLayoutDirection = layoutDirection == .rightToLeft ? .rightToLeft : .leftToRight
        appearance.performAsCurrentDrawingAppearance {
            host.frame.size = size ?? host.fittingSize.sanitizedNonNegative
            host.layoutSubtreeIfNeeded()
        }
        return host
    }

    @MainActor package func image(of view: some View, size: CGSize? = nil) throws(CaptureError) -> NSImage {
        if let size { _ = try rasterDimensions(for: CGRect(origin: .zero, size: size)) }
        let renderer = ImageRenderer(content: configured(view, size: size))
        if let size { renderer.proposedSize = ProposedViewSize(size) }
        var result: Result<NSImage, CaptureError> = .failure(.swiftUIContentUnavailable)
        appearance.performAsCurrentDrawingAppearance {
            renderer.render(rasterizationScale: scale) { size, draw in
                result = Result(catching: { () throws(CaptureError) in try image(in: CGRect(origin: .zero, size: size), drawing: draw) })
            }
        }
        return try result.get()
    }

    @MainActor package func image(of host: NSView) throws(CaptureError) -> NSImage {
        host.layoutSubtreeIfNeeded()
        let bounds = host.bounds
        return try image(in: bounds) { context in
            host.effectiveAppearance.performAsCurrentDrawingAppearance {
                host.displayIgnoringOpacity(bounds, in: NSGraphicsContext(cgContext: context, flipped: false))
            }
        }
    }

    private func rasterDimensions(for bounds: CGRect) throws(CaptureError) -> (width: Int, height: Int, bytesPerRow: Int) {
        let bytesPerPixel = MemoryLayout<UInt32>.stride
        let size = bounds.size
        guard size.width > 0, size.height > 0,
            let width = Int(exactly: (size.width * scale).rounded(.up)), width > 0,
            let height = Int(exactly: (size.height * scale).rounded(.up)), height > 0,
            width <= Int.max / bytesPerPixel / height
        else { throw .invalidBounds(bounds, scale: scale) }
        return (width, height, width * bytesPerPixel)
    }

    private func image(in bounds: CGRect, drawing: (CGContext) -> Void) throws(CaptureError) -> NSImage {
        let (width, height, bytesPerRow) = try rasterDimensions(for: bounds)
        let scaleX = CGFloat(width) / bounds.width
        let scaleY = CGFloat(height) / bounds.height
        guard (bounds.minX * scaleX).isFinite, (bounds.minY * scaleY).isFinite, (bounds.maxX * scaleX).isFinite, (bounds.maxY * scaleY).isFinite else {
            throw .invalidBounds(bounds, scale: scale)
        }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
            let context = unsafe CGContext(
                data: nil, width: width, height: height, bitsPerComponent: UInt8.bitWidth, bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: CGBitmapInfo(alpha: .premultipliedLast)
            )
        else { throw .bitmapUnavailable }
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scaleX, y: scaleY)
        context.translateBy(x: -bounds.minX, y: -bounds.minY)
        drawing(context)
        guard let raster = context.makeImage() else { throw .bitmapUnavailable }
        let bitmap = NSBitmapImageRep(cgImage: raster)
        bitmap.size = bounds.size
        let image = NSImage(size: bounds.size)
        image.addRepresentation(bitmap)
        return image
    }

    private func configured(_ view: some View, size: CGSize?) -> some View {
        view.environment(\.colorScheme, colorScheme).environment(\.layoutDirection, layoutDirection).environment(\.dynamicTypeSize, dynamicTypeSize).environment(\.locale, locale).environment(
            \.timeZone, timeZone
        ).environment(\.displayScale, scale).frame(width: size?.width, height: size?.height)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGSize { fileprivate var sanitizedNonNegative: CGSize { CGSize(width: width.isFinite ? max(0, width) : 0, height: height.isFinite ? max(0, height) : 0) } }
