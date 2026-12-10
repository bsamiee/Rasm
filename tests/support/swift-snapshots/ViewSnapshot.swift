package import AppKit
package import Foundation
package import SnapshotTesting
package import SwiftUI

internal import QuartzCore
internal import TestSupport

// --- [TYPES] -----------------------------------------------------------------------------

@objc private protocol SubtreeDescribing {
    @objc(_subtreeDescription)
    optional func subtreeDescription() -> String?
}

// --- [CONSTANTS] -------------------------------------------------------------------------

private let defaultSnapshotScale: CGFloat = 2.0

// --- [MODELS] ----------------------------------------------------------------------------

package struct ViewSnapshotEnvironment: Equatable, Sendable {
    // --- [TYPES]

    package enum Renderer: Equatable, Sendable {
        case hostingView
        case imageRenderer
    }

    // --- [PROPERTIES]

    package var scale: CGFloat {
        didSet { scale = scale.normalizedSnapshotScale }
    }
    package var colorScheme: ColorScheme
    package var layoutDirection: LayoutDirection
    package var dynamicTypeSize: DynamicTypeSize
    package var locale: Locale
    package var timeZone: TimeZone
    package var renderer: Renderer

    package init(
        scale: CGFloat = defaultSnapshotScale,
        colorScheme: ColorScheme = .dark,
        layoutDirection: LayoutDirection = .leftToRight,
        dynamicTypeSize: DynamicTypeSize = .large,
        locale: Locale = .testPOSIX,
        timeZone: TimeZone = .testGMT,
        renderer: Renderer = .hostingView,
    ) {
        self.scale = scale.normalizedSnapshotScale
        self.colorScheme = colorScheme
        self.layoutDirection = layoutDirection
        self.dynamicTypeSize = dynamicTypeSize
        self.locale = locale
        self.timeZone = timeZone
        self.renderer = renderer
    }

    // --- [PRESETS]

    package static let deterministic = Self()

    // --- [DERIVED]

    private var appearance: NSAppearance {
        let name: NSAppearance.Name =
            switch colorScheme {
                case .light: .aqua
                case .dark: .darkAqua
                @unknown default: .darkAqua
            }
        return NSAppearance(named: name) ?? .currentDrawing()
    }

    private var userInterfaceLayoutDirection: NSUserInterfaceLayoutDirection {
        switch layoutDirection {
            case .leftToRight: .leftToRight
            case .rightToLeft: .rightToLeft
            @unknown default: .leftToRight
        }
    }

    // --- [RENDERING]

    @MainActor
    package func hostingView<V: View>(
        for view: V,
        layout: SwiftUISnapshotLayout = .sizeThatFits,
    ) -> NSView {
        hostingView(for: view, fixedSize: layout.fixedSize)
    }

    @MainActor
    package func renderImage<V: View>(
        of view: V,
        layout: SwiftUISnapshotLayout = .sizeThatFits,
    ) -> NSImage {
        renderImage(of: view, fixedSize: layout.fixedSize)
    }

    @MainActor
    package func subtreeDescription<V: View>(
        of view: V,
        layout: SwiftUISnapshotLayout = .sizeThatFits,
    ) -> String {
        hostingView(for: view, fixedSize: layout.fixedSize).scrubbedSubtreeDescription()
    }

    @MainActor
    fileprivate func hostingView<V: View>(for view: V, fixedSize: CGSize?) -> NSView {
        let hostingView = NSHostingView(rootView: configured(view, fixedSize: fixedSize))
        let appearance: NSAppearance = self.appearance
        hostingView.appearance = appearance
        hostingView.userInterfaceLayoutDirection = userInterfaceLayoutDirection
        appearance.performAsCurrentDrawingAppearance {
            let size: CGSize = (fixedSize ?? hostingView.fittingSize).sanitizedNonNegative
            hostingView.frame = CGRect(origin: .zero, size: size)
            hostingView.layoutSubtreeIfNeeded()
            CATransaction.flush()
        }
        return hostingView
    }

    @MainActor
    fileprivate func renderImage<V: View>(of view: V, fixedSize: CGSize?) -> NSImage {
        switch renderer {
            case .hostingView:
                return hostingView(for: view, fixedSize: fixedSize).rasterizedImage(scale: scale)
            case .imageRenderer:
                guard fixedSize?.isRenderable ?? true else {
                    return NSImage(size: .zero)
                }
                let renderer = ImageRenderer(content: configured(view, fixedSize: fixedSize))
                renderer.scale = scale
                renderer.proposedSize = fixedSize.map(ProposedViewSize.init) ?? .unspecified
                var rendered: NSImage?
                appearance.performAsCurrentDrawingAppearance {
                    rendered = renderer.nsImage
                }
                return rendered ?? NSImage(size: .zero)
        }
    }

    private func configured<V: View>(_ view: V, fixedSize: CGSize?) -> some View {
        view
            .environment(\.colorScheme, colorScheme)
            .environment(\.layoutDirection, layoutDirection)
            .environment(\.dynamicTypeSize, dynamicTypeSize)
            .environment(\.locale, locale)
            .environment(\.timeZone, timeZone)
            .environment(\.displayScale, scale)
            .frame(width: fixedSize?.width, height: fixedSize?.height)
    }
}

// --- [OPERATIONS] ------------------------------------------------------------------------

extension NSView {
    @MainActor
    package func rasterizedImage(scale: CGFloat = defaultSnapshotScale) -> NSImage {
        let size: CGSize = bounds.size
        guard size.isRenderable else {
            return NSImage(size: .zero)
        }
        let resolvedScale: CGFloat = scale.normalizedSnapshotScale
        let pixelWidth: Int = max(1, Int((size.width * resolvedScale).rounded(.up)))
        let pixelHeight: Int = max(1, Int((size.height * resolvedScale).rounded(.up)))
        guard
            let bitmap = unsafe NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixelWidth,
                pixelsHigh: pixelHeight,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: pixelWidth * 4,
                bitsPerPixel: 32,
            )
        else {
            return NSImage(size: .zero)
        }
        bitmap.size = size
        effectiveAppearance.performAsCurrentDrawingAppearance {
            cacheDisplay(in: bounds, to: bitmap)
        }
        let image = NSImage(size: size)
        image.addRepresentation(bitmap.retagging(with: .sRGB) ?? bitmap)
        return image
    }

    @MainActor
    package func scrubbedSubtreeDescription() -> String {
        layoutSubtreeIfNeeded()
        CATransaction.flush()
        return ((self as AnyObject).subtreeDescription?() ?? "")
            .replacing(/\b0x[0-9a-fA-F]+\b/, with: "0x<ptr>")
            .replacing(
                /\$SwiftEmergencyPlaceholderClassName[0-9a-fA-F]+/,
                with: "$SwiftEmergencyPlaceholderClassName<ptr>",
            )
    }
}

extension Snapshotting where Value: SwiftUI.View, Format == NSImage {
    package static var image: Snapshotting {
        .image()
    }

    package static func image(
        precision: Float = 1,
        perceptualPrecision: Float = 1,
        layout: SwiftUISnapshotLayout = .sizeThatFits,
        environment: ViewSnapshotEnvironment = .deterministic,
    ) -> Snapshotting {
        let fixedSize: CGSize? = layout.fixedSize
        return SimplySnapshotting.image(
            precision: precision,
            perceptualPrecision: perceptualPrecision,
        )
        .asyncPullback { view in
            onMainActor(view) { mainView in
                environment.renderImage(of: mainView, fixedSize: fixedSize)
            }
        }
    }
}

extension Snapshotting where Value: SwiftUI.View, Format == String {
    package static var recursiveDescription: Snapshotting {
        .recursiveDescription()
    }

    package static func recursiveDescription(
        layout: SwiftUISnapshotLayout = .sizeThatFits,
        environment: ViewSnapshotEnvironment = .deterministic,
    ) -> Snapshotting {
        let fixedSize: CGSize? = layout.fixedSize
        return SimplySnapshotting.lines.asyncPullback { view in
            onMainActor(view) { mainView in
                environment.hostingView(for: mainView, fixedSize: fixedSize).scrubbedSubtreeDescription()
            }
        }
    }
}

extension Snapshotting where Value == NSView, Format == String {
    package static var scrubbedRecursiveDescription: Snapshotting {
        SimplySnapshotting.lines.asyncPullback { view in
            onMainActor(view) { mainView in
                mainView.scrubbedSubtreeDescription()
            }
        }
    }
}

extension SwiftUISnapshotLayout {
    fileprivate var fixedSize: CGSize? {
        switch self {
            case .sizeThatFits: nil
            case .fixed(let width, let height): CGSize(width: width, height: height).sanitizedNonNegative
        }
    }
}

extension CGFloat {
    fileprivate var normalizedSnapshotScale: Self {
        isFinite ? Swift.max(1, self) : defaultSnapshotScale
    }
}

extension CGSize {
    fileprivate var isRenderable: Bool {
        width.isFinite && height.isFinite && width > 0 && height > 0
    }

    fileprivate var sanitizedNonNegative: CGSize {
        CGSize(
            width: width.isFinite ? max(0, width) : 0,
            height: height.isFinite ? max(0, height) : 0,
        )
    }
}

private func onMainActor<Value, Output>(
    _ value: Value,
    _ work: @escaping @MainActor (Value) -> Output,
) -> Async<Output> {
    nonisolated(unsafe) let isolatedValue = value
    return Async { callback in
        nonisolated(unsafe) let finish = callback
        if Thread.isMainThread {
            MainActor.assumeIsolated { unsafe finish(work(isolatedValue)) }
            return
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                unsafe finish(work(isolatedValue))
            }
        }
    }
}
