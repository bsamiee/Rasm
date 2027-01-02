internal import AppKit
internal import Containers
public import CoreGraphics
internal import Desktop
public import Effects
internal import Encoding
public import Interface
internal import MemberwiseInit
internal import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct OverlayAppearance: Sendable {
    public static let standard = Self()

    public var theme: Theme? = nil
    public var overscanPixels: CGFloat = 2
    public var zoneEditor: ZoneEditorMetrics = ZoneEditorMetrics()
    public var captureEditor: DesktopCaptureEditorMetrics = DesktopCaptureEditorMetrics()
    public var zone: @Sendable (ZonePart, ZonePreviewConfiguration) -> [LayerBody] = { part, configuration in configuration.defaultLayers(of: part) }
    public var menu: @Sendable (RadialMenuPart<Int>, RadialMenuStyle.Sectors, OverlayLighting?) -> [LayerBody] = { part, style, lighting in style.defaultLayers(of: part, lighting: lighting) }
    public var border: @Sendable (WindowSnapshot, FocusBorderConfiguration) -> [LayerBody] = { window, configuration in configuration.defaultLayers(of: window) }
    public var proxy: @Sendable (WindowFrameTransition, WindowProxyMode, WindowProxyStyle) -> WindowProxyAppearance = { travel, mode, style in style.defaultLayers(of: travel, as: mode) }

    func overscan(pixelLength: CGFloat) -> CGFloat { overscanPixels.clamped(fallback: Self.standard.overscanPixels) * pixelLength }

    @MainActor func environment(scale: CGFloat) -> EnvironmentValues {
        let workspace = NSWorkspace.shared
        let dark = NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        var environment = ResolvedAppearance(
            colorScheme: dark ? .dark : .light, contrast: workspace.accessibilityDisplayShouldIncreaseContrast ? .increased : .standard, displayScale: scale,
            reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency, differentiateWithoutColor: workspace.accessibilityDisplayShouldDifferentiateWithoutColor
        ).environmentValues
        environment.theme = theme ?? .system
        return environment
    }
}

struct OverlayOutline {
    let size: CGSize
    let radii: BezelRadii

    func part(of edge: SwiftUI.Edge, over places: ClosedRange<Double>) -> SIMD2<Float> {
        let (width, height) = (Double(size.width), Double(size.height))
        let sides: [(edge: SwiftUI.Edge, length: Double, first: Double, last: Double)] = [
            (.top, width, radii.topLeft.width, radii.topRight.width), (.trailing, height, radii.topRight.height, radii.bottomRight.height),
            (.bottom, width, radii.bottomRight.width, radii.bottomLeft.width), (.leading, height, radii.bottomLeft.height, radii.topLeft.height)
        ]
        let lengths = sides.map { side in run(to: side.length, of: side.length, side.first, side.last) }
        let whole: Double = lengths.reduce(0, +)
        let index = sides.firstIndex { side in side.edge == edge } ?? 0
        let side = sides[index]
        let turned = edge == .bottom || edge == .leading ? (side.length - places.upperBound)...(side.length - places.lowerBound) : places
        let held = turned.clamped(to: 0...side.length)
        let ends = (run(to: held.lowerBound, of: side.length, side.first, side.last), run(to: held.upperBound, of: side.length, side.first, side.last))
        let before: Double = lengths.prefix(index).reduce(0, +)
        let top = run(to: width / 2, of: width, radii.topLeft.width, radii.topRight.width)
        let start: Double = (before + ends.0 - top) / whole
        return SIMD2(Float(start - start.rounded(.down)), Float((ends.1 - ends.0) / whole))
    }

    private func run(to place: Double, of length: Double, _ first: Double, _ last: Double) -> Double {
        let turned: Double = min(place, first) + max(place - (length - last), 0)
        let straight: Double = min(max(place - first, 0), max(length - first - last, 0))
        return turned * .pi / 4 + straight
    }
}

@MainActor final class OverlayPanels<Content: View> {
    private let makePanel: () -> SurfacePanel<Content>
    private var panels: [Display: SurfacePanel<Content>] = [:]

    init(_ makePanel: @escaping () -> SurfacePanel<Content>) { self.makePanel = makePanel }

    var isPresented: Bool { panels.values.contains(where: \.isPresented) }

    @discardableResult func show(_ parts: [(display: Display, frame: CGRect)], as profile: PanelProfile? = nil, content: (CGRect) -> Content) -> [SurfacePanel<Content>] {
        let placed = parts.compactMap { display, frame in display.placement(of: frame).map { placement in (display: display, placement: placement) } }
        let retained = Set(placed.lazy.map(\.display).filter(\.configuration.isCurrentAttachment))
        panels.keys.filter { display in !retained.contains(display) }.forEach { display in panels.removeValue(forKey: display)?.dismiss(animated: false) }
        let screens = placed.isEmpty ? [] : NSScreen.screens
        return placed.compactMap { display, placement in
            let panel = panels[display] ?? makePanel()
            panel.applyProfile(profile ?? panel.profile)
            let shown = panel.place(on: display, at: .frame(placement.appKit), screens: screens) { content(placement.quartz) }
            panels[display] = shown
            return shown
        }
    }

    func dismiss(animated: Bool) { panels.values.forEach { panel in panel.dismiss(animated: animated) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfacePanel {
    @discardableResult func place(on display: Display?, at placement: PanelPlacement?, size: CGSize? = nil, screens: [NSScreen] = NSScreen.screens, content: () -> Content? = { nil }) -> Self? {
        switch (display, placement) {
        case (let display?, let placement?)
        where display.canPresent && show(at: placement, size: size, referenceScreen: screens.first { $0.displayID == display.id }, content: content) && isPresented && !display.isRetired: return self
        case (_, _):
            dismiss(animated: false)
            return nil
        }
    }
}

extension Optional where Wrapped: BinaryFloatingPoint { var finiteLength: Wrapped? { flatMap { $0.isFinite ? max(0, $0) : nil } } }

func clampedHUDMetrics<each Metric: BinaryFloatingPoint>(_ values: repeat each Metric) -> (repeat each Metric) { (repeat (each values).clamped(fallback: 0)) }

extension BezelRadii {
    var rectangle: RectangleCornerRadii { rectangle(insetBy: 0) }

    func rectangle(insetBy inset: CGFloat, scaledBy scale: CGFloat = 1) -> RectangleCornerRadii {
        let kept = { (radius: CGSize) in max(min(radius.width, radius.height) - inset, 0) * scale }
        return RectangleCornerRadii(topLeading: kept(topLeft), bottomLeading: kept(bottomLeft), bottomTrailing: kept(bottomRight), topTrailing: kept(topRight))
    }
}

extension LayerBody { var still: Self { with { layer in layer.styles = styles.map { style in style.with { style in style.line?.cyclesPerSecond = 0 } } } } }
