internal import Algorithms
public import CoreGraphics
internal import Desktop
public import Interface
internal import MemberwiseInit
public import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum CanvasZoomAction: CaseIterable, Hashable, Sendable {
    case zoomIn
    case zoomOut
    case fit
    case resetRotation

    var controls: (id: Command.ID, title: LocalizedStringResource, symbol: String) {
        switch self {
        case .zoomIn: ("canvas.zoom-in", .init("Zoom In", bundle: .module), "plus.magnifyingglass")
        case .zoomOut: ("canvas.zoom-out", .init("Zoom Out", bundle: .module), "minus.magnifyingglass")
        case .fit: ("canvas.fit", .init("Zoom to Fit", bundle: .module), "arrow.up.left.and.arrow.down.right")
        case .resetRotation: ("canvas.reset-rotation", .init("Reset Rotation", bundle: .module), "arrow.counterclockwise")
        }
    }

    public func applying(
        to viewport: CanvasViewport, in bounds: CGRect? = nil, within extent: CanvasExtent = CanvasExtent(), step: CGFloat = CanvasStyle.standard.zoomStepFactor, anchor: CGPoint? = nil
    ) -> CanvasViewport {
        let bounds = bounds ?? viewport.bounds
        let defaultAnchor = CGPoint(x: bounds.midX, y: bounds.midY)
        let resolvedAnchor = anchor.flatMap { point in point.isFinite ? point : nil } ?? defaultAnchor
        let factor = step.isFinite && step > 1 ? step : 1
        let target =
            switch self {
            case .zoomIn: viewport.transformed(anchoredAt: resolvedAnchor, by: factor)
            case .zoomOut: viewport.transformed(anchoredAt: resolvedAnchor, by: 1 / factor)
            case .fit: extent.content.flatMap { viewport.fitted(to: $0, in: bounds, policy: extent.fit) } ?? viewport
            case .resetRotation: viewport.transformed(to: viewport.scale, anchoredAt: resolvedAnchor, rotation: .zero)
            }
        return target.constrained(to: extent.region, in: bounds)
    }

    func target(from viewport: CanvasViewport, in bounds: CGRect? = nil, within extent: CanvasExtent, step: CGFloat, navigation: CanvasNavigation, anchor: CGPoint? = nil) -> CanvasViewport? {
        let enabled = navigation.contains(self == .resetRotation ? .rotate : .magnify) && (self != .fit || extent.content != nil)
        let next = enabled ? applying(to: viewport, in: bounds, within: extent, step: step, anchor: anchor) : viewport
        return next == viewport ? nil : next
    }
}

@MemberwiseInit(.public) public struct CanvasZoomShortcuts: Sendable {
    public var window: [CanvasZoomAction: KeyboardShortcut] = [.zoomIn: KeyboardShortcut("="), .zoomOut: KeyboardShortcut("-"), .fit: KeyboardShortcut("0")]
    public var focused: [CanvasZoomAction: [KeyboardShortcut]] = [
        .zoomIn: [KeyboardShortcut("=", modifiers: []), KeyboardShortcut("+", modifiers: .shift), KeyboardShortcut("+", modifiers: [])], .zoomOut: [KeyboardShortcut("-", modifiers: [])],
        .fit: [KeyboardShortcut("0", modifiers: [])], .resetRotation: [KeyboardShortcut("r", modifiers: .shift)]
    ]

    func action(for key: KeyEquivalent, _ modifiers: EventModifiers) -> CanvasZoomAction? {
        func matching(_ flags: EventModifiers) -> CanvasZoomAction? {
            CanvasZoomAction.allCases.first { action in focused[action]?.contains { shortcut in shortcut.key == key && shortcut.modifiers == flags } == true }
        }
        let held = modifiers.intersection([.shift, .option, .control, .command])
        return matching(modifiers) ?? (held == modifiers ? nil : matching(held))
    }
}

public struct CanvasZoomControls: View {
    @Environment(\.canvasStyle) private var canvasStyle
    @Environment(\.theme.spacing.sm) private var spacing
    @Environment(\.canvasExtent) private var inheritedExtent
    @Environment(\.canvasNavigation) private var navigation

    @Binding private var viewport: CanvasViewport

    private let bounds: CGRect?
    private let requestedExtent: CanvasExtent?
    private let surface: SurfaceStyle.Tier?
    private let outline: AnyShape

    public init(viewport: Binding<CanvasViewport>, in bounds: CGRect? = nil, within extent: CanvasExtent? = nil, surface: SurfaceStyle.Tier? = .control, outline: some Shape = Capsule()) {
        _viewport = viewport
        self.bounds = bounds
        requestedExtent = extent
        self.surface = surface
        self.outline = AnyShape(outline)
    }

    private var extent: CanvasExtent { requestedExtent ?? inheritedExtent }
    private var destination: CanvasViewport { viewport.requested ?? viewport }

    public var body: some View {
        let level = Text(Double(viewport.scale), format: canvasStyle.zoomFormat).monospacedDigit()
        let label = Text("Zoom Level", bundle: .module)
        let presets = Array(canvasStyle.zoomPresets.lazy.filter(viewport.scaleRange.contains).uniqued())
        GlassEffectContainer(spacing: spacing) {
            ControlGroup {
                button(.zoomOut).labelStyle(.iconOnly)

                if navigation.contains(.magnify), extent.content != nil || !presets.isEmpty {
                    Menu {
                        if extent.content != nil { button(.fit) }
                        ForEach(presets, id: \.self) { scale in
                            Toggle(
                                isOn: Binding(
                                    get: { destination.scale == scale },
                                    set: { selected in
                                        let area = bounds ?? viewport.bounds
                                        let center = CGPoint(x: area.midX, y: area.midY)
                                        let target = destination.transformed(to: scale, anchoredAt: center).constrained(to: extent.region, in: area)
                                        $viewport.commit(selected ? viewport.flying(to: target) : viewport)
                                    })
                            ) { Text(Double(scale), format: canvasStyle.zoomFormat) }
                        }
                    } label: {
                        level
                    }.accessibilityLabel(label).accessibilityValue(level)
                } else {
                    level.accessibilityLabel(label).accessibilityValue(level)
                }

                button(.zoomIn).labelStyle(.iconOnly)

                if destination.rotation != .zero { button(.resetRotation).labelStyle(.iconOnly) }
            }.surface(surface, in: outline)
        }
    }

    private func button(_ action: CanvasZoomAction) -> some View {
        let controls = action.controls
        func target() -> CanvasViewport? { action.target(from: destination, in: bounds, within: extent, step: canvasStyle.zoomStepFactor, navigation: navigation) }
        return Button(controls.title, systemImage: controls.symbol) { $viewport.commit(target().map(viewport.flying(to:)) ?? viewport) }.disabled(target() == nil)
    }
}
