public import CoreGraphics
@unsafe @preconcurrency public import Metal
public import MetalPipeline
public import Motion
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum InlinePass: Sendable {
    case color(Shader)
    case distortion(Shader, maxSampleOffset: CGSize)
    case layer(Shader, maxSampleOffset: CGSize)
}

public struct ProceduralLayerPass: Sendable {
    public enum Placement: Hashable, Sendable {
        case background
        case overlay
    }

    public let placement: Placement
    public let configuration: MetalSurfaceConfiguration
    public let encode: MetalSurfaceEncoder

    public init(
        placement: Placement = .background,
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(),
        encode: @escaping MetalSurfaceEncoder,
    ) {
        self.placement = placement
        self.configuration = configuration
        self.encode = encode
    }
}

public enum EffectPass: Sendable {
    case inline(InlinePass)
    case proceduralLayer(ProceduralLayerPass)
}

public protocol SurfaceEffect: Sendable, Equatable {
    var requiresClock: Bool { get }
    var degradesOnReduceTransparency: Bool { get }
    func appendPasses(in size: CGSize, context: EffectContext, budget: EffectBudget, into passes: inout [EffectPass])
}

public protocol ColorSurfaceEffect: SurfaceEffect {
    func colorShader(in size: CGSize, context: EffectContext, budget: EffectBudget) -> Shader
}

public protocol DistortionSurfaceEffect: SurfaceEffect {
    func distortionShader(in size: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize)
}

public protocol LayerSurfaceEffect: SurfaceEffect {
    func layerShader(in size: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize)
}

public protocol ComputeEffect: Sendable, Equatable {
    func encode(
        source: any MTLTexture,
        destination: any MTLTexture,
        context: EffectContext,
        budget: EffectBudget,
        into graph: inout PassGraph,
    ) throws(MetalPipelineError)
}

extension SurfaceEffect {
    public var requiresClock: Bool { false }
    public var degradesOnReduceTransparency: Bool { false }

    public func resolvedPasses(in size: CGSize, context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        var passes: [EffectPass] = []
        appendPasses(in: size, context: context, budget: budget, into: &passes)
        return passes
    }
}

extension ColorSurfaceEffect {
    public func appendPasses(in size: CGSize, context: EffectContext, budget: EffectBudget, into passes: inout [EffectPass]) {
        guard budget.permitsShaders else { return }
        passes.append(.inline(.color(colorShader(in: size, context: context, budget: budget))))
    }
}

extension DistortionSurfaceEffect {
    public func appendPasses(in size: CGSize, context: EffectContext, budget: EffectBudget, into passes: inout [EffectPass]) {
        guard budget.permitsShaders else { return }
        let resolved = distortionShader(in: size, context: context, budget: budget)
        passes.append(.inline(.distortion(resolved.shader, maxSampleOffset: resolved.maxSampleOffset)))
    }
}

extension LayerSurfaceEffect {
    public func appendPasses(in size: CGSize, context: EffectContext, budget: EffectBudget, into passes: inout [EffectPass]) {
        guard budget.permitsShaders else { return }
        let resolved = layerShader(in: size, context: context, budget: budget)
        passes.append(.inline(.layer(resolved.shader, maxSampleOffset: resolved.maxSampleOffset)))
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct EmptyEffect: SurfaceEffect {
    public init() {}

    public func appendPasses(in _: CGSize, context _: EffectContext, budget _: EffectBudget, into _: inout [EffectPass]) {}
}

public struct TupleEffect<each Element: SurfaceEffect>: SurfaceEffect {
    public let value: (repeat each Element)

    public init(_ value: repeat each Element) {
        self.value = (repeat each value)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        for (left, right) in repeat (each lhs.value, each rhs.value) {
            guard left == right else { return false }
        }
        return true
    }

    public var requiresClock: Bool {
        for element in repeat each value {
            guard !element.requiresClock else { return true }
        }
        return false
    }

    public var degradesOnReduceTransparency: Bool {
        for element in repeat each value {
            guard !element.degradesOnReduceTransparency else { return true }
        }
        return false
    }

    public func appendPasses(in size: CGSize, context: EffectContext, budget: EffectBudget, into passes: inout [EffectPass]) {
        for element in repeat each value {
            element.appendPasses(in: size, context: context, budget: budget, into: &passes)
        }
    }
}

public enum ConditionalEffect<TrueEffect: SurfaceEffect, FalseEffect: SurfaceEffect>: SurfaceEffect {
    case first(TrueEffect)
    case second(FalseEffect)

    public var requiresClock: Bool {
        switch self {
            case .first(let effect): effect.requiresClock
            case .second(let effect): effect.requiresClock
        }
    }

    public var degradesOnReduceTransparency: Bool {
        switch self {
            case .first(let effect): effect.degradesOnReduceTransparency
            case .second(let effect): effect.degradesOnReduceTransparency
        }
    }

    public func appendPasses(in size: CGSize, context: EffectContext, budget: EffectBudget, into passes: inout [EffectPass]) {
        switch self {
            case .first(let effect): effect.appendPasses(in: size, context: context, budget: budget, into: &passes)
            case .second(let effect): effect.appendPasses(in: size, context: context, budget: budget, into: &passes)
        }
    }
}

public struct OptionalEffect<Wrapped: SurfaceEffect>: SurfaceEffect {
    public let wrapped: Wrapped?

    public init(_ wrapped: Wrapped?) {
        self.wrapped = wrapped
    }

    public var requiresClock: Bool {
        wrapped?.requiresClock ?? false
    }

    public var degradesOnReduceTransparency: Bool {
        wrapped?.degradesOnReduceTransparency ?? false
    }

    public func appendPasses(in size: CGSize, context: EffectContext, budget: EffectBudget, into passes: inout [EffectPass]) {
        wrapped?.appendPasses(in: size, context: context, budget: budget, into: &passes)
    }
}

public struct SurfaceMotionEffect<Effect: SurfaceEffect>: MotionEffectModifier {
    public let kind: MotionEffectKind
    public let requiresSpatialMotion: Bool
    private let build: @Sendable (MotionEffectPhase) -> Effect

    public init(
        kind: MotionEffectKind = .conditional,
        requiresSpatialMotion: Bool = false,
        build: @escaping @Sendable (MotionEffectPhase) -> Effect,
    ) {
        self.kind = kind
        self.requiresSpatialMotion = requiresSpatialMotion
        self.build = build
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.kind == rhs.kind && lhs.requiresSpatialMotion == rhs.requiresSpatialMotion
    }

    public func makeModifier(phase: MotionEffectPhase) -> SurfaceMotionModifier<Effect> {
        SurfaceMotionModifier(effect: build(phase), isEnabled: phase.isActive)
    }
}

public struct SurfaceMotionModifier<Effect: SurfaceEffect>: ViewModifier, Sendable {
    public let effect: Effect
    public let isEnabled: Bool

    public func body(content: Content) -> some View {
        content.surfaceEffect(effect, drivers: [], isEnabled: isEnabled)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@resultBuilder
public enum SurfaceEffectBuilder: Sendable {
    public static func buildBlock() -> EmptyEffect {
        EmptyEffect()
    }

    public static func buildBlock<Effect: SurfaceEffect>(_ effect: Effect) -> Effect {
        effect
    }

    public static func buildBlock<each Element: SurfaceEffect>(_ elements: repeat each Element) -> TupleEffect<repeat each Element> {
        TupleEffect(repeat each elements)
    }

    public static func buildOptional<Effect: SurfaceEffect>(_ component: Effect?) -> OptionalEffect<Effect> {
        OptionalEffect(component)
    }

    public static func buildEither<TrueEffect: SurfaceEffect, FalseEffect: SurfaceEffect>(
        first component: TrueEffect
    ) -> ConditionalEffect<TrueEffect, FalseEffect> {
        .first(component)
    }

    public static func buildEither<TrueEffect: SurfaceEffect, FalseEffect: SurfaceEffect>(
        second component: FalseEffect
    ) -> ConditionalEffect<TrueEffect, FalseEffect> {
        .second(component)
    }

    public static func buildLimitedAvailability<Effect: SurfaceEffect>(_ component: Effect) -> Effect {
        component
    }
}
