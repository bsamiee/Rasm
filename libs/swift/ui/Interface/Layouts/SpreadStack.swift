internal import MemberwiseInit
internal import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@Animatable @MemberwiseInit(.public) public struct LayerSpread: Equatable, Sendable {
    public var distance: CGFloat = 0
    public var pitch: Angle = .zero
    public var yaw: Angle = .zero
    public var eyeDistance: CGFloat = 1_000
}

public struct SpreadStack<Layers: View>: View {
    private let spread: LayerSpread
    private let alignment: Alignment
    private let layers: Layers

    public init(_ spread: LayerSpread, alignment: Alignment = .center, @ContentBuilder layers: () -> Layers) { (self.spread, self.alignment, self.layers) = (spread, alignment, layers()) }

    public var body: some View {
        Group(subviews: layers) { parts in
            ZStack(alignment: alignment) {
                ForEach(parts.enumerated(), id: \.element.id) { index, part in part.modifier(LayerPlacement(spread: spread, level: CGFloat(index) - CGFloat(parts.count - 1) / 2)) }
            }
        }
    }
}

nonisolated struct LayerPlacement: GeometryEffect {
    var spread: LayerSpread
    let level: CGFloat

    var animatableData: LayerSpread.AnimatableData {
        get { spread.animatableData }
        set { spread.animatableData = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        var lens = CATransform3DIdentity
        lens.m34 = -1 / spread.eyeDistance
        let turned = CATransform3DRotate(CATransform3DRotate(lens, spread.pitch.radians, 1, 0, 0), spread.yaw.radians, 0, 1, 0)
        let placed = CATransform3DTranslate(turned, -size.width / 2, -size.height / 2, level * spread.distance)
        let projection = ProjectionTransform(CATransform3DConcat(placed, CATransform3DMakeTranslation(size.width / 2, size.height / 2, 0)))
        let coefficients: [9 of CGFloat] = [projection.m11, projection.m12, projection.m13, projection.m21, projection.m22, projection.m23, projection.m31, projection.m32, projection.m33]
        let (x, y, origin) = (size.width * projection.m13, size.height * projection.m23, projection.m33)
        let corners: [4 of CGFloat] = [origin, origin + x, origin + y, origin + x + y]
        let visible = spread.eyeDistance > 0 && corners.indices.allSatisfy { corners[$0].positiveFinite != nil }
        return visible && coefficients.indices.allSatisfy { coefficients[$0].isFinite } ? projection : ProjectionTransform()
    }
}
