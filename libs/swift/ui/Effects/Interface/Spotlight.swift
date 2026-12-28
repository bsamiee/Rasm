public import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Foundation
internal import MemberwiseInit
internal import Rendering
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Spotlight: DrawnEffect {
    public var outline: LayerOutline
    public var dim: EffectColor = .black.opacity(0.6)
    public var feather: EffectLength = 14
    public var rim: EffectColor = .clear
    public var rimWidth: EffectLength = 0
    public var desaturation: CGFloat = 0
    public var softening: EffectLength = 0
    public var falloff: CGFloat = 1
    public var presence: CGFloat = 1

    public var drivers: EffectDriver { outline.drivers }
    public var authoredColors: [EffectColor] { [dim, rim] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let edge = outline.edge(in: frame)
        let presence = min(max(Float(presence), 0), 1)
        let shown = SIMD4<Float>(1, 1, 1, presence)
        let record = effect_spotlight(
            dim: dim.sRGB(in: frame.context) * shown, rim: rim.sRGB(in: frame.context) * shown, feather: Float(frame.points(feather)), falloff: Float(falloff), width: Float(frame.points(rimWidth)),
            muting: Float(desaturation) * presence, softening: Float(frame.points(softening)) * presence, source: edge.source, flow: Float(edge.flow), regions: UInt32(edge.regions.count))
        return EffectDraw(record, payload: edge.rows(), picture: edge.picture, reach: .square(3 * record.held.softening), spread: .zero)
    }
}
