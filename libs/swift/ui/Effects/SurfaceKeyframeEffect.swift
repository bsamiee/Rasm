internal import Containers
public import Rendering
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

protocol KeyframedEffect: FiniteSurfaceEffect {
    func shown(at time: Double) -> EffectChain
    func windows(of sample: any SurfaceEffect, in frame: EffectFrame) -> [Range<Double>]?
}

public struct SurfaceKeyframeEffect<Input: Equatable & Sendable>: KeyframedEffect, UnkeptEffect {
    private final class Recipe: Sendable {
        let duration: Double
        let sample: @Sendable (Double) -> EffectChain

        init<Value: Sendable>(_ timeline: sending KeyframeTimeline<Value>, effects: @escaping @Sendable (Value) -> EffectChain) {
            duration = timeline.duration
            let frames = Mutex(timeline)
            sample = { time in effects(frames.withLock { $0.value(time: time) }) }
        }
    }

    public let input: Input
    public let start: Double
    public let plays: Double
    private let recipe: Recipe
    private let window: Range<Double>?
    private var isSteady = false
    private var isSolid = false

    public init<Value: Sendable>(
        input: Input, initialValue: Value, start: Double = 0, plays: Double = .infinity, @EffectChain effects: @escaping @Sendable (Value) -> EffectChain,
        @KeyframesBuilder<Value> keyframes: @Sendable (Input) -> some Keyframes<Value> & SendableMetatype
    ) {
        (self.input, self.start, self.plays) = (input, start, plays)
        recipe = Recipe(KeyframeTimeline(initialValue: initialValue) { keyframes(input) }, effects: effects)
        let end = start + recipe.duration * plays
        window = start.isFinite && recipe.duration.isFinite && end > start ? start..<end : nil
    }

    public var drivers: EffectDriver { .clock }
    public var resolvesOverTime: Bool { true }
    public var withoutFlashes: Self { with { effect in effect.isSteady = true } }
    public var withoutTransparency: Self { with { effect in effect.isSolid = true } }

    public func shown(at time: Double) -> EffectChain {
        let position: Double =
            switch window {
            case let window? where window.contains(time): (time - start).truncatingRemainder(dividingBy: recipe.duration)
            case let window? where time >= window.upperBound: recipe.duration * (plays == plays.rounded() ? 1 : plays.truncatingRemainder(dividingBy: 1))
            case .some, nil: 0
            }
        let chain = recipe.sample(position)
        let steady = isSteady ? chain.withoutFlashes : chain
        return isSolid ? steady.withoutTransparency : steady
    }

    public func passes(in frame: EffectFrame) -> [EffectPass] { shown(at: frame.context.time).passes(in: frame) }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { shown(at: frame.context.time).refusals(in: frame) }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.recipe === rhs.recipe && lhs.input == rhs.input && lhs.isSteady == rhs.isSteady && lhs.isSolid == rhs.isSolid }

    func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { windows(of: shown(at: frame.context.time), in: frame) }

    func windows(of sample: any SurfaceEffect, in frame: EffectFrame) -> [Range<Double>]? { sample.windows(in: frame).map { windows in window.map { windows + [$0] } ?? windows } }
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
        @KeyframesBuilder<Value> keyframes: @Sendable () -> some Keyframes<Value> & SendableMetatype
    ) { self.init(input: EmptyAnimatableData(), initialValue: initialValue, start: start, plays: plays, effects: effects) { _ in keyframes() } }
}
