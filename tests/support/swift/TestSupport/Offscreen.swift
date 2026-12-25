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

public final class OffscreenWindow: NSWindow {
    public init(size: CGSize, style: StyleMask = [.titled, .closable, .resizable, .fullSizeContentView]) {
        super.init(contentRect: OffscreenWindow.parked(CGRect(origin: .zero, size: size)), styleMask: style, backing: .buffered, defer: false)
        alphaValue = 0
        ignoresMouseEvents = true
        isExcludedFromWindowsMenu = true
        isReleasedWhenClosed = false
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenNone]
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }
    public override func constrainFrameRect(_ frameRect: NSRect, to _: NSScreen?) -> NSRect { frameRect }
    public override func setFrame(_ frameRect: NSRect, display flag: Bool) { super.setFrame(Self.parked(frameRect), display: flag) }

    private static func parked(_ frame: CGRect) -> CGRect { CGRect(origin: CGPoint(x: -frame.width - 100_000, y: -frame.height - 100_000), size: frame.size) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Offscreen {
    private var appearance: NSAppearance? { NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua) }

    @MainActor public func host(_ view: some View, size: CGSize? = nil) -> NSView {
        let host = NSHostingView(rootView: configured(view, size: size))
        host.appearance = appearance
        host.userInterfaceLayoutDirection = layoutDirection == .rightToLeft ? .rightToLeft : .leftToRight
        host.effectiveAppearance.performAsCurrentDrawingAppearance {
            host.frame.size = size ?? host.fittingSize
            host.layoutSubtreeIfNeeded()
        }
        return host
    }

    @MainActor public func raster(of view: some View, size: CGSize? = nil) throws -> Raster<SIMD4<UInt8>> {
        let renderer = ImageRenderer(content: configured(view, size: size))
        renderer.scale = scale
        var image: CGImage?
        appearance?.performAsCurrentDrawingAppearance { image = renderer.cgImage }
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

    @MainActor public func withWindow<Output, Failure: Error>(
        _ view: some View, size: CGSize, style: NSWindow.StyleMask = [.titled, .closable, .resizable, .fullSizeContentView], _ body: @MainActor (OffscreenWindow) async throws(Failure) -> Output
    ) async throws(Failure) -> Output {
        let window = OffscreenWindow(size: size, style: style)
        defer { window.close() }
        let host = NSHostingView(rootView: configured(view, size: nil))
        host.sceneBridgingOptions = [.title, .toolbars]
        host.userInterfaceLayoutDirection = layoutDirection == .rightToLeft ? .rightToLeft : .leftToRight
        window.appearance = appearance
        window.contentView = host
        window.orderBack(nil)
        window.layoutIfNeeded()
        await Task.yield()
        return try await body(window)
    }

    @MainActor public func raster(of window: OffscreenWindow) throws -> Raster<SIMD4<UInt8>> { try raster(of: #require(unsafe window.contentView?.superview, "A closed window has no frame to draw")) }

    private func configured(_ view: some View, size: CGSize?) -> some View {
        view.environment(\.colorScheme, colorScheme).environment(\.layoutDirection, layoutDirection).environment(\.dynamicTypeSize, dynamicTypeSize).environment(\.locale, locale).environment(
            \.timeZone, timeZone
        ).environment(\.displayScale, scale).frame(width: size?.width, height: size?.height)
    }
}
