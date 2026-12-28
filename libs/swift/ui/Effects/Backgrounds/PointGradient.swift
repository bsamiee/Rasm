public import EffectsLayout
internal import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PointGradient: BackgroundEffect {
    @MemberwiseInit(.public) public struct Point: Equatable, Sendable {
        public var position: SIMD2<Float>
        public var color: Color
        public var drift: SIMD2<Float> = .zero
    }

    public var points: [Point] = [Point(position: SIMD2(0.18, 0.2), color: .clear), Point(position: SIMD2(0.84, 0.74), color: .teal.opacity(0.48))]
    public var falloff: Float = 3.2
    public var speed: Float = 0
    public var mixing: effect_background_mixing = .oklab
    public var grain: effect_background_grain = .hidden

    public var drivers: EffectDriver { speed != 0 && points.contains { point in point.drift != .zero } ? .clock : [] }
    public var authoredColors: Set<Color> { Set(points.map(\.color)) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let drawn = points.prefix(Int(effect_background_most_points))
        let placed = drawn.enumerated().map { index, point in
            let phase = frame.context.time * Double(speed) + Double(index)
            return effect_background_point(position: point.position + point.drift * SIMD2(Float(sin(phase)), Float(cos(phase))))
        }
        let record = effect_background_points(grain: grain, mixing: mixing, falloff: max(falloff, 0), points: UInt32(placed.count))
        return EffectDraw(BackgroundFunction.points, record, payload: Data(elements: placed), colors: drawn.map { point in frame.context.resolveRGBA(point.color) })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == PointGradient { public static var pointGradient: Self { Self() } }
