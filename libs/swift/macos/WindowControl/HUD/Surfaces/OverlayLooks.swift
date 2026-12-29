internal import AppKit
internal import Containers
internal import CoreGraphics
internal import Desktop
public import Effects
internal import Interface
internal import MemberwiseInit
internal import Rendering
internal import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct OverlayLooks: Sendable {
    public static let standard = Self()

    public var zone: @Sendable (ZonePart, ZonePreviewConfiguration) -> [LayerBody] = { part, configuration in configuration.standardLook(of: part) }
    public var menu: @Sendable (RadialMenuPart, RadialMenuConfiguration) -> [LayerBody] = { part, configuration in configuration.standardLook(of: part) }
    public var border: @Sendable (WindowSnapshot, FocusBorderConfiguration) -> [LayerBody] = { window, configuration in configuration.standardLook(of: window) }
    public var proxy: @Sendable (WindowTravel, WindowProxyMode, WindowProxyStyle) -> WindowProxyLook = { travel, mode, style in style.standardLook(of: travel, as: mode) }
}

@MemberwiseInit(.public) public struct OverlayLighting: Codable, Equatable, Sendable {
    public var angleDegrees: Float = 45
    public var ambient: Float? = nil
}

struct OverlayOutline {
    let size: CGSize
    let radii: BezelRadii

    private func run(to place: Double, of length: Double, _ first: Double, _ last: Double) -> Double {
        let turned: Double = min(place, first) + max(place - (length - last), 0)
        let straight: Double = min(max(place - first, 0), max(length - first - last, 0))
        return turned * .pi / 4 + straight
    }

    func part(of edge: SwiftUI.Edge, over places: ClosedRange<Double>) -> SIMD2<Float> {
        let (width, height) = (Double(size.width), Double(size.height))
        let sides: [(edge: SwiftUI.Edge, length: Double, first: Double, last: Double)] = [
            (.top, width, radii.topLeading, radii.topTrailing), (.trailing, height, radii.topTrailing, radii.bottomTrailing), (.bottom, width, radii.bottomTrailing, radii.bottomLeading),
            (.leading, height, radii.bottomLeading, radii.topLeading)
        ]
        let lengths = sides.map { side in run(to: side.length, of: side.length, side.first, side.last) }
        let whole: Double = lengths.reduce(0) { total, length in total + length }
        let index = sides.firstIndex { side in side.edge == edge } ?? 0
        let side = sides[index]
        let turned = edge == .bottom || edge == .leading ? (side.length - places.upperBound)...(side.length - places.lowerBound) : places
        let held = turned.clamped(to: 0...side.length)
        let ends = (run(to: held.lowerBound, of: side.length, side.first, side.last), run(to: held.upperBound, of: side.length, side.first, side.last))
        let before: Double = lengths.prefix(index).reduce(0) { total, length in total + length }
        let top = run(to: width / 2, of: width, radii.topLeading, radii.topTrailing)
        let start: Double = (before + ends.0 - top) / whole
        return SIMD2(Float(start - start.rounded(.down)), Float((ends.1 - ends.0) / whole))
    }
}

@MainActor final class OverlayPanels<Content: View> {
    private let makePanel: () -> SurfacePanel<Content>
    private var panels: [Display.ID: SurfacePanel<Content>] = [:]

    init(_ makePanel: @escaping () -> SurfacePanel<Content>) { self.makePanel = makePanel }

    var isPresented: Bool { panels.values.contains(where: \.isPresented) }

    @discardableResult func show(_ parts: [(Display.ID, CGRect)], as profile: PanelProfile? = nil, content: (CGRect) -> Content) -> [SurfacePanel<Content>] {
        let visible = Set(parts.map(\.0))
        panels.filter { id, _ in !visible.contains(id) }.values.forEach { panel in panel.dismiss(animated: false) }
        return parts.map { id, frame in
            let panel = panels[id] ?? makePanel()
            panels[id] = panel
            profile.flatMap { profile in panel.profile == profile ? nil : profile }.map(panel.applyProfile)
            let screen = NSScreen.screens.first { screen in screen.cgDirectDisplayID == id.rawValue }
            let bounds = frame.pixelAligned(scale: screen?.backingScaleFactor ?? 1)
            let view = content(bounds)
            panel.show(at: .frame(bounds.applying(.quartzToAppKit)), referenceScreen: screen) { view }
            return panel
        }
    }

    func dismiss(animated: Bool) { panels.values.forEach { panel in panel.dismiss(animated: animated) } }
}

extension OverlayLighting {
    var angle: Angle { .degrees(Double(angleDegrees.isFinite ? angleDegrees : Self().angleDegrees)) }

    func shade(or standard: Float) -> Float { ambient.flatMap { level in level.isFinite ? min(max(level, 0), 1) : nil } ?? standard }

    func glass(thickness: Float, strength: Float) -> LayerSurface? {
        let toward = SIMD3(Float(0.6 * cos(angle.radians)), Float(0.6 * sin(angle.radians)), 0.8)
        let lamp = LayerLamp(placement: .distant(toward: toward, radius: .radians(0.28)), intensity: 2.4 * strength)
        return thickness > 0
            ? LayerSurface(
                profile: LayerProfile(rise: .points(Double(thickness)), width: .share(0.125), cornerShare: 1), material: .glass(roughness: 0.24, dispersion: 0),
                backing: LayerBacking(thickness: .points(Double(thickness))), lighting: LayerLighting(lamps: [lamp], room: LayerRoom(intensity: 0.36 * strength))) : nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NUMBERS]

func clampedHUDMetric<Metric: FloatingPoint>(_ value: Metric, minimum: Metric = 0) -> Metric { value.isFinite ? max(minimum, value) : minimum }

func clampedHUDMetrics<each Metric: FloatingPoint>(_ values: repeat each Metric) -> (repeat each Metric) { (repeat clampedHUDMetric(each values)) }

extension BezelRadii {
    var rectangle: RectangleCornerRadii { rectangle(insetBy: 0) }

    func rectangle(insetBy inset: CGFloat, scaledBy scale: CGFloat = 1) -> RectangleCornerRadii {
        let kept = { (radius: Double) in max(CGFloat(radius) - inset, 0) * scale }
        return RectangleCornerRadii(topLeading: kept(topLeading), bottomLeading: kept(bottomLeading), bottomTrailing: kept(bottomTrailing), topTrailing: kept(topTrailing))
    }
}

// --- [STYLES]

extension LayerBody { var still: Self { with { layer in layer.styles = styles.map { style in style.with { style in style.line?.cyclesPerSecond = 0 } } } } }
