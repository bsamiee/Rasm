internal import Algorithms
internal import Containers
internal import Foundation
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

protocol KeyframedEffect: FiniteSurfaceEffect {
    func shown(at time: Double) -> EffectChain
    func windows(of sample: any SurfaceEffect, in frame: EffectFrame) -> [Range<Double>]?
}

public struct SurfaceKeyframeEffect<Input: Equatable & Sendable>: KeyframedEffect, UnkeptEffect {
    public let input: Input
    public let start: Double
    public let plays: Double
    private final class Recipe: Sendable {}
    private let recipe = Recipe()
    private let duration: Double
    private var isSteady = false
    private var isSolid = false
    private let chain: @Sendable (_ time: Double) -> EffectChain

    public init<Value: Sendable>(
        input: Input, initialValue: Value, start: Double = 0, plays: Double = .infinity, @EffectChain effects: @escaping @Sendable (Value) -> EffectChain,
        @KeyframesBuilder<Value> keyframes: @escaping @Sendable (Input) -> some Keyframes<Value> & SendableMetatype
    ) {
        (self.input, self.start, self.plays) = (input, start, plays)
        duration = KeyframeTimeline(initialValue: initialValue) { keyframes(input) }.duration
        chain = { time in effects(KeyframeTimeline(initialValue: initialValue) { keyframes(input) }.value(time: time)) }
    }

    public var drivers: EffectDriver { .clock }
    public var resolvesOverTime: Bool { true }
    public var withoutFlashes: Self { with { effect in effect.isSteady = true } }
    public var withoutTransparency: Self { with { effect in effect.isSolid = true } }

    private var length: Double { duration > 0 ? duration * max(plays, 0) : 0 }

    public func shown(at time: Double) -> EffectChain {
        let played = min(max(time - start, 0), length)
        let isWhole = played > 0 && played == length && plays.truncatingRemainder(dividingBy: 1) == 0
        let chain = chain(length == 0 ? 0 : isWhole ? duration : played.truncatingRemainder(dividingBy: duration))
        let steady = isSteady ? chain.withoutFlashes : chain
        return isSolid ? steady.withoutTransparency : steady
    }

    public func passes(in frame: EffectFrame) -> [EffectPass] { shown(at: frame.context.time).passes(in: frame) }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { shown(at: frame.context.time).refusals(in: frame) }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.recipe === rhs.recipe && lhs.input == rhs.input && (lhs.start, lhs.plays, lhs.duration, lhs.isSteady, lhs.isSolid) == (rhs.start, rhs.plays, rhs.duration, rhs.isSteady, rhs.isSolid)
    }

    func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { length.isFinite ? windows(of: shown(at: frame.context.time), in: frame) : nil }

    func windows(of sample: any SurfaceEffect, in frame: EffectFrame) -> [Range<Double>]? {
        length.isFinite && start.isFinite ? sample.windows(in: frame).map { windows in windows + [start..<start + length] } : nil
    }
}

extension SurfaceKeyframeEffect: ComputeEffect, SweptEffect {
    public func sourceTime(at time: Double) -> Double { shown(at: time).sourceTime(at: time) }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { try shown(at: frame.context.time).reach(in: frame) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try graph.encode(shown(at: frame.context.time), textures, in: frame) }

    func sweeps(in frame: EffectFrame) throws(RenderingError) -> [EffectSweep] { try shown(at: frame.context.time).sweeps(in: frame) }
}

extension SurfaceKeyframeEffect where Input == EmptyAnimatableData {
    public init<Value: Sendable>(
        initialValue: Value, start: Double = 0, plays: Double = .infinity, @EffectChain effects: @escaping @Sendable (Value) -> EffectChain,
        @KeyframesBuilder<Value> keyframes: @escaping @Sendable () -> some Keyframes<Value> & SendableMetatype
    ) { self.init(input: EmptyAnimatableData(), initialValue: initialValue, start: start, plays: plays, effects: effects) { _ in keyframes() } }
}
