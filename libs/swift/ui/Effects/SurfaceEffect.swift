internal import Algorithms
public import CoreGraphics
public import Errors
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

public enum EffectPass: Sendable {
    public enum Placement: Hashable, Sendable {
        case background
        case overlay
    }

    case inline(@Sendable (CGSize) -> InlinePass)
    case surface(
        Placement = .background, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(),
        encode: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(DomainError<MetalPipelineReason>) -> Void)
}

public protocol SurfaceEffect: Equatable, Sendable {
    var drivers: EffectDriver { get }
    var degradesOnReduceTransparency: Bool { get }
    func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass]
}

public protocol InlineSurfaceEffect: SurfaceEffect { func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass }

public protocol ComputeEffect: Equatable, Sendable {
    func encode(source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>)
}

extension SurfaceEffect {
    public var drivers: EffectDriver { [] }
    public var degradesOnReduceTransparency: Bool { false }

    fileprivate func matches(_ other: any SurfaceEffect) -> Bool { self == other as? Self }
}

extension InlineSurfaceEffect {
    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] { [.inline { size in inlinePass(in: size, context: context, budget: budget) }] }
}

// --- [MODELS] --------------------------------------------------------------------------

@resultBuilder public struct EffectChain: SurfaceEffect {
    private let effects: [any SurfaceEffect]

    public var drivers: EffectDriver { EffectDriver(effects.map(\.drivers)) }

    public var degradesOnReduceTransparency: Bool { effects.contains(where: \.degradesOnReduceTransparency) }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] { effects.flatMap { effect in effect.passes(context: context, budget: budget) } }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.effects.elementsEqual(rhs.effects) { lhs, rhs in lhs.matches(rhs) } }

    // --- [BUILDING]

    public static func buildExpression(_ effect: some SurfaceEffect) -> Self { Self(effects: [effect]) }

    public static func buildBlock(_ chains: Self...) -> Self { buildArray(chains) }

    public static func buildArray(_ chains: [Self]) -> Self { Self(effects: chains.flatMap(\.effects)) }

    public static func buildOptional(_ chain: Self?) -> Self { chain ?? buildBlock() }

    public static func buildEither(first chain: Self) -> Self { chain }

    public static func buildEither(second chain: Self) -> Self { chain }

    public static func buildLimitedAvailability(_ chain: Self) -> Self { chain }
}

public struct SurfaceMotionEffect<Input: Equatable & Sendable>: MotionEffect {
    public let input: Input
    public let kind: MotionEffectKind
    public let requiresSpatialMotion: Bool
    private let build: @Sendable (Input, MotionEffectPhase) -> EffectChain

    public init(
        input: Input, kind: MotionEffectKind = .conditional, requiresSpatialMotion: Bool = false, @EffectChain build: @escaping @Sendable (Input, MotionEffectPhase) -> EffectChain
    ) {
        self.input = input
        self.kind = kind
        self.requiresSpatialMotion = requiresSpatialMotion
        self.build = build
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { (lhs.input, lhs.kind, lhs.requiresSpatialMotion) == (rhs.input, rhs.kind, rhs.requiresSpatialMotion) }

    public func makeModifier(phase: MotionEffectPhase) -> some ViewModifier { SurfaceMotionModifier(effect: build(input, phase), isEnabled: phase.isActive) }
}

extension SurfaceMotionEffect where Input == EmptyAnimatableData {
    public init(kind: MotionEffectKind = .conditional, requiresSpatialMotion: Bool = false, @EffectChain build: @escaping @Sendable (MotionEffectPhase) -> EffectChain) {
        self.init(input: EmptyAnimatableData(), kind: kind, requiresSpatialMotion: requiresSpatialMotion) { _, phase in build(phase) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VisualEffect {
    func applying(_ pass: InlinePass, isEnabled: Bool) -> some VisualEffect {
        let (shader, reach, usage): (Shader, CGSize, Shader.UsageType) =
            switch pass {
            case .color(let shader): (shader, .zero, .colorEffect)
            case .distortion(let shader, let reach): (shader, reach, .distortionEffect)
            case .layer(let shader, let reach): (shader, reach, .layerEffect)
            }
        return colorEffect(shader, isEnabled: isEnabled && usage == .colorEffect).distortionEffect(shader, maxSampleOffset: reach, isEnabled: isEnabled && usage == .distortionEffect)
            .layerEffect(shader, maxSampleOffset: reach, isEnabled: isEnabled && usage == .layerEffect)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct EffectPassModifier: ViewModifier {
    let passes: [EffectPass]
    let isEnabled: Bool

    func body(content: Content) -> some View {
        let inline = passes.compactMap { pass in
            switch pass {
            case .inline(let resolve): Optional(resolve)
            case .surface: nil
            }
        }
        content.compositingGroup().modifier(InlinePassModifier(passes: inline[...], isEnabled: isEnabled)).background { surfaces(.background) }.overlay {
            surfaces(.overlay).allowsHitTesting(false)
        }
    }

    private func surfaces(_ placement: EffectPass.Placement) -> some View {
        let layers = (isEnabled ? passes : []).compactMap { pass in
            switch pass {
            case .surface(placement, let configuration, let encode): Optional((configuration: configuration, encode: encode))
            case .inline, .surface: nil
            }
        }
        return ForEach(layers.chunked { lhs, rhs in lhs.configuration == rhs.configuration }.enumerated(), id: \.offset) { _, run in
            MetalSurface(configuration: run[run.startIndex].configuration) { graph, drawable, size, timestamp, context, budget throws(DomainError<MetalPipelineReason>) in
                _ = try run.map { layer throws(DomainError<MetalPipelineReason>) in try layer.encode(&graph, drawable, size, timestamp, context, budget) }
            }
        }
    }
}

private struct InlinePassModifier: ViewModifier {
    let passes: ArraySlice<@Sendable (CGSize) -> InlinePass>
    let isEnabled: Bool

    func body(content: Content) -> some View {
        switch passes.first {
        case let pass?:
            content.visualEffect { [isEnabled] view, proxy in view.applying(pass(proxy.size), isEnabled: isEnabled) }.modifier(Self(passes: passes.dropFirst(), isEnabled: isEnabled))
        case nil: content
        }
    }
}

private struct SurfaceMotionModifier: ViewModifier {
    let effect: EffectChain
    let isEnabled: Bool

    func body(content: Content) -> some View { content.surfaceEffect(isEnabled: isEnabled) { effect } }
}
