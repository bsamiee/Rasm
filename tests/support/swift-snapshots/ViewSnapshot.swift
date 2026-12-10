public import AppKit
public import Foundation
@unsafe @preconcurrency public import SnapshotTesting
public import SwiftUI

internal import QuartzCore
internal import TestSupport

// --- [TYPES] -----------------------------------------------------------------------------

public enum ViewSnapshotRenderer: Equatable, Sendable {
    case hostingView
    case imageRenderer
}

// --- [MODELS] ----------------------------------------------------------------------------

public struct ViewSnapshotEnvironment: Equatable, Sendable {
    // --- [CONSTANTS]

    public static let deterministic = Self()

    // --- [PROPERTIES]

    public var scale: CGFloat
    public var colorScheme: ColorScheme
    public var locale: Locale
    public var timeZone: TimeZone
    public var renderer: ViewSnapshotRenderer

    public init(
        scale: CGFloat = 2.0,
        colorScheme: ColorScheme = .dark,
        locale: Locale? = nil,
        timeZone: TimeZone? = nil,
        renderer: ViewSnapshotRenderer = .hostingView,
    ) {
        self.scale = scale
        self.colorScheme = colorScheme
        self.locale = locale ?? .testPOSIX
        self.timeZone = timeZone ?? .testGMT
        self.renderer = renderer
    }

    // --- [DERIVED]

    var appearanceName: NSAppearance.Name {
        switch colorScheme {
            case .light: .aqua
            case .dark: .darkAqua
            @unknown default: .darkAqua
        }
    }
}

// --- [OPERATIONS] ------------------------------------------------------------------------

public enum ViewSnapshot: Sendable {
    // --- [RENDERING]

    @MainActor
    public static func makeHostingView<V: View>(
        for view: V,
        layout: SwiftUISnapshotLayout = .sizeThatFits,
        environment: ViewSnapshotEnvironment = .deterministic,
    ) -> NSView {
        makeHostingView(for: view, fixedSize: fixedSize(for: layout), environment: environment)
    }

    @MainActor
    public static func renderImage<V: View>(
        of view: V,
        layout: SwiftUISnapshotLayout = .sizeThatFits,
        environment: ViewSnapshotEnvironment = .deterministic,
    ) -> NSImage {
        renderImage(of: view, fixedSize: fixedSize(for: layout), environment: environment)
    }

    @MainActor
    fileprivate static func makeHostingView<V: View>(
        for view: V,
        fixedSize: CGSize?,
        environment: ViewSnapshotEnvironment,
    ) -> NSView {
        let configured = configuredView(view, fixedSize: fixedSize, environment: environment)
        let hostingView = NSHostingView(rootView: configured)
        hostingView.appearance = NSAppearance(named: environment.appearanceName)
        hostingView.frame = CGRect(origin: .zero, size: fixedSize ?? hostingView.fittingSize)
        hostingView.layoutSubtreeIfNeeded()
        CATransaction.flush()
        return hostingView
    }

    @MainActor
    fileprivate static func renderImage<V: View>(
        of view: V,
        fixedSize: CGSize?,
        environment: ViewSnapshotEnvironment,
    ) -> NSImage {
        switch environment.renderer {
            case .hostingView:
                let hostingView = makeHostingView(for: view, fixedSize: fixedSize, environment: environment)
                return rasterize(hostingView, appearance: hostingView.appearance, scale: environment.scale)
            case .imageRenderer:
                let renderer = ImageRenderer(content: configuredView(view, fixedSize: fixedSize, environment: environment))
                renderer.scale = max(1, environment.scale)
                renderer.proposedSize = fixedSize.map { size in ProposedViewSize(width: size.width, height: size.height) } ?? .unspecified
                return renderer.nsImage ?? NSImage(size: .zero)
        }
    }

    @ViewBuilder
    private static func configuredView<V: View>(
        _ view: V,
        fixedSize: CGSize?,
        environment: ViewSnapshotEnvironment,
    ) -> some View {
        let base =
            view
            .environment(\.colorScheme, environment.colorScheme)
            .environment(\.locale, environment.locale)
            .environment(\.timeZone, environment.timeZone)
            .environment(\.displayScale, max(1, environment.scale))
        if let fixedSize {
            base.frame(width: fixedSize.width, height: fixedSize.height)
        } else {
            base
        }
    }

    @MainActor
    private static func rasterize(_ view: NSView, appearance: NSAppearance?, scale: CGFloat) -> NSImage {
        let size = view.bounds.size
        guard size.width > 0, size.height > 0 else {
            return NSImage(size: .zero)
        }
        let resolvedScale = max(1, scale)
        let pixelWidth = max(1, Int((size.width * resolvedScale).rounded(.up)))
        let pixelHeight = max(1, Int((size.height * resolvedScale).rounded(.up)))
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
        if let appearance {
            appearance.performAsCurrentDrawingAppearance {
                view.cacheDisplay(in: view.bounds, to: bitmap)
            }
        } else {
            view.cacheDisplay(in: view.bounds, to: bitmap)
        }
        let image = NSImage(size: size)
        image.addRepresentation(bitmap)
        return image
    }

    // --- [HIERARCHY]

    @MainActor
    public static func subtreeDescription(of view: NSView) -> String {
        view.layoutSubtreeIfNeeded()
        CATransaction.flush()
        let raw = unsafe view.perform(Selector(("_subtreeDescription")))?.takeUnretainedValue() as? String ?? ""
        return scrubPointers(raw)
    }

    @MainActor
    public static func subtreeDescription<V: View>(
        of view: V,
        layout: SwiftUISnapshotLayout = .sizeThatFits,
        environment: ViewSnapshotEnvironment = .deterministic,
    ) -> String {
        subtreeDescription(of: makeHostingView(for: view, layout: layout, environment: environment))
    }

    @MainActor
    fileprivate static func subtreeDescription<V: View>(
        of view: V,
        fixedSize: CGSize?,
        environment: ViewSnapshotEnvironment,
    ) -> String {
        subtreeDescription(of: makeHostingView(for: view, fixedSize: fixedSize, environment: environment))
    }

    public static func scrubPointers(_ description: String) -> String {
        description
            .replacing(/0x[0-9a-fA-F]+/, with: "0x<ptr>")
            .replacing(/\$SwiftEmergencyPlaceholderClassName[0-9a-fA-F]+/, with: "$SwiftEmergencyPlaceholderClassName<ptr>")
    }

    // --- [LAYOUT]

    fileprivate static func fixedSize(for layout: SwiftUISnapshotLayout) -> CGSize? {
        switch layout {
            case .sizeThatFits: nil
            case .fixed(let width, let height): CGSize(width: width, height: height)
        }
    }
}

extension Snapshotting where Value: SwiftUI.View, Format == NSImage {
    public static var image: Snapshotting {
        .image()
    }

    public static func image(
        precision: Float = 1,
        perceptualPrecision: Float = 1,
        layout: SwiftUISnapshotLayout = .sizeThatFits,
        environment: ViewSnapshotEnvironment = .deterministic,
    ) -> Snapshotting {
        let fixedSize = ViewSnapshot.fixedSize(for: layout)
        return SimplySnapshotting.image(
            precision: precision,
            perceptualPrecision: perceptualPrecision,
        )
        .pullback { view in
            onMainActor(view) { mainView in
                ViewSnapshot.renderImage(of: mainView, fixedSize: fixedSize, environment: environment)
            }
        }
    }
}

extension Snapshotting where Value: SwiftUI.View, Format == String {
    public static var recursiveDescription: Snapshotting {
        .recursiveDescription()
    }

    public static func recursiveDescription(
        layout: SwiftUISnapshotLayout = .sizeThatFits,
        environment: ViewSnapshotEnvironment = .deterministic,
    ) -> Snapshotting {
        let fixedSize = ViewSnapshot.fixedSize(for: layout)
        return SimplySnapshotting.lines.pullback { view in
            onMainActor(view) { mainView in
                ViewSnapshot.subtreeDescription(of: mainView, fixedSize: fixedSize, environment: environment)
            }
        }
    }
}

extension Snapshotting where Value == NSView, Format == String {
    public static var scrubbedRecursiveDescription: Snapshotting {
        SimplySnapshotting.lines.pullback { view in
            onMainActor(view) { mainView in
                ViewSnapshot.subtreeDescription(of: mainView)
            }
        }
    }
}

private func onMainActor<Value, Output: Sendable>(
    _ value: Value,
    _ work: @MainActor @Sendable (Value) -> Output,
) -> Output {
    nonisolated(unsafe) let isolated = value
    if Thread.isMainThread {
        return MainActor.assumeIsolated {
            unsafe work(isolated)
        }
    }
    return DispatchQueue.main.sync {
        MainActor.assumeIsolated {
            unsafe work(isolated)
        }
    }
}
