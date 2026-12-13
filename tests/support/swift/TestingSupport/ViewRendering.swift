package import AppKit
package import Foundation
internal import QuartzCore
package import SwiftUI
internal import TestSupport

// --- [MODELS] --------------------------------------------------------------------------

package struct ViewRendering: Equatable, Sendable {
    package enum Renderer: Equatable, Sendable { case hostingView, imageRenderer }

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
        self.scale = scale.isFinite ? max(1, scale) : 2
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
            CATransaction.flush()
        }
        return host
    }

    @MainActor package func image(of view: some View, size: CGSize? = nil, using renderer: Renderer = .hostingView) -> NSImage {
        let size = size?.sanitizedNonNegative
        switch (renderer, size) {
        case (.hostingView, _): return image(of: host(view, size: size))
        case (.imageRenderer, let size?) where !size.isRenderable: return NSImage(size: .zero)
        case (.imageRenderer, _):
            let renderer = ImageRenderer(content: configured(view, size: size))
            renderer.scale = scale
            renderer.proposedSize = size.map(ProposedViewSize.init) ?? .unspecified
            var rendered: NSImage?
            appearance.performAsCurrentDrawingAppearance { rendered = renderer.nsImage }
            return rendered ?? NSImage(size: .zero)
        }
    }

    @MainActor package func image(of host: NSView) -> NSImage {
        let size = host.bounds.size
        let representation =
            size.isRenderable
            ? {
                let width = max(1, Int((size.width * scale).rounded(.up)))
                let height = max(1, Int((size.height * scale).rounded(.up)))
                return unsafe NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                    bytesPerRow: width * 4, bitsPerPixel: 32)
            }() : nil
        return representation.map { bitmap in
            bitmap.size = size
            host.effectiveAppearance.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: bitmap) }
            let image = NSImage(size: size)
            image.addRepresentation(bitmap.retagging(with: .sRGB) ?? bitmap)
            return image
        } ?? NSImage(size: .zero)
    }

    private func configured(_ view: some View, size: CGSize?) -> some View {
        view.environment(\.colorScheme, colorScheme).environment(\.layoutDirection, layoutDirection).environment(\.dynamicTypeSize, dynamicTypeSize).environment(\.locale, locale).environment(
            \.timeZone, timeZone
        ).environment(\.displayScale, scale).frame(width: size?.width, height: size?.height)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGSize {
    fileprivate var isRenderable: Bool { width.isFinite && height.isFinite && width > 0 && height > 0 }

    fileprivate var sanitizedNonNegative: CGSize { CGSize(width: width.isFinite ? max(0, width) : 0, height: height.isFinite ? max(0, height) : 0) }
}
