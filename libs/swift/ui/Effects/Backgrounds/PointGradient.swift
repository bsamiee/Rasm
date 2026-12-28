public import EffectsLayout
internal import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PointGradient: BackgroundEffect {
    @MemberwiseInit(.public) public struct Point: Equatable, Sendable {
        public var position: SIMD2<Float>
        public var color: LayerColor
        public var orbit: SIMD2<Float> = .zero

        public init(position: SIMD2<Float>, color: Color, orbit: SIMD2<Float> = .zero) { self.init(position: position, color: .stated(color), orbit: orbit) }
    }

    public var points: [Point] = [Point(position: SIMD2(0.18, 0.2), color: .clear), Point(position: SIMD2(0.84, 0.74), color: .teal.opacity(0.48))]
    public var falloff: Float = 3.2
    public var turnsPerSecond: Double = 0
    public var mixing: effect_background_mixing = .oklab
    public var grain: effect_background_grain = .hidden

    public var drivers: EffectDriver { turnsPerSecond != 0 && points.contains { point in point.orbit != .zero } ? .clock : [] }
    public var authoredColors: Set<Color> { points.reduce([]) { held, point in held.union(point.color.authored) } }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let drawn = points.prefix(Int(effect_background_most_points))
        let turned = 2 * .pi * frame.context.cycle(turnsPerSecond)
        let placed = drawn.enumerated().map { index, point in
            let phase = turned + Double(index)
            return effect_background_point(position: point.position + point.orbit * SIMD2(Float(sin(phase)), Float(cos(phase))))
        }
        let record = effect_background_points(grain: grain, mixing: mixing, falloff: max(falloff, 0), points: UInt32(placed.count))
        return EffectDraw(record, payload: Data(elements: placed), colors: drawn.map { point in point.color.stored(in: frame.context) })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Limited<PointGradient> {
    public static var ambientWash: Self {
        let orbit = SIMD2<Float>(repeating: 0.18)
        return PointGradient(points: [.init(position: .zero, color: .theme(\.accent), orbit: orbit), .init(position: .one, color: .theme(\.surface), orbit: orbit)], falloff: 2, turnsPerSecond: 0.08)
            .limited(mix: 0.25, space: .sceneLinear())
    }
}
