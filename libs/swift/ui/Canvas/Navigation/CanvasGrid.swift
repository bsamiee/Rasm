internal import CoreGraphics
internal import Desktop
internal import Effects
internal import MemberwiseInit
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct CanvasGrid: View {
    @Init(.ignore) @Environment(\.canvasStyle.grid) private var inherited
    @Init(.ignore) @Environment(\.pixelLength) private var pixelLength

    @Init(.ignore) @State private var measured: CGSize?
    @Init(.public) private let viewport: CanvasViewport
    @Init(.public) private let grid: CanvasGridPolicy?

    public var body: some View {
        let size = viewport.viewportSize.isPositiveFinite ? viewport.viewportSize : measured ?? .zero
        let needsSize = !viewport.viewportSize.isPositiveFinite
        Color.clear.overlay { grid(in: size).map { Color.clear.surfaceEffect($0) } }.onGeometryChange(for: CGSize?.self, of: { needsSize ? $0.size : nil }) { measured = $0 }.opacity(
            grid?.opacity ?? inherited.opacity
        ).clipped().allowsHitTesting(false).accessibilityHidden(true)
    }

    private func grid(in size: CGSize) -> Ornament? {
        let policy = grid ?? inherited
        let step = policy.worldStep(in: viewport)
        let screenStep = step * viewport.scale
        let visible = viewport.visibleWorldBounds(in: CGRect(origin: .zero, size: size))
        let minimum = max(visible.width, visible.height) / CGFloat(max(1, policy.maximumVisibleIntervals))
        let pitch = screenStep * max(1, ceil(minimum / step))
        let shown = grid ?? (inherited.showsUnits(at: viewport.scale) && inherited.pattern == CanvasGridPolicy.standard.pattern ? .pixelGrid : inherited)
        let isFilled = shown.pattern.strap.width == 0
        let isDrawn = size.isPositiveFinite && pitch.isFinite && pitch > 0 && !visible.isNull
        return isDrawn
            ? Ornament(
                pattern: unsafe isFilled ? shown.pattern : shown.pattern.setting(\.strap.width, to: Float(min(max(pixelLength, shown.width), pitch) / pitch)), size: .points(pitch),
                origin: UnitPoint(x: viewport.offset.x / size.width, y: viewport.offset.y / size.height), transform: CGAffineTransform(rotationAngle: viewport.rotation.radians), ground: .clear,
                active: isFilled ? policy.color : .clear, upper: policy.color, lower: policy.color, behind: 1, kinds: isFilled ? 1 : 0) : nil
    }
}
