internal import AppKit
internal import Containers
internal import CoreGraphics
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
    public var zoneEditor: ZoneEditorMetrics = ZoneEditorMetrics()
    public var captureEditor: DesktopCaptureEditorMetrics = DesktopCaptureEditorMetrics()
    public var zone: @Sendable (ZonePart, ZonePreviewConfiguration) -> [LayerBody] = { part, configuration in configuration.defaultLayers(of: part) }
    public var menu: @Sendable (RadialMenuPart, RadialMenuConfiguration) -> [LayerBody] = { part, configuration in configuration.defaultLayers(of: part) }
    public var border: @Sendable (WindowSnapshot, FocusBorderConfiguration) -> [LayerBody] = { window, configuration in configuration.defaultLayers(of: window) }
    public var proxy: @Sendable (WindowTravel, WindowProxyMode, WindowProxyStyle) -> WindowProxyAppearance = { travel, mode, style in style.defaultLayers(of: travel, as: mode) }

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

@DefaultedCodable @MemberwiseInit(.public) public struct OverlayLighting: Equatable, Sendable {
    public var angleDegrees: Float = 45
    public var ambient: Float? = nil
    public var surface: LayerSurface? = nil
}

extension OverlayLighting {
    var angle: Angle { .degrees(Double(angleDegrees.isFinite ? angleDegrees : Self().angleDegrees)) }

    func shade(or standard: Float) -> Float { (ambient ?? standard).clamped(to: 0...1, fallback: standard) }

    func glass(thickness: Float, strength: Float) -> LayerSurface? {
        let toward = SIMD3(Float(0.6 * cos(angle.radians)), Float(0.6 * sin(angle.radians)), 0.8)
        let lamp = LayerLamp(placement: .distant(toward: toward, radius: .radians(0.28)), intensity: LayerLamp.key.intensity * strength)
        return thickness > 0
            ? surface
                ?? LayerSurface(
                    profile: LayerProfile(rise: .points(Double(thickness)), width: .share(0.125), cornerShare: 1), material: .glass(roughness: 0.24, dispersion: 0),
                    backing: LayerBacking(thickness: .points(Double(thickness))), lighting: LayerLighting(lamps: [lamp], room: LayerRoom(intensity: LayerRoom().intensity * strength))) : nil
    }
}

struct OverlayOutline {
    let size: CGSize
    let radii: BezelRadii

    func part(of edge: SwiftUI.Edge, over places: ClosedRange<Double>) -> SIMD2<Float> {
        let (width, height) = (Double(size.width), Double(size.height))
        let sides: [(edge: SwiftUI.Edge, length: Double, first: Double, last: Double)] = [
            (.top, width, radii.topLeading, radii.topTrailing), (.trailing, height, radii.topTrailing, radii.bottomTrailing), (.bottom, width, radii.bottomTrailing, radii.bottomLeading),
            (.leading, height, radii.bottomLeading, radii.topLeading)
        ]
        let lengths = sides.map { side in run(to: side.length, of: side.length, side.first, side.last) }
        let whole: Double = lengths.reduce(0, +)
        let index = sides.firstIndex { side in side.edge == edge } ?? 0
        let side = sides[index]
        let turned = edge == .bottom || edge == .leading ? (side.length - places.upperBound)...(side.length - places.lowerBound) : places
        let held = turned.clamped(to: 0...side.length)
        let ends = (run(to: held.lowerBound, of: side.length, side.first, side.last), run(to: held.upperBound, of: side.length, side.first, side.last))
        let before: Double = lengths.prefix(index).reduce(0, +)
        let top = run(to: width / 2, of: width, radii.topLeading, radii.topTrailing)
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
            let view = content(placement.quartz)
            let screen = screens.first { screen in screen.displayID == display.id }
            let shown = !display.isRetired && panel.show(at: .frame(placement.appKit), referenceScreen: screen) { view } && panel.isPresented && !display.isRetired
            panels[display] = shown ? panel : nil
            (shown ? nil : panel)?.dismiss(animated: false)
            return panels[display]
        }
    }

    func dismiss(animated: Bool) { panels.values.forEach { panel in panel.dismiss(animated: animated) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func clampedHUDMetrics<each Metric: BinaryFloatingPoint>(_ values: repeat each Metric) -> (repeat each Metric) { (repeat (each values).clamped(fallback: 0)) }

extension Display {
    var isRetired: Bool { configuration.hasAttachment && !configuration.isCurrentAttachment }
    var canPresent: Bool { configuration.isUsable && !isRetired }
    var drawingScale: CGFloat {
        let scale = backingScaleFactor ?? CGFloat(configuration.scale)
        return scale.isFinite && scale > 0 ? scale : 1
    }

    func placement(of frame: CGRect) -> (appKit: CGRect, quartz: CGRect)? {
        (canPresent && frame.isFiniteNonEmpty ? quartzToAppKit : nil).flatMap { transform in
            let aligned = frame.applying(transform).pixelAligned(scale: drawingScale)
            return aligned.isFiniteNonEmpty ? (aligned, aligned.applying(transform.inverted())) : nil
        }
    }
}

extension BezelRadii {
    var rectangle: RectangleCornerRadii { rectangle(insetBy: 0) }

    func rectangle(insetBy inset: CGFloat, scaledBy scale: CGFloat = 1) -> RectangleCornerRadii {
        let kept = { (radius: Double) in max(CGFloat(radius) - inset, 0) * scale }
        return RectangleCornerRadii(topLeading: kept(topLeading), bottomLeading: kept(bottomLeading), bottomTrailing: kept(bottomTrailing), topTrailing: kept(topTrailing))
    }
}

extension LayerBody { var still: Self { with { layer in layer.styles = styles.map { style in style.with { style in style.line?.cyclesPerSecond = 0 } } } } }
