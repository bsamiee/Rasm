internal import CoreGraphics
internal import Desktop
internal import Effects
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct CanvasGrid: View {
    @Init(.ignore) @Environment(\.canvasStyle.grid) private var inherited
    @Init(.ignore) @Environment(\.pixelLength) private var pixelLength

    @Init(.public) private let viewport: CanvasViewport
    @Init(.public) private let grid: CanvasGridPolicy?

    public var body: some View {
        Color.clear.overlay { GeometryReader { proxy in grid(in: viewport.viewportSize.isPositiveFinite ? viewport.viewportSize : proxy.size).map { Color.clear.surfaceEffect($0) } } }.opacity(
            grid?.opacity ?? inherited.opacity
        ).clipped().allowsHitTesting(false).accessibilityHidden(true)
    }

    private func grid(in size: CGSize) -> Ornament? {
        let policy = grid ?? inherited
        let rotation = CGAffineTransform(rotationAngle: viewport.rotation.radians)
        let visible = CGRect(origin: .zero, size: size).applying(rotation)
        let span = max(visible.width, visible.height)
        let step = policy.worldStep(in: viewport) * viewport.scale
        let minimum = span / CGFloat(max(1, policy.maximumVisibleIntervals))
        let pitch = step * max(1, ceil(minimum / step))
        let showsPixels = grid == nil && policy.showsUnits(at: viewport.scale) && policy.pattern == Ornament.Pattern.dots
        let shown: CanvasGridPolicy = showsPixels ? .pixelGrid : policy
        let width = min(max(pixelLength, shown.width), pitch)
        let (side, place): (CGFloat, CGPoint)
        switch shown.pattern {
        case _ where !size.isPositiveFinite || !pitch.isFinite || pitch <= 0: return nil
        case .grid, .dots:
            side = min(pitch, span + width + 2 * pixelLength)
            let inverse = rotation.inverted()
            let center = CGPoint(x: size.width / 2, y: size.height / 2).applying(inverse)
            let offset = viewport.offset.applying(inverse)
            func nearest(_ value: CGFloat, to middle: CGFloat) -> CGFloat {
                let delta = (value.remainder(dividingBy: pitch) - middle).remainder(dividingBy: pitch)
                return middle + min(side / 2, max(-side / 2, delta))
            }
            place = CGPoint(x: nearest(offset.x, to: center.x), y: nearest(offset.y, to: center.y)).applying(rotation)
        default: (side, place) = (pitch, viewport.offset)
        }
        let origin = UnitPoint(x: place.x / size.width, y: place.y / size.height)
        var drawing = Ornament(pattern: shown.pattern, size: .points(side), origin: origin, transform: rotation, ground: .clear, active: .clear, upper: policy.color, lower: policy.color, behind: 1)
        switch shown.pattern.strapWidth {
        case 0: (drawing.active, drawing.kinds) = (policy.color, 1)
        default: drawing.pattern.strapWidth = Float(width / side)
        }
        return drawing
    }
}
