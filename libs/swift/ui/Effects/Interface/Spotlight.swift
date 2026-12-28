public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import MemberwiseInit
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Spotlight: DrawnEffect {
    public var outline: LayerOutline
    public var dim: Color = .black.opacity(0.6)
    public var feather: EffectLength = 14
    public var rim: Color = .clear
    public var rimWidth: EffectLength = 0
    public var desaturation: CGFloat = 0
    public var softening: EffectLength = 0
    public var falloff: CGFloat = 1
    public var presence: CGFloat = 1

    public var drivers: EffectDriver { outline.drivers }
    public var authoredColors: Set<Color> { [dim, rim] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let edge = outline.edge(in: frame)
        let shown = SIMD4<Float>(1, 1, 1, presence.unitShare)
        let softening = Float(max(0, frame.points(softening))) * presence.unitShare
        let record = effect_spotlight(
            dim: frame.context.resolveLinearSRGB(dim) * shown, rim: frame.context.resolveLinearSRGB(rim) * shown, feather: Float(max(0, frame.points(feather))),
            falloff: max(.leastNormalMagnitude, falloff.nonnegative), width: Float(max(0, frame.points(rimWidth))), muting: desaturation.unitShare * presence.unitShare, softening: softening,
            source: edge.source, flow: Float(edge.flow), regions: UInt32(edge.regions.count))
        return EffectDraw(record, payload: edge.rows(), picture: edge.image.map(FieldPicture.image), reach: .square(3 * softening), spread: .zero)
    }
}
