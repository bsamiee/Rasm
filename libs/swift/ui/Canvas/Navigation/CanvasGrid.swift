internal import CoreGraphics
internal import Desktop
internal import Effects
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct CanvasGrid: View {
    @Environment(\.canvasStyle.grid) private var inherited
    @Environment(\.pixelLength) private var pixelLength

    private let viewport: CanvasViewport
    private let grid: CanvasGridPolicy?

    public init(viewport: CanvasViewport, grid: CanvasGridPolicy? = nil) {
        self.viewport = viewport
        self.grid = grid
    }

    public var body: some View {
        GeometryReader { geometry in grid(in: geometry.size).map { Color.clear.surfaceEffect($0) } }.opacity(grid?.opacity ?? inherited.opacity).clipped().allowsHitTesting(false).accessibilityHidden(
            true)
    }

    private func grid(in size: CGSize) -> Ornament? {
        let policy = grid ?? inherited
        let step = policy.worldStep(in: viewport)
        let screenStep = step * viewport.scale
        let visible = viewport.visibleWorldBounds(in: CGRect(origin: .zero, size: size), margin: max(screenStep * 2, 16))
        let minimum = max(visible.width, visible.height) / CGFloat(max(1, policy.maximumVisibleIntervals))
        let pitch = screenStep * max(1, ceil(minimum / step))
        let shown = grid ?? (inherited.showsUnits(at: viewport.scale) ? .pixelGrid : inherited)
        let isFilled = shown.pattern.strap.width == 0
        let isDrawn = size.isPositiveFinite && pitch.isFinite && pitch > 0 && !visible.isNull
        return isDrawn
            ? Ornament(
                pattern: unsafe isFilled ? shown.pattern : shown.pattern.setting(\.strap.width, to: Float(min(max(pixelLength, shown.width), pitch) / pitch)), size: .points(pitch),
                origin: UnitPoint(x: viewport.offset.x / size.width, y: viewport.offset.y / size.height), transform: CGAffineTransform(rotationAngle: viewport.rotation.radians), ground: .clear,
                active: isFilled ? policy.color : .clear, upper: policy.color, lower: policy.color, behind: 1, kinds: isFilled ? 1 : 0) : nil
    }
}
