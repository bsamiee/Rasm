public import AppKit
public import Fixtures
internal import MemberwiseInit
public import SwiftUI
internal import Testing

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Offscreen: Sendable {
    public var scale: CGFloat = 2
    public var colorScheme: ColorScheme = .dark
    public var layoutDirection: LayoutDirection = .leftToRight
    public var dynamicTypeSize: DynamicTypeSize = .large
    public var locale: Locale = .testPOSIX
    public var timeZone: TimeZone = .gmt
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Offscreen {
    private var appearance: NSAppearance { get throws { try #require(NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)) } }

    @MainActor public func host(_ view: some View, size: CGSize? = nil) throws -> NSView {
        let host = NSHostingView(rootView: configured(view, size: size))
        let appearance = try appearance
        (host.appearance, host.userInterfaceLayoutDirection) = (appearance, layoutDirection == .rightToLeft ? .rightToLeft : .leftToRight)
        appearance.performAsCurrentDrawingAppearance {
            host.frame.size = size ?? host.fittingSize
            host.layoutSubtreeIfNeeded()
        }
        return host
    }

    @MainActor public func raster(of view: some View, size: CGSize? = nil) throws -> Raster<SIMD4<UInt8>> {
        let renderer = ImageRenderer(content: configured(view, size: size))
        renderer.scale = scale
        var image: CGImage?
        try appearance.performAsCurrentDrawingAppearance { image = renderer.cgImage }
        return try Raster(#require(image, "SwiftUI drew nothing"))
    }

    @MainActor public func raster(of host: NSView) throws -> Raster<SIMD4<UInt8>> {
        host.layoutSubtreeIfNeeded()
        let bounds = host.bounds
        let image = try CGImage.drawn(width: Int((bounds.width * scale).rounded(.up)), height: Int((bounds.height * scale).rounded(.up))) { context in
            context.scaleBy(x: CGFloat(context.width) / bounds.width, y: CGFloat(context.height) / bounds.height)
            context.translateBy(x: -bounds.minX, y: -bounds.minY)
            host.effectiveAppearance.performAsCurrentDrawingAppearance { host.displayIgnoringOpacity(bounds, in: NSGraphicsContext(cgContext: context, flipped: false)) }
        }
        return try Raster(image)
    }

    private func configured(_ view: some View, size: CGSize?) -> some View {
        view.environment(\.colorScheme, colorScheme).environment(\.layoutDirection, layoutDirection).environment(\.dynamicTypeSize, dynamicTypeSize).environment(\.locale, locale).environment(
            \.timeZone, timeZone
        ).environment(\.displayScale, scale).frame(width: size?.width, height: size?.height)
    }
}
