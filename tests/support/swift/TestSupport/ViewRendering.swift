package import AppKit
package import Foundation
internal import QuartzCore
package import SwiftUI
internal import Testing

// --- [MODELS] --------------------------------------------------------------------------

package struct ViewRendering: Equatable, Sendable {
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

    @MainActor package func image(of view: some View, size: CGSize? = nil) throws -> NSImage {
        let size = size?.sanitizedNonNegative
        let renderer = ImageRenderer(content: configured(view, size: size))
        renderer.scale = scale
        renderer.proposedSize = size.map(ProposedViewSize.init) ?? .unspecified
        return try #require(renderer.nsImage)
    }

    @MainActor package func image(of host: NSView) throws -> NSImage {
        let size = host.bounds.size
        let pixels = CGRect(origin: .zero, size: size).applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.convertFromBacking(pixels)))
        bitmap.size = size
        host.effectiveAppearance.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: bitmap) }
        let image = NSImage(size: size)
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
