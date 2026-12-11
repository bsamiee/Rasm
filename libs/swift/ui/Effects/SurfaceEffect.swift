public import CoreGraphics
@unsafe @preconcurrency public import Metal
public import MetalPipeline
public import Motion
@unsafe @preconcurrency public import QuartzCore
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
    public let encode: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(MetalPipelineError) -> Void

    public init(
        placement: Placement = .background,
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(),
        encode: @escaping @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(MetalPipelineError) -> Void,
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
    associatedtype EffectModifier: ViewModifier = DefaultSurfaceEffectModifier

    var requiresClock: Bool { get }
    var degradesOnReduceTransparency: Bool { get }
    func appendPasses(in size: CGSize, context: EffectContext, budget: EffectBudget, into passes: inout [EffectPass])
    @MainActor func makeModifier(size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectModifier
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

internal protocol InlineSurfaceEffect: SurfaceEffect {
    func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass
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

extension SurfaceEffect where EffectModifier == DefaultSurfaceEffectModifier {
    @MainActor
    public func makeModifier(size: CGSize, context: EffectContext, budget: EffectBudget) -> DefaultSurfaceEffectModifier {
        DefaultSurfaceEffectModifier(passes: resolvedPasses(in: size, context: context, budget: budget))
    }
}

extension InlineSurfaceEffect {
    public func appendPasses(in size: CGSize, context: EffectContext, budget: EffectBudget, into passes: inout [EffectPass]) {
        guard budget.permitsShaders else { return }
        passes.append(.inline(inlinePass(in: size, context: context, budget: budget)))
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

    @MainActor
    public func makeModifier(size _: CGSize, context _: EffectContext, budget _: EffectBudget) -> EmptyModifier {
        EmptyModifier()
    }
}

public struct PairedEffect<First: SurfaceEffect, Second: SurfaceEffect>: SurfaceEffect {
    public let first: First
    public let second: Second

    public init(_ first: First, _ second: Second) {
        self.first = first
        self.second = second
    }

    public var requiresClock: Bool {
        first.requiresClock || second.requiresClock
    }

    public var degradesOnReduceTransparency: Bool {
        first.degradesOnReduceTransparency || second.degradesOnReduceTransparency
    }

    public func appendPasses(in size: CGSize, context: EffectContext, budget: EffectBudget, into passes: inout [EffectPass]) {
        first.appendPasses(in: size, context: context, budget: budget, into: &passes)
        second.appendPasses(in: size, context: context, budget: budget, into: &passes)
    }

    @MainActor
    public func makeModifier(size: CGSize, context: EffectContext, budget: EffectBudget) -> PairedSurfaceEffectModifier<First.EffectModifier, Second.EffectModifier> {
        PairedSurfaceEffectModifier(
            first: first.makeModifier(size: size, context: context, budget: budget),
            second: second.makeModifier(size: size, context: context, budget: budget),
        )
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

    @MainActor
    public func makeModifier(
        size: CGSize,
        context: EffectContext,
        budget: EffectBudget,
    ) -> ConditionalSurfaceEffectModifier<TrueEffect.EffectModifier, FalseEffect.EffectModifier> {
        switch self {
            case .first(let effect): .first(effect.makeModifier(size: size, context: context, budget: budget))
            case .second(let effect): .second(effect.makeModifier(size: size, context: context, budget: budget))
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

    @MainActor
    public func makeModifier(size: CGSize, context: EffectContext, budget: EffectBudget) -> OptionalSurfaceEffectModifier<Wrapped.EffectModifier> {
        OptionalSurfaceEffectModifier(wrapped: wrapped?.makeModifier(size: size, context: context, budget: budget))
    }
}

public struct ArrayEffect<Element: SurfaceEffect>: SurfaceEffect {
    public let elements: [Element]

    public init(_ elements: [Element]) {
        self.elements = elements
    }

    public var requiresClock: Bool {
        elements.contains(where: \.requiresClock)
    }

    public var degradesOnReduceTransparency: Bool {
        elements.contains(where: \.degradesOnReduceTransparency)
    }

    public func appendPasses(in size: CGSize, context: EffectContext, budget: EffectBudget, into passes: inout [EffectPass]) {
        for element in elements {
            element.appendPasses(in: size, context: context, budget: budget, into: &passes)
        }
    }
}

public struct EmptyMotionInput: Equatable, Hashable, Sendable {
    public init() {}
}

public struct SurfaceMotionEffect<Input: Equatable & Sendable, Effect: SurfaceEffect>: MotionEffect {
    public let input: Input
    public let kind: MotionEffectKind
    public let requiresSpatialMotion: Bool
    private let build: @Sendable (Input, MotionEffectPhase) -> Effect

    public init(
        input: Input,
        kind: MotionEffectKind = .conditional,
        requiresSpatialMotion: Bool = false,
        build: @escaping @Sendable (Input, MotionEffectPhase) -> Effect,
    ) {
        self.input = input
        self.kind = kind
        self.requiresSpatialMotion = requiresSpatialMotion
        self.build = build
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.input == rhs.input && lhs.kind == rhs.kind && lhs.requiresSpatialMotion == rhs.requiresSpatialMotion
    }

    public func makeModifier(phase: MotionEffectPhase) -> SurfaceMotionModifier<Effect> {
        SurfaceMotionModifier(effect: build(input, phase), isEnabled: phase.isActive)
    }
}

extension SurfaceMotionEffect where Input == EmptyMotionInput {
    public init(
        kind: MotionEffectKind = .conditional,
        requiresSpatialMotion: Bool = false,
        build: @escaping @Sendable (MotionEffectPhase) -> Effect,
    ) {
        self.init(
            input: EmptyMotionInput(),
            kind: kind,
            requiresSpatialMotion: requiresSpatialMotion,
            build: { _, phase in build(phase) },
        )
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

public struct PairedSurfaceEffectModifier<First: ViewModifier, Second: ViewModifier>: ViewModifier {
    let first: First
    let second: Second

    public func body(content: Content) -> some View {
        content.modifier(first).modifier(second)
    }
}

public enum ConditionalSurfaceEffectModifier<First: ViewModifier, Second: ViewModifier>: ViewModifier {
    case first(First)
    case second(Second)

    @ViewBuilder
    public func body(content: Content) -> some View {
        switch self {
            case .first(let modifier): content.modifier(modifier)
            case .second(let modifier): content.modifier(modifier)
        }
    }
}

public struct OptionalSurfaceEffectModifier<Wrapped: ViewModifier>: ViewModifier {
    let wrapped: Wrapped?

    @ViewBuilder
    public func body(content: Content) -> some View {
        if let wrapped {
            content.modifier(wrapped)
        } else {
            content
        }
    }
}

public struct DefaultSurfaceEffectModifier: ViewModifier {
    let passes: [EffectPass]

    public func body(content: Content) -> some View {
        let inlinePasses: [InlinePass] = passes.compactMap { pass in
            switch pass {
                case .inline(let inline): inline
                case .proceduralLayer: nil
            }
        }
        let backgroundLayers: [ProceduralLayerPass] = passes.compactMap { pass in
            switch pass {
                case .proceduralLayer(let layer) where layer.placement == .background: layer
                case .inline, .proceduralLayer: nil
            }
        }
        let overlayLayers: [ProceduralLayerPass] = passes.compactMap { pass in
            switch pass {
                case .proceduralLayer(let layer) where layer.placement == .overlay: layer
                case .inline, .proceduralLayer: nil
            }
        }

        content
            .modifier(InlinePassRunModifier(passes: inlinePasses[...]))
            .background { ProceduralPassSurface(layers: backgroundLayers) }
            .overlay { ProceduralPassSurface(layers: overlayLayers).allowsHitTesting(false) }
    }
}

@resultBuilder
public enum SurfaceEffectBuilder: Sendable {
    public static func buildBlock() -> EmptyEffect {
        EmptyEffect()
    }

    public static func buildPartialBlock<Effect: SurfaceEffect>(first: Effect) -> Effect {
        first
    }

    public static func buildPartialBlock<Accumulated: SurfaceEffect, Next: SurfaceEffect>(
        accumulated: Accumulated,
        next: Next,
    ) -> PairedEffect<Accumulated, Next> {
        PairedEffect(accumulated, next)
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

    public static func buildArray<Effect: SurfaceEffect>(_ components: [Effect]) -> ArrayEffect<Effect> {
        ArrayEffect(components)
    }

    public static func buildLimitedAvailability<Effect: SurfaceEffect>(_ component: Effect) -> Effect {
        component
    }
}

private struct ProceduralPassSurface: View {
    let layers: [ProceduralLayerPass]

    @ViewBuilder
    var body: some View {
        if let primary = layers.first {
            let captured = layers
            MetalSurface(configuration: primary.configuration) { graph, drawable, size, timestamp, context, budget throws(MetalPipelineError) in
                for layer in captured {
                    try layer.encode(&graph, drawable, size, timestamp, context, budget)
                }
            }
        }
    }
}

private struct SingleInlinePassModifier: ViewModifier {
    let pass: InlinePass

    func body(content: Content) -> some View {
        switch pass {
            case .color(let shader): content.colorEffect(shader)
            case .distortion(let shader, let offset): content.distortionEffect(shader, maxSampleOffset: offset)
            case .layer(let shader, let offset): content.layerEffect(shader, maxSampleOffset: offset)
        }
    }
}

private struct InlinePassRunModifier: ViewModifier {
    let passes: ArraySlice<InlinePass>

    func body(content: Content) -> some View {
        let base = passes.startIndex
        switch passes.count {
            case 0:
                content
            case 1:
                content.modifier(SingleInlinePassModifier(pass: passes[base]))
            case 2:
                content
                    .modifier(SingleInlinePassModifier(pass: passes[base]))
                    .modifier(SingleInlinePassModifier(pass: passes[base + 1]))
            case 3:
                content
                    .modifier(SingleInlinePassModifier(pass: passes[base]))
                    .modifier(SingleInlinePassModifier(pass: passes[base + 1]))
                    .modifier(SingleInlinePassModifier(pass: passes[base + 2]))
            default:
                content
                    .modifier(SingleInlinePassModifier(pass: passes[base]))
                    .modifier(SingleInlinePassModifier(pass: passes[base + 1]))
                    .modifier(SingleInlinePassModifier(pass: passes[base + 2]))
                    .modifier(SingleInlinePassModifier(pass: passes[base + 3]))
        }
    }
}
