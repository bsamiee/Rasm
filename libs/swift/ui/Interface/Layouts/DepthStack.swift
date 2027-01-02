internal import MemberwiseInit
internal import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@Animatable @MemberwiseInit(.public) public struct DepthOffset: Equatable, Sendable {
    public var translation: CGSize = .zero
    public var distance: CGFloat = 0
    public var pitch: Angle = .zero
    public var yaw: Angle = .zero
    public var roll: Angle = .zero
    public var anchor: UnitPoint = .center
    public var anchorZ: CGFloat = 0
    public var eyeDistance: CGFloat = 1_000
}

public struct DepthStack<Layers: View>: View {
    private let offset: DepthOffset
    private let alignment: Alignment
    private let layers: Layers
    @Environment(\.layoutDirection) private var direction

    public init(_ offset: DepthOffset, alignment: Alignment = .center, @ContentBuilder layers: () -> Layers) { (self.offset, self.alignment, self.layers) = (offset, alignment, layers()) }

    public var body: some View {
        Group(subviews: layers) { parts in
            ZStack(alignment: alignment) {
                ForEach(parts.enumerated(), id: \.element.id) { index, part in part.modifier(LayerPlacement(offset: offset, level: CGFloat(index) - CGFloat(parts.count - 1) / 2, direction: direction))
                }
            }
        }
    }
}

nonisolated struct LayerPlacement: GeometryEffect {
    var offset: DepthOffset
    let level: CGFloat
    var direction: LayoutDirection = .leftToRight

    var animatableData: DepthOffset.AnimatableData {
        get { offset.animatableData }
        set { offset.animatableData = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        var lens = CATransform3DIdentity
        lens.m34 = -1 / offset.eyeDistance
        let mirrored = direction == .rightToLeft
        let xAnchor = size.width * (mirrored ? 1 - offset.anchor.x : offset.anchor.x)
        let yAnchor = size.height * offset.anchor.y
        let horizontal = mirrored ? -offset.translation.width : offset.translation.width
        let tilt = CATransform3DRotate(lens, offset.pitch.radians, 1, 0, 0)
        let pan = CATransform3DRotate(tilt, offset.yaw.radians, 0, 1, 0)
        let turned = CATransform3DRotate(pan, offset.roll.radians, 0, 0, 1)
        let placed = CATransform3DTranslate(turned, level * horizontal - xAnchor, level * offset.translation.height - yAnchor, level * offset.distance - offset.anchorZ)
        let projection = ProjectionTransform(CATransform3DConcat(placed, CATransform3DMakeTranslation(xAnchor, yAnchor, offset.anchorZ)))
        let coefficients: [9 of CGFloat] = [projection.m11, projection.m12, projection.m13, projection.m21, projection.m22, projection.m23, projection.m31, projection.m32, projection.m33]
        let (x, y, origin) = (size.width * projection.m13, size.height * projection.m23, projection.m33)
        let corners: [4 of CGFloat] = [origin, origin + x, origin + y, origin + x + y]
        let visible = offset.eyeDistance > 0 && corners.indices.allSatisfy { corners[$0].positiveFinite != nil }
        return visible && coefficients.indices.allSatisfy { coefficients[$0].isFinite } ? projection : ProjectionTransform()
    }
}
