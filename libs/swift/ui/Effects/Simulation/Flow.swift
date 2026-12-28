internal import Algorithms
internal import CoreGraphics
internal import Encoding
internal import Interface
internal import MemberwiseInit
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal struct Swirl: Codable, FieldDesign {
    let center: SIMD2<Float>
    let turning: Float
    let drawing: Float
    let core: Float

    func field(over extent: SIMD2<Float>) -> Field {
        let sides = extent / max(extent.min(), .leastNormalMagnitude)
        let origin = (center - 0.5) * sides
        func reached(_ way: SIMD2<Float>) -> Field { .ramp(from: SIMD3(origin, 0), to: SIMD3(origin + core * way, 0), past: .continued, basis: .side) }
        func weighed(_ place: Field, by way: SIMD2<Float>) -> Field { place.combined(.product, with: .value(SIMD4(lowHalf: 2 * way, highHalf: .zero)), lanes: (.y, .each)) }
        func squared(_ place: Field) -> Field { place.combined(.product, with: place, lanes: (.y, .y)) }
        let (across, down) = (reached(SIMD2(1, 0)), reached(SIMD2(0, 1)))
        let way = weighed(across, by: SIMD2(-drawing, turning)).combined(.sum, with: weighed(down, by: SIMD2(-turning, -drawing)))
        return way.combined(.quotient, with: squared(across).combined(.sum, with: squared(down)).combined(.sum, with: .value(1)))
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct PointerPush: FieldSource {
    public enum Reading: String, Codable, Hashable, Sendable {
        case velocity
        case cover
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Sample: Hashable, Sendable {
        @Init(label: "at") public var place: UnitPoint
        public var time: Double
    }

    private struct Touch {
        let place: SIMD2<Float>
        let velocity: SIMD2<Float>
        let share: Float
    }

    public var radius: Double = 0.08
    public var gain: Double = 1
    public var strokes: [[Sample]] = []
    public var followsPointer: Bool = true
    public var whilePressed: Bool = false
    public var span: Double = 1.0 / 60

    public var drivers: EffectDriver {
        let drawn: EffectDriver = strokes.isEmpty ? [] : .clock
        let live: EffectDriver = whilePressed ? .drag : [.hover, .drag]
        return followsPointer ? drawn.union(live) : drawn
    }

    public func field(_ reading: Reading, of _: EffectTextures, in frame: EffectFrame, into _: inout PassGraph) throws(RenderingError) -> Field {
        let pushes = touches(in: frame).map { touch in field(reading, of: touch) }
        return pushes.dropFirst().reduce(pushes.first ?? .value(0)) { held, next in held.combined(reading == .cover ? .united : .sum, with: next) }
    }

    private func touches(in frame: EffectFrame) -> [Touch] {
        let (extent, time) = (frame.bounds.size.extent, frame.context.time)
        let side = max(extent.min(), .leastNormalMagnitude)
        func place(_ point: SIMD2<Float>) -> SIMD2<Float> { (point - 0.5) * extent / side }
        let drawn = strokes.compactMap { stroke in
            stroke.adjacentPairs().first { from, to in from.time < time && time <= to.time }.map { from, to -> Touch in
                let (start, seconds) = (place(from.place.vector), Float(to.time - from.time))
                let way = place(to.place.vector) - start
                return Touch(place: start + way * (Float(time - from.time) / seconds), velocity: way / seconds, share: 1)
            }
        }
        let hand = frame.context.interaction
        let share = Float(whilePressed ? hand.press : hand.presence)
        let point = SIMD2(Float(hand.normalizedLocation.x), Float(hand.normalizedLocation.y))
        let velocity = SIMD2(Float(hand.velocity.dx), Float(hand.velocity.dy)) / side
        let touch = Touch(place: place(point), velocity: velocity, share: share)
        return followsPointer && share > 0 ? drawn + [touch] : drawn
    }

    private func field(_ reading: Reading, of touch: Touch) -> Field {
        let start = touch.place - touch.velocity * Float(max(0, span))
        let path = metal_field_instruction_parameters(operation: .capsule, frame: .identity, first: SIMD4(lowHalf: start, highHalf: touch.place), second: .zero)
        let away = Field.shape([field_figure(shape: path, carried: 0)], at: field_placement(basis: .side, origin: .init(), turn: .init()))
        let near = Following(away, at: .steps(from: 0, to: Float(max(radius, 0))) { share in touch.share * (1 - share.eased) }).answered
        return switch reading {
        case .cover: near
        case .velocity: near.combined(.product, with: .value(SIMD4(lowHalf: Float(gain) * touch.velocity, highHalf: .zero)))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Field {
    public static func swirl(at center: UnitPoint = .center, turning: Double, drawing: Double = 0, core: Double = 0.05) -> Self {
        Self(Swirl(center: center.vector, turning: Float(turning), drawing: Float(drawing), core: Float(max(core, 1e-6))))
    }

    public static func scattered(_ elements: Scatter, softness: Double = 0) -> Self {
        elements.covered(at: field_placement(basis: .side, origin: .init(), turn: .init()), softness: Float(softness), stream: "scattered")
    }
}
