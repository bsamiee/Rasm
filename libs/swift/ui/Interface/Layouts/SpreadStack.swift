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

nonisolated struct LayerPlacement: GeometryEffect {
    var spread: LayerSpread
    let level: CGFloat

    var animatableData: LayerSpread.AnimatableData {
        get { spread.animatableData }
        set { spread.animatableData = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        var lens = CATransform3DIdentity
        lens.m34 = -1 / max(spread.eyeDistance, 1)
        let turned = CATransform3DRotate(CATransform3DRotate(lens, spread.pitch.radians, 1, 0, 0), spread.yaw.radians, 0, 1, 0)
        let placed = CATransform3DTranslate(turned, -size.width / 2, -size.height / 2, level * spread.distance)
        return ProjectionTransform(CATransform3DConcat(placed, CATransform3DMakeTranslation(size.width / 2, size.height / 2, 0)))
    }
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
