public import Interface
public import CoreGraphics
public import Encoding
public import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
@unsafe @preconcurrency public import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum InlinePass: Sendable {
    case color(Shader)
    case distortion(Shader, maxSampleOffset: CGSize)
    case layer(Shader, maxSampleOffset: CGSize)

    internal static let disabled = Self.color(EffectShaderID.lensVignette.zeroed)

    internal var configuration: (shader: Shader, reach: CGSize, usage: Shader.UsageType) {
        switch self {
        case .color(let shader): (shader, .zero, .colorEffect)
        case .distortion(let shader, let reach): (shader, reach, .distortionEffect)
        case .layer(let shader, let reach): (shader, reach, .layerEffect)
        }
    }
}

public enum EffectPass: Sendable {
    public enum Placement: Hashable, Sendable {
        case background
        case overlay
    }

    public enum Cadence: Equatable, Sendable { case display, demand }

    case inline(@Sendable (CGSize) -> InlinePass)
    case surface(
        Placement = .background, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), cadence: Cadence = .display,
        encode: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget, ComputeEffectSession) throws(DomainError<MetalPipelineReason>) -> Void)
}

public protocol SurfaceEffect: Equatable, Sendable {
    var drivers: EffectDriver { get }
    var authoredColors: Set<Color> { get }
    var degradesOnReduceTransparency: Bool { get }
    func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass]
}

public protocol InlineSurfaceEffect: SurfaceEffect { func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass }

public protocol ComputeEffect: Equatable, Sendable {
    func encode(source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>)
}

internal protocol FiniteSurfaceEffect: SurfaceEffect { func animationWindows(in size: CGSize, budget: EffectBudget) -> [Range<Double>]? }

extension SurfaceEffect {
    public var drivers: EffectDriver { [] }
    public var authoredColors: Set<Color> { [] }
    public var degradesOnReduceTransparency: Bool { false }

    fileprivate func matches(_ other: any SurfaceEffect) -> Bool { self == other as? Self }
}

extension InlineSurfaceEffect { public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] { [.inline { size in inlinePass(in: size, context: context, budget: budget) }] } }

// --- [MODELS] --------------------------------------------------------------------------

internal struct ResolvedEffectPass: Identifiable, Sendable {
    struct ID: Hashable, Sendable {
        let effect: ObjectIdentifier
        let occurrence: Int
        let passIndex: Int
    }

    let id: ID
    let pass: EffectPass
    let isEnabled: Bool
}

@resultBuilder public struct EffectChain: SurfaceEffect {
    private let effects: [any SurfaceEffect]
    private let identities: [(type: ObjectIdentifier, occurrence: Int)]

    public var drivers: EffectDriver { drivers(reducesTransparency: false) }
    public var authoredColors: Set<Color> { Set(effects.lazy.flatMap(\.authoredColors)) }

    public var degradesOnReduceTransparency: Bool { effects.contains(where: \.degradesOnReduceTransparency) }

    internal func drivers(reducesTransparency: Bool) -> EffectDriver { EffectDriver(effects.lazy.filter { effect in !reducesTransparency || !effect.degradesOnReduceTransparency }.map(\.drivers)) }

    internal func animationWindows(in size: CGSize, budget: EffectBudget, reducesTransparency: Bool) -> [Range<Double>]? {
        let animated = effects.filter { $0.drivers.contains(.clock) && (!reducesTransparency || !$0.degradesOnReduceTransparency) }
        let windows = animated.compactMap { ($0 as? any FiniteSurfaceEffect)?.animationWindows(in: size, budget: budget) }
        return windows.count == animated.count ? windows.flatMap(\.self) : nil
    }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        budget.permitsShaders ? Array(effects.lazy.filter { !context.reduceTransparency || !$0.degradesOnReduceTransparency }.flatMap { $0.passes(context: context, budget: budget) }) : []
    }

    internal func resolvedPasses(context: EffectContext, budget: EffectBudget) -> [ResolvedEffectPass] {
        zip(effects, identities).flatMap { effect, identity in
            let enabled = budget.permitsShaders && !(context.reduceTransparency && effect.degradesOnReduceTransparency)
            return effect.passes(context: context, budget: budget).enumerated().map { offset, pass in
                ResolvedEffectPass(id: .init(effect: identity.type, occurrence: identity.occurrence, passIndex: offset), pass: pass, isEnabled: enabled)
            }
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.effects.elementsEqual(rhs.effects) { lhs, rhs in lhs.matches(rhs) } }

    // --- [BUILDING]

    private init(effects: [any SurfaceEffect]) {
        self.effects = effects
        let types = effects.map { ObjectIdentifier(type(of: $0)) }
        let byType = Dictionary(grouping: types.indices) { types[$0] }
        let occurrences = Dictionary(uniqueKeysWithValues: byType.values.flatMap { $0.enumerated().map { ($0.element, $0.offset) } })
        identities = types.enumerated().map { ($0.element, occurrences[$0.offset, default: 0]) }
    }

    public static func buildExpression(_ chain: Self) -> Self { chain }

    public static func buildExpression(_ effect: some SurfaceEffect) -> Self { effect as? Self ?? Self(effects: [effect]) }

    public static func buildBlock(_ chains: Self...) -> Self { buildArray(chains) }

    public static func buildArray(_ chains: [Self]) -> Self { Self(effects: chains.flatMap(\.effects)) }

    public static func buildOptional(_ chain: Self?) -> Self { chain ?? buildBlock() }

    public static func buildEither(first chain: Self) -> Self { chain }

    public static func buildEither(second chain: Self) -> Self { chain }

    public static func buildLimitedAvailability(_ chain: Self) -> Self { chain }
}

public struct ShaderEffect: InlineSurfaceEffect {
    public enum Kind: Equatable, Sendable {
        case color
        case distortion(maxSampleOffset: CGSize)
        case layer(maxSampleOffset: CGSize)
    }

    public enum Argument: Equatable, Sendable {
        case value(Shader.Argument)
        case theme(any KeyPath<ThemeUniforms, SIMD4<Float>> & Sendable)
        case time
        case pointer
        case pixelLength

        fileprivate func shaderArgument(context: EffectContext) -> Shader.Argument {
            switch self {
            case .value(let argument): argument
            case .theme(let token): .color(context.themeColor(token))
            case .time: .float(context.time)
            case .pointer: .float2(context.interaction.normalizedLocation)
            case .pixelLength: .float(context.pixelLength)
            }
        }
    }

    private let function: ShaderFunction
    private let kind: Kind
    private let arguments: [Argument]

    public init(_ function: ShaderFunction, kind: Kind = .color, arguments: [Argument] = []) {
        self.function = function
        self.kind = kind
        self.arguments = arguments
    }

    public var drivers: EffectDriver {
        EffectDriver(
            arguments.map { argument in
                switch argument {
                case .time: .clock
                case .pointer: [.hover, .drag]
                case .value, .theme, .pixelLength: []
                }
            })
    }

    public func inlinePass(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> InlinePass {
        let shader = Shader(function: function, arguments: arguments.map { argument in argument.shaderArgument(context: context) })
        return switch kind {
        case .color: .color(shader)
        case .distortion(let offset): .distortion(shader, maxSampleOffset: offset)
        case .layer(let offset): .layer(shader, maxSampleOffset: offset)
        }
    }
}

extension SurfaceEffect where Self == ShaderEffect {
    public static func shader(_ function: String, bundle: Bundle, _ arguments: ShaderEffect.Argument..., kind: ShaderEffect.Kind = .color) -> Self {
        Self(ShaderFunction(library: .bundle(bundle), name: function), kind: kind, arguments: arguments)
    }
}

public struct SurfaceMotionEffect<Input: Equatable & Sendable>: MotionEffect {
    public let input: Input
    public let kind: MotionEffectKind
    public let requiresSpatialMotion: Bool
    private let build: @Sendable (Input, MotionEffectPhase) -> EffectChain

    public init(input: Input, kind: MotionEffectKind = .conditional, requiresSpatialMotion: Bool = false, @EffectChain build: @escaping @Sendable (Input, MotionEffectPhase) -> EffectChain) {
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
        let (shader, reach, usage) = pass.configuration
        return colorEffect(shader, isEnabled: isEnabled && usage == .colorEffect).distortionEffect(shader, maxSampleOffset: reach, isEnabled: isEnabled && usage == .distortionEffect).layerEffect(
            shader, maxSampleOffset: reach, isEnabled: isEnabled && usage == .layerEffect)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct EffectPassModifier: ViewModifier {
    let passes: [ResolvedEffectPass]
    let isEnabled: Bool

    func body(content: Content) -> some View {
        let inline = passes.compactMap { pass in
            switch pass.pass {
            case .inline(let resolve): Optional((resolve, isEnabled && pass.isEnabled))
            case .surface: nil
            }
        }
        content.modifier(InlinePassModifier(passes: inline[...], groupsSource: true)).background { surfaces(.background) }.overlay { surfaces(.overlay).allowsHitTesting(false) }
    }

    private func surfaces(_ placement: EffectPass.Placement) -> some View {
        let layers = passes.compactMap { pass in
            switch pass.pass {
            case .surface(placement, let configuration, let cadence, let encode):
                Optional((id: pass.id, configuration: configuration, cadence: cadence, encode: encode, enabled: isEnabled && pass.isEnabled))
            case .inline, .surface: nil
            }
        }
        return ZStack {
            ForEach(layers, id: \.id) { layer in
                ProceduralSurface(configuration: layer.configuration, cadence: layer.cadence, encode: layer.encode).renderActivity(layer.enabled ? .active : .paused).opacity(layer.enabled ? 1 : 0)
            }
        }
    }
}

private struct ProceduralSurface: View {
    @MainActor private final class Storage {
        private var active: (queue: any MTL4CommandQueue, session: ComputeEffectSession)?

        func session(on queue: any MTL4CommandQueue) -> ComputeEffectSession {
            switch active {
            case let (bound, session)? where bound === queue: session
            default: makeSession(on: queue)
            }
        }

        private func makeSession(on queue: any MTL4CommandQueue) -> ComputeEffectSession {
            let session = ComputeEffectSession(device: queue.device)
            active = (queue, session)
            return session
        }
    }

    @State private var storage = Storage()
    let configuration: MetalSurfaceConfiguration
    let cadence: EffectPass.Cadence
    let encode: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget, ComputeEffectSession) throws(DomainError<MetalPipelineReason>) -> Void

    var body: some View {
        let encoder: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(DomainError<MetalPipelineReason>) -> Void = {
            graph, drawable, size, time, context, budget in
            let session = storage.session(on: graph.commandQueue)
            try encode(&graph, drawable, size, time, context, budget, session)
        }
        return MetalSurface<EmptySurfaceState>(scheduling: cadence == .display ? .mainDisplayLink(encoder: encoder) : .onDemand(encoder: encoder), configuration: configuration)
    }
}

private struct InlinePassModifier: ViewModifier {
    let passes: ArraySlice<(@Sendable (CGSize) -> InlinePass, Bool)>
    let groupsSource: Bool

    func body(content: Content) -> some View {
        switch (passes.first, groupsSource) {
        case (let (pass, isEnabled)?, true):
            content.compositingGroup().visualEffect { [isEnabled] view, proxy in view.applying(isEnabled ? pass(proxy.size) : .disabled, isEnabled: isEnabled) }.modifier(
                Self(passes: passes.dropFirst(), groupsSource: false))
        case (let (pass, isEnabled)?, false):
            content.visualEffect { [isEnabled] view, proxy in view.applying(isEnabled ? pass(proxy.size) : .disabled, isEnabled: isEnabled) }.modifier(
                Self(passes: passes.dropFirst(), groupsSource: false))
        case (nil, _): content
        }
    }
}

private struct SurfaceMotionModifier: ViewModifier {
    let effect: EffectChain
    let isEnabled: Bool

    func body(content: Content) -> some View { content.surfaceEffect(isEnabled: isEnabled) { effect } }
}
