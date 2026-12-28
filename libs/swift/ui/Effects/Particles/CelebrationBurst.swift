internal import Darwin
internal import Imaging
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct CelebrationBurst: SurfaceEffect, FiniteSurfaceEffect {
    private static let functions = (vertex: "celebration_burst", fragment: "celebration_paper")
    private static let pipeline = EffectLibrary.Pipeline.render(vertex: functions.vertex, fragment: functions.fragment, blend: .additive)

    public let startTime: Double
    public var origin: SIMD2<Float> = SIMD2(0.5, 0.7)
    public var duration: Float = 1.2
    public var colors: [SIMD4<Float>] = []
    public var count: Int = 96
    public var size: Float = 0.007
    public var speed: Float = 0.49
    public var gravity: Float = 0.625
    public var drag: Float = 1.4
    public var spread: Float = .pi
    public var seed: UInt32 = 42
    public var speedSpread: Float = 0.6
    public var aspect: Float = 0.65
    public var sizeSpread: Float = 0.7
    public var sway: Float = 0.007
    public var fadeStart: Float = 0.64

    public var drivers: EffectDriver { .clock }

    private func lifetime(in budget: EffectBudget) -> Range<Double>? {
        let end = startTime + Double(duration)
        return budget.permitsShaders && !budget.prefersTransitionCrossfade && startTime.isFinite && end.isFinite && end > startTime ? startTime..<end : nil
    }

    internal func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { lifetime(in: frame.budget).map { [$0] } ?? [] }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        lifetime(in: budget)?.contains(context.time) == true
            ? [
                .surface(.overlay, pipelines: [Self.pipeline]) { textures, frame, graph throws(RenderingError) in
                    try encode(at: frame.context.time, destination: textures.destination, context: frame.context, budget: frame.budget, into: &graph)
                }
            ] : []
    }

    public func encode(at time: Double, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(RenderingError) {
        try RenderingError.require(
            [origin.x, origin.y, duration, size, speed, gravity, drag, spread, sway].allSatisfy(\.isFinite) && startTime.isFinite && time.isFinite && duration > 0 && size > 0 && speed >= 0
                && drag >= 0 && spread >= 0 && sway >= 0 && 0...1 ~= speedSpread && 0...1 ~= sizeSpread && 0...1 ~= fadeStart && aspect.isFinite && aspect > 0 && count >= 1, .parameters)
        try RenderingError.require(UInt32(exactly: count) != nil, .capacity(count, limit: Int(UInt32.max)))
        let interval = lifetime(in: budget)
        let visible = interval?.contains(time) == true
        let lifetime = interval.map { Float($0.upperBound - $0.lowerBound) } ?? 0
        let elapsed = min(Float(max(0, time - startTime)), lifetime)
        let age = lifetime > 0 ? elapsed / lifetime : 1
        let side = Float(min(destination.width, destination.height))
        let dragTime = drag * elapsed
        let decay = dragTime > Float.ulpOfOne.squareRoot() ? -expm1(-dragTime) / drag : elapsed * (1 - dragTime / 2)
        let drop = dragTime > Float.ulpOfOne.squareRoot() ? gravity * (elapsed - decay) / drag : gravity * elapsed * elapsed / 2
        let tint = (colors.isEmpty ? [context.theme.accent] : colors).map { EffectContext.convertLinearDisplayP3($0, to: context.destination.stored(in: destination.pixelFormat)) }
        try RenderingError.require(UInt32(exactly: tint.count) != nil, .capacity(tint.count, limit: Int(UInt32.max)))
        let buffers: [Pass.Argument] = [
            .value(SIMD4(origin.x, origin.y, Float(destination.width), Float(destination.height))), .value(SIMD4(side * speed * decay, spread, side * drop, side * sway * age)),
            .value(SIMD4(side * size, aspect, sizeSpread, speedSpread)), .value(SIMD4(elapsed, age, fadeStart, 0)), .array(tint), .value(SIMD2(UInt32(tint.count), seed))
        ]
        try ParticleLayers.draw(Self.functions, destination: destination, instances: visible ? count : 0, buffers: buffers, into: &graph)
    }
}
