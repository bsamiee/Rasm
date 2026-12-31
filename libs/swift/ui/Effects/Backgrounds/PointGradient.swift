internal import Color
public import EffectsLayout
internal import Encoding
internal import Imaging
internal import MemberwiseInit
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct PointGradient: BackgroundEffect {
    @DefaultedCodable @MemberwiseInit(.public) public struct Point: Equatable, Sendable {
        public var position: SIMD2<Float>
        public var color: EffectColor
        public var orbit: SIMD2<Float> = .zero
    }

    public var points: [Point] = [Point(position: SIMD2(0.18, 0.2), color: .clear), Point(position: SIMD2(0.84, 0.74), color: .stated(.teal).opacity(0.48))]
    public var falloff: Float = 3.2
    public var streak: Field? = nil
    public var turnsPerSecond: Double = 0
    public var mixing: shading_color_mixing = .oklab
    public var grain: effect_background_grain = .hidden

    public var drivers: EffectDriver { direction.drivers.union(turnsPerSecond != 0 && points.contains { point in point.orbit != .zero } ? .clock : []) }
    public var authoredColors: [EffectColor] { points.map(\.color) + direction.authoredColors }

    private var direction: Varying { Varying(1, follows: streak.map { Following($0, lane: .each) }) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let most = Int(effect_background_most_points)
        let drawn = points.prefix(min(frame.reads(), most))
        let turned = 2 * .pi * frame.context.cycle(turnsPerSecond)
        let placed = drawn.enumerated().map { index, point in
            let phase = turned + Double(index)
            return effect_background_point(position: point.position + point.orbit * SIMD2(Float(sin(phase)), Float(cos(phase))))
        }
        let record = effect_background_points(grain: grain, mixing: mixing, falloff: falloff, streak: .zero, points: UInt32(placed.count))
        return EffectDraw(
            record, members: direction.members(at: \.streak), payload: RecordRows(placed), palette: drawn.map { point in point.color.resolved(in: frame.context) },
            refusal: RenderingError.Refusal.count(points.count, within: 0...most, at: "points").map(RenderingError.refused))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Limited<PointGradient> {
    public static var ambientWash: Self {
        let orbit = SIMD2<Float>(repeating: 0.18)
        return PointGradient(points: [.init(position: .zero, color: .theme(.accent), orbit: orbit), .init(position: .one, color: .theme(.surface), orbit: orbit)], falloff: 2, turnsPerSecond: 0.08)
            .limited(mix: 0.25, space: .sceneLinear())
    }
}
