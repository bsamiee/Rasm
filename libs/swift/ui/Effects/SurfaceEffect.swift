internal import ConcurrencyExtras
public import CoreGraphics
public import Interface
@unsafe @preconcurrency public import Metal
@unsafe @preconcurrency public import QuartzCore
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum InlinePass: Sendable {
    case color(Shader)
    case distortion(Shader, maxSampleOffset: CGSize)
    case layer(Shader, maxSampleOffset: CGSize)
    case gaussianBlur(radius: CGFloat)

    internal static let disabled = EffectDraw.unchanged.inline

    internal var configuration: (shader: Shader, reach: CGSize, usage: Shader.UsageType)? {
        switch self {
        case .color(let shader): (shader, .zero, .colorEffect)
        case .distortion(let shader, let reach): (shader, reach, .distortionEffect)
        case .layer(let shader, let reach): (shader, reach, .layerEffect)
        case .gaussianBlur: nil
        }
    }
}

public enum EffectPass: Sendable {
    public enum Placement: Hashable, Sendable {
        case background
        case overlay
    }

    public enum Cadence: Equatable, Sendable {
        case display
        case demand
    }

    case inline(@Sendable (CGSize) -> InlinePass)
    case surface(
        Placement = .background, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), cadence: Cadence = .display, pipelines: Set<EffectLibrary.Pipeline> = [],
        within: EffectLimit? = nil,
        encode: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget, ComputeEffectSession) throws(RenderingError) -> Void)
}

public protocol Effect: Sendable {
    var drivers: EffectDriver { get }
    var authoredColors: Set<Color> { get }
    var degradesOnReduceTransparency: Bool { get }
}

public protocol SurfaceEffect: Effect, Equatable { func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] }

public protocol InlineSurfaceEffect: SurfaceEffect { func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass }

public protocol ComputeEffect: Effect {
    func encode(source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError)
}

internal protocol FiniteSurfaceEffect: SurfaceEffect { func animationWindows(in size: CGSize, budget: EffectBudget) -> [Range<Double>]? }

extension Effect {
    public var drivers: EffectDriver { [] }
    public var authoredColors: Set<Color> { [] }
    public var degradesOnReduceTransparency: Bool { false }

    internal func isEnabled(context: EffectContext, budget: EffectBudget) -> Bool { budget.permitsShaders && !(context.reduceTransparency && degradesOnReduceTransparency) }
}

extension SurfaceEffect { fileprivate func matches(_ other: any SurfaceEffect) -> Bool { self == other as? Self } }

extension InlineSurfaceEffect { public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] { [.inline { size in inlinePass(in: size, context: context, budget: budget) }] } }

// --- [MODELS] --------------------------------------------------------------------------

internal struct ResolvedEffectPass: Identifiable, Sendable {
    struct EffectKey: Hashable, Sendable {
        let type: ObjectIdentifier
        let scope: [ConcurrencyExtras.AnyHashableSendable]
    }

    struct ID: Hashable, Sendable {
        let effect: EffectKey
        let occurrence: Int
        let passIndex: Int
    }

    let id: ID
    let pass: EffectPass
    let isEnabled: Bool
}

@resultBuilder public struct EffectChain: SurfaceEffect {
    private let entries: [(effect: any SurfaceEffect, key: ResolvedEffectPass.EffectKey, occurrence: Int)]

    public var drivers: EffectDriver { EffectDriver(entries.lazy.map(\.effect.drivers)) }
    public var authoredColors: Set<Color> { Set(entries.lazy.flatMap(\.effect.authoredColors)) }

    public var degradesOnReduceTransparency: Bool { entries.contains(where: \.effect.degradesOnReduceTransparency) }

    private func active(in context: EffectContext, budget: EffectBudget) -> some Sequence<any SurfaceEffect> { entries.lazy.map(\.effect).filter { $0.isEnabled(context: context, budget: budget) } }

    internal func drivers(context: EffectContext, budget: EffectBudget) -> EffectDriver { EffectDriver(active(in: context, budget: budget).map(\.drivers)) }

    internal func animationWindows(in size: CGSize, context: EffectContext, budget: EffectBudget) -> [Range<Double>]? {
        let animated = active(in: context, budget: budget).filter { $0.drivers.contains(.clock) }
        let windows = animated.compactMap { ($0 as? any FiniteSurfaceEffect)?.animationWindows(in: size, budget: budget) }
        return windows.count == animated.count ? windows.flatMap(\.self) : nil
    }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] { active(in: context, budget: budget).flatMap { $0.passes(context: context, budget: budget) } }

    internal func resolvedPasses(context: EffectContext, budget: EffectBudget) -> [ResolvedEffectPass] {
        entries.flatMap { effect, key, occurrence in
            let enabled = effect.isEnabled(context: context, budget: budget)
            return effect.passes(context: context, budget: budget).enumerated().map { offset, pass in
                ResolvedEffectPass(id: .init(effect: key, occurrence: occurrence, passIndex: offset), pass: pass, isEnabled: enabled)
            }
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.entries.elementsEqual(rhs.entries) { lhs, rhs in lhs.key == rhs.key && lhs.effect.matches(rhs.effect) } }

    // --- [BUILDING]

    public init(_ effect: some SurfaceEffect, id: some Hashable & Sendable) {
        let key = ConcurrencyExtras.AnyHashableSendable(id)
        self.init(Self.buildExpression(effect).entries.map { ($0.effect, .init(type: $0.key.type, scope: [key] + $0.key.scope)) })
    }

    private init(_ effects: [(effect: any SurfaceEffect, key: ResolvedEffectPass.EffectKey)]) {
        let byKey = Dictionary(grouping: effects.indices) { effects[$0].key }
        let occurrences = Dictionary(uniqueKeysWithValues: byKey.values.flatMap { $0.enumerated().map { ($0.element, $0.offset) } })
        entries = effects.enumerated().map { offset, value in (value.effect, value.key, occurrences[offset, default: 0]) }
    }

    public static func buildExpression(_ chain: Self) -> Self { chain }

    public static func buildExpression(_ effect: some SurfaceEffect) -> Self { effect as? Self ?? Self([(effect, .init(type: ObjectIdentifier(type(of: effect)), scope: []))]) }

    public static func buildBlock(_ chains: Self...) -> Self { buildArray(chains) }

    public static func buildArray(_ chains: [Self]) -> Self { Self(chains.flatMap { $0.entries.map { ($0.effect, $0.key) } }) }

    public static func buildOptional(_ chain: Self?) -> Self { chain ?? buildBlock() }

    public static func buildEither(first chain: Self) -> Self { chain }

    public static func buildEither(second chain: Self) -> Self { chain }

    public static func buildLimitedAvailability(_ chain: Self) -> Self { chain }
}

@resultBuilder public struct ImageEffectChain: ComputeEffect {
    private let effects: [any ComputeEffect]

    public var drivers: EffectDriver { EffectDriver(effects.lazy.map(\.drivers)) }
    public var authoredColors: Set<Color> { Set(effects.lazy.flatMap(\.authoredColors)) }
    public var degradesOnReduceTransparency: Bool { effects.contains(where: \.degradesOnReduceTransparency) }

    public init(@ImageEffectChain _ build: () -> Self) { self = build() }

    private init(_ effects: [any ComputeEffect]) { self.effects = effects }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try encode(source: source, encodedAs: PixelEncoding(space: context.destination), destination: destination, context: context, budget: budget, session: session, into: &graph)
    }

    public func encode(
        source: any MTLTexture, encodedAs sourceColor: PixelEncoding, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession,
        highlights: HighlightMapping? = nil, into graph: inout PassGraph
    ) throws(RenderingError) {
        let active = effects.enumerated().filter { $0.element.isEnabled(context: context, budget: budget) }
        let finalColor = PixelEncoding(space: context.destination)
        let workingColor = PixelEncoding(space: context.destination.linear)
        let input = sourceColor.stored(in: source.pixelFormat)
        let output = finalColor.stored(in: destination.pixelFormat)
        let aliases = StorageIdentity.overlaps(source, destination)
        let renderOnly = destination.isFramebufferOnly || destination.usage.contains(.renderTarget) && !destination.usage.contains(.shaderWrite)
        try RenderingError.require(source.device === graph.commandQueue.device && destination.device === source.device && session.device === source.device, .sameDevice)
        try RenderingError.require(source.width == destination.width && source.height == destination.height, .matchingExtent)

        switch active.isEmpty {
        case true where source === destination && input.encoding == output.encoding && input.alpha == output.alpha && highlights == nil: return
        case true where source.canCopy(to: destination) && input.encoding == output.encoding && input.alpha == output.alpha && highlights == nil: try graph.encode(.copy(from: source, to: destination))
        case true where !aliases:
            let mapping = ImagePresentation.ColorMapping(from: sourceColor, to: finalColor, highlights: highlights)
            try graph.encode(Self.transfer(source, into: destination, color: mapping, renderOnly: renderOnly))
        default:
            let prepare = active.isEmpty || input.encoding != workingColor.encoding || input.alpha != workingColor.alpha
            let finish = active.isEmpty || output.encoding != workingColor.encoding || highlights != nil || renderOnly || aliases && !prepare && active.count == 1
            let count = min(active.count + (prepare ? 1 : 0) + (finish ? 1 : 0) - 1, 2)
            let width = destination.width
            let height = destination.height
            let format: MTLPixelFormat = destination.pixelFormat == .rgba32Float && destination.device.supports32BitFloatFiltering ? .rgba32Float : .rgba16Float
            let links: [any MTLTexture] =
                switch count {
                case 0: []
                default:
                    try session.resources(of: Self.self, for: (width, height, format, count), in: graph) { () throws(RenderingError) in
                        try (0..<count).map { index throws(RenderingError) in
                            try session.makeTexture(width: width, height: height, pixelFormat: format, label: "Effects.Chain.\(index)", usage: [.shaderRead, .shaderWrite, .renderTarget])
                        }
                    }
                }
            let working = context.withTime(context.time, destination: context.destination.linear)
            let firstEffect = prepare ? 1 : 0
            let lastEffect = firstEffect + active.count - 1
            if prepare {
                let mapping = ImagePresentation.ColorMapping(from: sourceColor, to: workingColor)
                try graph.encode(ImagePresentation.copy(source, into: links[0], color: mapping))
            }
            for (index, entry) in active.enumerated() {
                let step = firstEffect + index
                let from = step == 0 ? source : links[(step - 1) % count]
                let to = step == lastEffect && !finish ? destination : links[step % count]
                try entry.element.encode(source: from, destination: to, context: working, budget: budget, session: session.instance(entry.offset), into: &graph)
            }
            if finish {
                let mapping = ImagePresentation.ColorMapping(from: workingColor, to: finalColor, highlights: highlights)
                let resolved = links[max(0, lastEffect) % count]
                try graph.encode(Self.transfer(resolved, into: destination, color: mapping, renderOnly: renderOnly))
            }
        }
    }

    private static func transfer(_ source: any MTLTexture, into target: any MTLTexture, color: ImagePresentation.ColorMapping, renderOnly: Bool) throws(RenderingError) -> Pass {
        try renderOnly ? ImagePresentation(blend: .disabled).pass(source, into: target, color: color) : ImagePresentation.copy(source, into: target, color: color)
    }

    public static func buildExpression(_ effect: some ComputeEffect) -> Self { effect as? Self ?? Self([effect]) }

    public static func buildBlock(_ chains: Self...) -> Self { buildArray(chains) }

    public static func buildArray(_ chains: [Self]) -> Self { Self(chains.flatMap(\.effects)) }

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

public struct SurfaceKeyframeEffect<Input: Equatable & Sendable>: FiniteSurfaceEffect {
    public let input: Input
    public let start: Double
    public let plays: Double
    private let duration: Double
    private let chain: @Sendable (Double) -> EffectChain

    public init<Value: Sendable>(
        input: Input, initialValue: Value, start: Double = 0, plays: Double = .infinity, @EffectChain effects: @escaping @Sendable (Value) -> EffectChain,
        @KeyframesBuilder<Value> keyframes: @escaping @Sendable (Input) -> some Keyframes<Value> & SendableMetatype
    ) {
        let timeline: @Sendable () -> KeyframeTimeline<Value> = { KeyframeTimeline(initialValue: initialValue) { keyframes(input) } }
        self.input = input
        self.start = start
        self.plays = plays
        duration = timeline().duration
        chain = { time in effects(timeline().value(time: time)) }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { (lhs.input, lhs.start, lhs.plays, lhs.duration) == (rhs.input, rhs.start, rhs.plays, rhs.duration) }

    public var drivers: EffectDriver { chain(0).drivers.union(.clock) }
    public var authoredColors: Set<Color> { chain(0).authoredColors }
    public var degradesOnReduceTransparency: Bool { chain(0).degradesOnReduceTransparency }

    internal func animationWindows(in _: CGSize, budget _: EffectBudget) -> [Range<Double>]? {
        let end = start + duration * plays
        return end.isFinite && end >= start && !chain(0).drivers.contains(.clock) ? [start..<end] : nil
    }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        let played = duration > 0 ? min(max((context.time - start) / duration, 0), plays) : 0
        let turn = played.truncatingRemainder(dividingBy: 1)
        return chain((played == plays && turn == 0 ? 1 : turn) * duration).passes(context: context, budget: budget)
    }
}

extension SurfaceKeyframeEffect where Input == EmptyAnimatableData {
    public init<Value: Sendable>(
        initialValue: Value, start: Double = 0, plays: Double = .infinity, @EffectChain effects: @escaping @Sendable (Value) -> EffectChain,
        @KeyframesBuilder<Value> keyframes: @escaping @Sendable () -> some Keyframes<Value> & SendableMetatype
    ) { self.init(input: EmptyAnimatableData(), initialValue: initialValue, start: start, plays: plays, effects: effects) { _ in keyframes() } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VisualEffect {
    func applying(_ pass: InlinePass, isEnabled: Bool) -> some VisualEffect {
        let configuration = pass.configuration
        let (shader, reach, usage) = configuration ?? (EffectDraw.unchanged.shader, .zero, .colorEffect)
        let radius: CGFloat =
            switch pass {
            case .gaussianBlur(let radius) where isEnabled: radius
            case .gaussianBlur, .color, .distortion, .layer: 0
            }
        return colorEffect(shader, isEnabled: isEnabled && usage == .colorEffect && configuration != nil).distortionEffect(
            shader, maxSampleOffset: reach, isEnabled: isEnabled && usage == .distortionEffect
        ).layerEffect(shader, maxSampleOffset: reach, isEnabled: isEnabled && usage == .layerEffect).blur(radius: radius)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct EffectPassModifier: ViewModifier {
    let passes: [ResolvedEffectPass]
    let isEnabled: Bool
    let context: EffectContext
    let clock: SurfaceEffectClock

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
            case .surface(placement, let configuration, let cadence, let pipelines, let limit, let encode):
                Optional((id: pass.id, configuration: configuration, cadence: cadence, pipelines: pipelines, limit: limit, encode: encode, enabled: isEnabled && pass.isEnabled))
            case .inline, .surface: nil
            }
        }
        return ZStack {
            ForEach(layers, id: \.id) { layer in
                let surface = ProceduralSurface(configuration: layer.configuration, cadence: layer.cadence, pipelines: layer.pipelines, context: context, clock: clock, encode: layer.encode)
                    .renderActivity(layer.enabled ? .active : .paused).opacity(layer.enabled ? layer.limit?.mix ?? 1 : 0)
                switch layer.limit?.coverage {
                case nil: surface
                case let coverage?: surface.mask { Rectangle().visualEffect { [context] view, proxy in view.surfaceEffect(coverage, in: proxy, context: context) } }
                }
            }
        }
    }
}

private struct ProceduralSurface: View {
    @MainActor private final class Storage {
        private var active: (queue: any MTL4CommandQueue, session: ComputeEffectSession)?

        func session(for graph: borrowing PassGraph) -> ComputeEffectSession {
            let queue = graph.commandQueue
            switch active {
            case (let bound, let session)? where bound === queue: return session
            default:
                let session = ComputeEffectSession(device: queue.device)
                active = (queue, session)
                return session
            }
        }
    }

    @State private var storage = Storage()
    let configuration: MetalSurfaceConfiguration
    let cadence: EffectPass.Cadence
    let pipelines: Set<EffectLibrary.Pipeline>
    let context: EffectContext
    let clock: SurfaceEffectClock
    let encode: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget, ComputeEffectSession) throws(RenderingError) -> Void

    var body: some View {
        let encoder: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(RenderingError) -> Void = {
            graph, drawable, size, time, frame, budget in
            let session = storage.session(for: graph)
            let rendered = context.withTime(
                clock.time(at: frame.frameTiming?.presentationTimestamp ?? time), destination: frame.destination, frameTiming: frame.frameTiming, pixelLength: frame.pixelLength)
            try encode(&graph, drawable, size, time, rendered, budget, session)
        }
        return MetalSurface(configuration: configuration, cadence: cadence, pipelines: pipelines, encoder: encoder)
    }
}

private struct InlinePassModifier: ViewModifier {
    let passes: ArraySlice<(@Sendable (CGSize) -> InlinePass, Bool)>
    let groupsSource: Bool

    func body(content: Content) -> some View {
        switch (passes.first, groupsSource) {
        case ((let pass, let isEnabled)?, true):
            content.compositingGroup().visualEffect { [isEnabled] view, proxy in view.applying(isEnabled ? pass(proxy.size) : .disabled, isEnabled: isEnabled) }.modifier(
                Self(passes: passes.dropFirst(), groupsSource: false))
        case ((let pass, let isEnabled)?, false):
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
