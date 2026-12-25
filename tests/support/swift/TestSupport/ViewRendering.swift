package import AppKit
internal import CoreGraphics
package import Fixtures
package import Foundation
package import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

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
        self.scale =
            switch scale {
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
        let proposal = try size.map { size throws(CaptureError) in
            let bounds = CGRect(origin: .zero, size: size)
            return (size: ProposedViewSize(size), dimensions: try rasterDimensions(for: bounds))
        }
        let renderer = ImageRenderer(content: configured(view, size: size))
        renderer.proposedSize = proposal?.size ?? .unspecified
        var result: Result<NSImage, CaptureError> = .failure(.swiftUIContentUnavailable)
        appearance.performAsCurrentDrawingAppearance {
            renderer.render(rasterizationScale: scale) { renderedSize, draw in
                let bounds = CGRect(origin: .zero, size: renderedSize)
                result = Result { () throws(CaptureError) in
                    let dimensions =
                        switch proposal {
                        case let value? where size == renderedSize: value.dimensions
                        default: try rasterDimensions(for: bounds)
                        }
                    return try image(in: bounds, dimensions: dimensions, drawing: draw)
                }
            }
        }
        return try result.get()
    }

    @MainActor package func image(of host: NSView) throws(CaptureError) -> NSImage {
        host.layoutSubtreeIfNeeded()
        let bounds = host.bounds
        return try image(in: bounds, dimensions: rasterDimensions(for: bounds)) { context in
            host.effectiveAppearance.performAsCurrentDrawingAppearance { host.displayIgnoringOpacity(bounds, in: NSGraphicsContext(cgContext: context, flipped: false)) }
        }
    }

    private func rasterDimensions(for bounds: CGRect) throws(CaptureError) -> (width: Int, height: Int, bytesPerRow: Int) {
        let bytesPerPixel = MemoryLayout<UInt32>.stride
        let size = bounds.size
        let width = Int(exactly: (size.width * scale).rounded(.up))
        let height = Int(exactly: (size.height * scale).rounded(.up))
        return switch (width, height) {
        case (let columns?, let rows?) where columns > 0 && rows > 0 && columns <= Int.max / bytesPerPixel / rows: (columns, rows, columns * bytesPerPixel)
        default: throw .invalidBounds(bounds, scale: scale)
        }
    }

    private func image(in bounds: CGRect, dimensions: (width: Int, height: Int, bytesPerRow: Int), drawing: (CGContext) -> Void) throws(CaptureError) -> NSImage {
        let (width, height, bytesPerRow) = dimensions
        let scaleX = CGFloat(width) / bounds.width
        let scaleY = CGFloat(height) / bounds.height
        let finiteEdges = (bounds.minX * scaleX).isFinite && (bounds.minY * scaleY).isFinite && (bounds.maxX * scaleX).isFinite && (bounds.maxY * scaleY).isFinite
        let context =
            switch (finiteEdges, CGColorSpace(name: CGColorSpace.sRGB)) {
            case (true, let colorSpace?):
                switch unsafe CGContext(
                    data: nil, width: width, height: height, bitsPerComponent: UInt8.bitWidth, bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: CGBitmapInfo(alpha: .premultipliedLast))
                {
                case let bitmap?: bitmap
                case nil: throw .bitmapUnavailable
                }
            case (true, nil): throw .bitmapUnavailable
            case (false, _): throw .invalidBounds(bounds, scale: scale)
            }
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scaleX, y: scaleY)
        context.translateBy(x: -bounds.minX, y: -bounds.minY)
        drawing(context)
        switch context.makeImage() {
        case let raster?:
            let bitmap = NSBitmapImageRep(cgImage: raster)
            bitmap.size = bounds.size
            let image = NSImage(size: bounds.size)
            image.addRepresentation(bitmap)
            return image
        case nil: throw .bitmapUnavailable
        }
    }

    private func configured(_ view: some View, size: CGSize?) -> some View {
        view.environment(\.colorScheme, colorScheme).environment(\.layoutDirection, layoutDirection).environment(\.dynamicTypeSize, dynamicTypeSize).environment(\.locale, locale).environment(
            \.timeZone, timeZone
        ).environment(\.displayScale, scale).frame(width: size?.width, height: size?.height)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGSize { fileprivate var sanitizedNonNegative: CGSize { CGSize(width: width.isFinite ? max(0, width) : 0, height: height.isFinite ? max(0, height) : 0) } }
