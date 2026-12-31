public import CoreGraphics
internal import Desktop
internal import Interface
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

    func isAvailable(in navigation: CanvasNavigation) -> Bool {
        switch self {
        case .zoomIn, .zoomOut, .fit: navigation.contains(.magnify)
        case .resetRotation: navigation.contains(.rotate)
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
}

@MemberwiseInit(.public) public struct CanvasZoomShortcuts: Sendable {
    public var window: [CanvasZoomAction: KeyboardShortcut] = [.zoomIn: KeyboardShortcut("="), .zoomOut: KeyboardShortcut("-"), .fit: KeyboardShortcut("0")]
    public var focused: [CanvasZoomAction: [KeyboardShortcut]] = [
        .zoomIn: [KeyboardShortcut("=", modifiers: []), KeyboardShortcut("+", modifiers: .shift), KeyboardShortcut("+", modifiers: [])], .zoomOut: [KeyboardShortcut("-", modifiers: [])],
        .fit: [KeyboardShortcut("0", modifiers: [])], .resetRotation: [KeyboardShortcut("r", modifiers: .shift)]
    ]

    func action(for key: KeyEquivalent, _ modifiers: EventModifiers) -> CanvasZoomAction? {
        let held = modifiers.intersection([.shift, .option, .control, .command])
        return CanvasZoomAction.allCases.first { action in focused[action]?.contains { shortcut in shortcut.key == key && [modifiers, held].contains(shortcut.modifiers) } == true }
    }
}
