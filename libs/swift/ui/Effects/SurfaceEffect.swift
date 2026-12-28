internal import ConcurrencyExtras
public import CoreGraphics
public import Foundation
public import Imaging
public import Interface
@unsafe @preconcurrency internal import Metal
internal import QuartzCore
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PASSES]

public enum InlinePass: Sendable {
    public enum Requirement: Error, Equatable {
        case samplingExtent
        case distinctImages
        case textureInputs
        case refused(RenderingError)
    }

    case color(Shader)
    case distortion(Shader, maxSampleOffset: CGSize, spread: CGSize? = nil)
    case layer(Shader, maxSampleOffset: CGSize, spread: CGSize? = nil)
    case gaussianBlur(radius: CGFloat)
    case unsupported(Requirement)

    internal static let disabled = EffectDraw.unchanged.inline()

    internal var configuration: (shader: Shader, reach: CGSize, usage: Shader.UsageType)? {
        switch self {
        case .color(let shader): (shader, .zero, .colorEffect)
        case .distortion(let shader, let reach, _): (shader, reach, .distortionEffect)
        case .layer(let shader, let reach, _): (shader, reach, .layerEffect)
        case .gaussianBlur, .unsupported: nil
        }
    }

    fileprivate var spread: CGSize {
        switch self {
        case .distortion(_, let reach, let spread), .layer(_, let reach, let spread): spread ?? reach
        case .gaussianBlur(let radius): .square(Float(radius) * 3)
        case .color, .unsupported: .zero
        }
    }
}

public enum EffectPass: Sendable {
    public enum Placement: Hashable, Sendable {
        case background
        case overlay
    }

    public enum Cadence: Equatable, Hashable, Sendable {
        case display
        case demand
        case request(UUID?)

        func resolved(in budget: EffectBudget) -> Self { self == .display && budget.isPaused ? .demand : self }
    }

    case inline(@Sendable (EffectFrame) -> InlinePass)
    case surface(
        Placement = .background, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), cadence: Cadence = .display, pipelines: Set<EffectLibrary.Pipeline> = [],
        within: EffectLimit? = nil, encode: @MainActor @Sendable (EffectTextures, EffectFrame, inout PassGraph) throws(RenderingError) -> Void)
}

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
    let frame: EffectFrame
    let isEnabled: Bool
    let isClocked: Bool

    var isInline: Bool {
        switch pass {
        case .inline: true
        case .surface: false
        }
    }
}

// --- [PROTOCOLS]

public protocol Effect: Sendable {
    var drivers: EffectDriver { get }
    var authoredColors: Set<Color> { get }
    var degradesOnReduceTransparency: Bool { get }
    var withoutFlashes: Self { get }
    var withoutTransparency: Self { get }
}

public protocol SurfaceEffect: Effect, Equatable {
    var resolvesOverTime: Bool { get }

    func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass]
}

public protocol InlineSurfaceEffect: SurfaceEffect { func inlinePass(in frame: EffectFrame) -> InlinePass }

public protocol ComputeEffect: Effect {
    var appliesLimit: Bool { get }

    func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError)
}

internal protocol MaskedEffect: ComputeEffect {}

internal protocol FiniteSurfaceEffect: SurfaceEffect { func animationWindows(in frame: EffectFrame) -> [Range<Double>]? }

extension Effect {
    public var drivers: EffectDriver { [] }
    public var authoredColors: Set<Color> { [] }
    public var degradesOnReduceTransparency: Bool { false }

    public func with(_ edit: (inout Self) -> Void) -> Self {
        var copy = self
        edit(&copy)
        return copy
    }

    internal func isEnabled(context: EffectContext, budget: EffectBudget) -> Bool { budget.permitsShaders && !(context.reduceTransparency && degradesOnReduceTransparency) }
}

extension ComputeEffect { public var appliesLimit: Bool { false } }

extension SurfaceEffect {
    public var resolvesOverTime: Bool { false }

    fileprivate func matches(_ other: any SurfaceEffect) -> Bool { self == other as? Self }
}

extension InlineSurfaceEffect { public func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] { [.inline(inlinePass(in:))] } }

// --- [CHAINS]

@resultBuilder public struct EffectChain: SurfaceEffect {
    public struct Metadata: Equatable, Hashable, Sendable {
        public let drivers: EffectDriver
        public let reducedTransparencyDrivers: EffectDriver
        public let authoredColors: Set<Color>
        public let degradesOnReduceTransparency: Bool
        public let hasFiniteAnimations: Bool
        public let allClockEffectsAreFinite: Bool
        public let reducedTransparencyAllClockEffectsAreFinite: Bool
    }

    private let entries: [(effect: any SurfaceEffect, key: ResolvedEffectPass.EffectKey, occurrence: Int)]
    public let metadata: Metadata

    public init(@EffectChain _ build: () -> Self) { self = build() }

    public init(_ effect: some SurfaceEffect, id: some Hashable & Sendable) {
        let key = ConcurrencyExtras.AnyHashableSendable(id)
        self.init(Self.buildExpression(effect).entries.map { ($0.effect, .init(type: $0.key.type, scope: [key] + $0.key.scope)) })
    }

    private init(_ effects: [(effect: any SurfaceEffect, key: ResolvedEffectPass.EffectKey)]) {
        let byKey = Dictionary(grouping: effects.indices) { effects[$0].key }
        let occurrences = Dictionary(uniqueKeysWithValues: byKey.values.flatMap { $0.enumerated().map { ($0.element, $0.offset) } })
        entries = effects.enumerated().map { offset, value in (value.effect, value.key, occurrences[offset, default: 0]) }
        let allEffects = effects.map(\.effect)
        let reducedEffects = allEffects.filter { !$0.degradesOnReduceTransparency }
        let allClock = allEffects.filter { $0.drivers.contains(.clock) }
        let reducedClock = reducedEffects.filter { $0.drivers.contains(.clock) }
        metadata = Metadata(
            drivers: EffectDriver(allEffects.lazy.map(\.drivers)), reducedTransparencyDrivers: EffectDriver(reducedEffects.lazy.map(\.drivers)),
            authoredColors: Set(allEffects.lazy.flatMap(\.authoredColors)), degradesOnReduceTransparency: allEffects.contains(where: \.degradesOnReduceTransparency),
            hasFiniteAnimations: allEffects.contains { $0 is any FiniteSurfaceEffect }, allClockEffectsAreFinite: !allClock.isEmpty && allClock.allSatisfy { $0 is any FiniteSurfaceEffect },
            reducedTransparencyAllClockEffectsAreFinite: !reducedClock.isEmpty && reducedClock.allSatisfy { $0 is any FiniteSurfaceEffect })
    }

    func map(_ change: (any SurfaceEffect) -> any SurfaceEffect) -> Self { Self(entries.map { entry in (change(entry.effect), entry.key) }) }

    public var drivers: EffectDriver { metadata.drivers }
    public var authoredColors: Set<Color> { metadata.authoredColors }
    public var degradesOnReduceTransparency: Bool { metadata.degradesOnReduceTransparency }
    public var resolvesOverTime: Bool { entries.contains(where: \.effect.resolvesOverTime) }

    public var steps: [Self] { entries.indices.map { last in Self(entries.prefix(through: last).map { entry in (entry.effect, entry.key) }) } }

    private func active(in context: EffectContext, budget: EffectBudget) -> some Sequence<any SurfaceEffect> { entries.lazy.map(\.effect).filter { $0.isEnabled(context: context, budget: budget) } }

    internal func drivers(context: EffectContext, budget: EffectBudget) -> EffectDriver {
        switch (budget.permitsShaders, context.reduceTransparency) {
        case (false, _): []
        case (true, false): metadata.drivers
        case (true, true): metadata.reducedTransparencyDrivers
        }
    }

    internal func animationWindows(in frame: EffectFrame) -> [Range<Double>]? {
        let allFinite = frame.context.reduceTransparency ? metadata.reducedTransparencyAllClockEffectsAreFinite : metadata.allClockEffectsAreFinite
        switch (frame.budget.permitsShaders, allFinite) {
        case (false, _): return []
        case (true, false): return drivers(context: frame.context, budget: frame.budget).contains(.clock) ? nil : []
        case (true, true):
            let animated = active(in: frame.context, budget: frame.budget).filter { $0.drivers.contains(.clock) }
            let windows = animated.compactMap { ($0 as? any FiniteSurfaceEffect)?.animationWindows(in: frame) }
            return windows.count == animated.count ? windows.flatMap(\.self) : nil
        }
    }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] { active(in: context, budget: budget).flatMap { $0.passes(context: context, budget: budget) } }

    internal func resolvedPasses(context: EffectContext, budget: EffectBudget) -> [ResolvedEffectPass] {
        entries.flatMap { effect, key, occurrence in
            let enabled = effect.isEnabled(context: context, budget: budget)
            let clocked = effect.drivers.contains(.clock)
            let frame = EffectFrame(size: .zero, context: context, budget: budget)
            return effect.passes(context: context, budget: budget).enumerated().map { offset, pass in
                ResolvedEffectPass(id: .init(effect: key, occurrence: occurrence, passIndex: offset), pass: pass, frame: frame, isEnabled: enabled, isClocked: clocked)
            }
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.metadata == rhs.metadata && lhs.entries.elementsEqual(rhs.entries) { lhs, rhs in lhs.key == rhs.key && lhs.effect.matches(rhs.effect) } }

    public static func buildExpression(_ chain: Self) -> Self { chain }

    public static func buildExpression(_ effect: some SurfaceEffect) -> Self { effect as? Self ?? Self([(effect, .init(type: ObjectIdentifier(type(of: effect)), scope: []))]) }

    public static func buildBlock(_ chains: Self...) -> Self { buildArray(chains) }

    public static func buildArray(_ chains: [Self]) -> Self { Self(chains.flatMap { $0.entries.map { ($0.effect, $0.key) } }) }

    public static func buildOptional(_ chain: Self?) -> Self { chain ?? buildBlock() }

    public static func buildEither(first chain: Self) -> Self { chain }

    public static func buildEither(second chain: Self) -> Self { chain }

    public static func buildLimitedAvailability(_ chain: Self) -> Self { chain }
}

public struct ImageEffectChain: ComputeEffect, MaskedEffect {
    private let effects: [any ComputeEffect]
    public let drivers: EffectDriver
    public let authoredColors: Set<Color>
    public let degradesOnReduceTransparency: Bool

    public init(@ListBuilder<any ComputeEffect> _ effects: () -> [any ComputeEffect]) { self.init(effects()) }

    public init(_ effects: [any ComputeEffect]) {
        self.effects = effects.flatMap { effect in (effect as? Self)?.effects ?? [effect] }
        drivers = EffectDriver(effects.lazy.map(\.drivers))
        authoredColors = Set(effects.lazy.flatMap(\.authoredColors))
        degradesOnReduceTransparency = effects.contains(where: \.degradesOnReduceTransparency)
    }

    public var withoutFlashes: Self { Self(effects.map { effect in effect.withoutFlashes }) }
    public var withoutTransparency: Self { Self(effects.map { effect in effect.withoutTransparency }) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try encode(textures, encodedAs: metal_pixel_encoding(space: frame.context.destination), in: frame, into: &graph)
    }

    public func encode(
        _ textures: EffectTextures, encodedAs sourceColor: metal_pixel_encoding, highlights: HighlightMapping? = nil, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) {
        let source = try textures.unmasked.content()
        let active = effects.enumerated().filter { $0.element.isEnabled(context: frame.context, budget: frame.budget) }
        let finalColor = metal_pixel_encoding(space: frame.context.destination)
        let workingColor = metal_pixel_encoding(space: frame.context.destination.linear)
        let input = sourceColor.stored(in: source.pixelFormat)
        let output = finalColor.stored(in: textures.destination.pixelFormat)
        let aliases = StorageIdentity.overlaps(source, textures.destination)
        let renderOnly = textures.destination.isFramebufferOnly || textures.destination.usage.contains(.renderTarget) && !textures.destination.usage.contains(.shaderWrite)
        try RenderingError.require(source.device === graph.commandQueue.device && textures.destination.device === source.device && textures.session.device === source.device, .sameDevice)
        try textures.destination.requireExtent(of: [source])

        switch active.first {
        case nil where source === textures.destination && input.encoding == output.encoding && input.alpha == output.alpha && highlights == nil: return
        case nil where source.canCopy(to: textures.destination) && input.encoding == output.encoding && input.alpha == output.alpha && highlights == nil:
            try graph.encode(.copy(from: source, to: textures.destination))
        case nil where !aliases:
            let mapping = ImagePresentation.ColorMapping(from: sourceColor, to: finalColor, highlights: highlights)
            try graph.encode(Self.transfer(source, into: textures.destination, color: mapping, renderOnly: renderOnly))
        default:
            let prepare = active.isEmpty || input.encoding != workingColor.encoding || input.alpha != workingColor.alpha
            let finish = active.isEmpty || output.encoding != workingColor.encoding || highlights != nil || renderOnly || aliases && !prepare && active.count == 1
            let count = min(active.count + (prepare ? 1 : 0) + (finish ? 1 : 0) - 1, 2)
            let width = textures.destination.width
            let height = textures.destination.height
            let format = textures.destination.device.supports32BitFloatFiltering ? textures.destination.pixelFormat.working : .rgba16Float
            let links: [any MTLTexture] =
                switch count {
                case 0: []
                default:
                    try textures.session.resources(of: Self.self, for: (width, height, format, count), in: graph) { allocator throws(RenderingError) in
                        try (0..<count).map { index throws(RenderingError) in
                            try allocator.texture(width: width, height: height, pixelFormat: format, label: "Effects.Chain.\(index)", usage: [.shaderRead, .shaderWrite, .renderTarget])
                        }
                    }
                }
            let working = frame.context.withTime(frame.context.time, destination: frame.context.destination.linear)
            let firstEffect = prepare ? 1 : 0
            let lastEffect = firstEffect + active.count - 1
            try graph.encode(prepare ? ImagePresentation.copy(source, into: links[0], color: ImagePresentation.ColorMapping(from: sourceColor, to: workingColor)) : [])
            _ = try active.enumerated().map { index, entry throws(RenderingError) in
                let step = firstEffect + index
                let from = step == 0 ? source : links[(step - 1) % count]
                let to = step == lastEffect && !finish ? textures.destination : links[step % count]
                let held = EffectTextures(source: from, picture: textures.picture, mask: textures.mask, destination: to, session: textures.session.instance(entry.offset))
                try graph.encode(entry.element, held, in: frame.with(context: working))
            }
            let completion =
                finish
                ? try Self.transfer(
                    links[max(0, lastEffect) % count], into: textures.destination, color: ImagePresentation.ColorMapping(from: workingColor, to: finalColor, highlights: highlights),
                    renderOnly: renderOnly) : []
            try graph.encode(completion)
        }
    }

    private static func transfer(_ source: any MTLTexture, into target: any MTLTexture, color: ImagePresentation.ColorMapping, renderOnly: Bool) throws(RenderingError) -> [Pass] {
        try renderOnly ? ImagePresentation(blend: .disabled).passes(source, into: target, color: color) : ImagePresentation.copy(source, into: target, color: color)
    }
}

extension EffectChain: ComputeEffect, MaskedEffect {
    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let drawn = entries.compactMap { entry in entry.effect as? any ComputeEffect }
        try RenderingError.require(drawn.count == entries.count, .effectCase)
        try ImageEffectChain(drawn).encode(textures, in: frame, into: &graph)
    }
}

extension PassGraph {
    public mutating func encode(_ stated: some ComputeEffect, _ textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) {
        let effect = stated.settled(in: frame.context)
        switch (effect.isEnabled(context: frame.context, budget: frame.budget), textures.source, textures.mask == nil || effect is any MaskedEffect) {
        case (false, let source?, _): try transferEffect(source, into: textures.destination, context: frame.context)
        case (false, nil, _): try renderPass(descriptor: .color(textures.destination, load: .clear), label: "Effects.Clear") { _ in }
        case (true, _, true): try effect.encode(textures, in: frame, into: &self)
        case (true, _, false): try Limited(base: effect, limit: EffectLimit()).encode(textures, in: frame, into: &self)
        }
    }
}

// --- [EFFECTS]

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
            case .pointer: .float2(context.interaction.location().x, context.interaction.location().y)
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

    public func inlinePass(in frame: EffectFrame) -> InlinePass {
        let shader = Shader(function: function, arguments: arguments.map { argument in argument.shaderArgument(context: frame.context) })
        return switch kind {
        case .color: .color(shader)
        case .distortion(let offset): .distortion(shader, maxSampleOffset: offset)
        case .layer(let offset): .layer(shader, maxSampleOffset: offset)
        }
    }
}

public struct SurfaceKeyframeEffect<Input: Equatable & Sendable>: FiniteSurfaceEffect {
    public let input: Input
    public let start: Double
    public let plays: Double
    public let drivers: EffectDriver
    public let authoredColors: Set<Color>
    public let degradesOnReduceTransparency: Bool
    private let duration: Double
    private let initialHasClockDriver: Bool
    private var chain: @Sendable (Double) -> EffectChain

    public init<Value: Sendable>(
        input: Input, initialValue: Value, start: Double = 0, plays: Double = .infinity, @EffectChain effects: @escaping @Sendable (Value) -> EffectChain,
        @KeyframesBuilder<Value> keyframes: @escaping @Sendable (Input) -> some Keyframes<Value> & SendableMetatype
    ) {
        let timeline: @Sendable () -> KeyframeTimeline<Value> = { KeyframeTimeline(initialValue: initialValue) { keyframes(input) } }
        let initial = timeline()
        let baseline = effects(initial.value(time: 0))
        self.input = input
        self.start = start
        self.plays = plays
        duration = initial.duration
        initialHasClockDriver = baseline.drivers.contains(.clock)
        drivers = baseline.drivers.union(.clock)
        authoredColors = baseline.authoredColors
        degradesOnReduceTransparency = baseline.degradesOnReduceTransparency
        chain = { time in effects(timeline().value(time: time)) }
    }

    public var resolvesOverTime: Bool { true }

    public static func == (lhs: Self, rhs: Self) -> Bool { (lhs.input, lhs.start, lhs.plays, lhs.duration) == (rhs.input, rhs.start, rhs.plays, rhs.duration) }

    public var withoutFlashes: Self {
        var steady = self
        steady.chain = { [chain] time in chain(time).withoutFlashes }
        return steady
    }

    public var withoutTransparency: Self {
        var solid = self
        solid.chain = { [chain] time in chain(time).withoutTransparency }
        return solid
    }

    internal func animationWindows(in _: EffectFrame) -> [Range<Double>]? {
        let end = start + duration * plays
        return end.isFinite && end >= start && !initialHasClockDriver ? [start..<end] : nil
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

// --- [RENDERING]

@Animatable struct InlineEffects: ViewModifier {
    var interaction: SurfaceInteraction
    let isEnabled: Bool
    let slots: Int
    let resolve: (SurfaceInteraction) -> [ResolvedEffectPass]

    func body(content: Content) -> some View {
        let steps = resolve(interaction).compactMap { pass -> InlineSteps.Step? in
            switch pass.pass {
            case .inline(let draw): .init(draw: isEnabled && pass.isEnabled ? draw : nil, frame: pass.frame)
            case .surface: nil
            }
        }
        let empty = InlineSteps.Step(draw: nil, frame: EffectFrame(size: .zero))
        content.modifier(InlinePassModifier(steps: InlineSteps(steps + repeatElement(empty, count: max(0, slots - steps.count))), index: 0))
    }
}

struct EffectSurfaces: View {
    let placement: EffectPass.Placement
    let chain: EffectChain
    let isEnabled: Bool
    let context: EffectContext
    let clock: SurfaceEffectClock
    let budget: EffectBudget
    let origin: CGPoint
    let isTicking: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: budget.activity.frameInterval, paused: !(isTicking && chain.resolvesOverTime))) { _ in
            layers(in: isTicking && chain.resolvesOverTime ? context.withTime(clock.time(at: CACurrentMediaTime())) : context)
        }
    }

    private func layers(in context: EffectContext) -> some View {
        let layers = chain.resolvedPasses(context: context, budget: budget).compactMap { pass in
            switch pass.pass {
            case .surface(placement, let configuration, let cadence, let pipelines, let limit, let encode):
                Optional(
                    (
                        id: pass.id, configuration: configuration, cadence: pass.isClocked && !isTicking && cadence == .display ? EffectPass.Cadence.demand : cadence, pipelines: pipelines,
                        limit: limit, encode: encode, enabled: isEnabled && pass.isEnabled
                    ))
            case .inline, .surface: nil
            }
        }
        return ZStack {
            ForEach(layers, id: \.id) { layer in
                let surface = ProceduralSurface(
                    id: layer.id, chain: chain, configuration: layer.configuration, cadence: layer.cadence, pipelines: layer.pipelines, context: context, clock: clock, origin: origin,
                    encode: layer.encode
                ).environment(\.showsSurfaces, layer.enabled).opacity(layer.enabled ? layer.limit?.mix ?? 1 : 0)
                switch layer.limit?.coverage {
                case nil: surface
                case let coverage?:
                    surface.mask {
                        ZStack {
                            Rectangle().opacity(layer.limit?.least ?? 0)
                            Rectangle().visualEffect { [context] view, proxy in view.surfaceEffect(coverage, in: proxy, context: context) }
                        }
                    }
                }
            }
        }
    }
}

private struct ProceduralSurfaceState: Equatable, Sendable {
    let passID: ResolvedEffectPass.ID
    let chain: EffectChain
    let content: EffectContext.ContentIdentity
    let interaction: SurfaceInteraction
    let origin: CGPoint
    let staticTime: Double?
}

private struct ProceduralSurface: View {
    let id: ResolvedEffectPass.ID
    let chain: EffectChain
    let configuration: MetalSurfaceConfiguration
    let cadence: EffectPass.Cadence
    let pipelines: Set<EffectLibrary.Pipeline>
    let context: EffectContext
    let clock: SurfaceEffectClock
    let origin: CGPoint
    let encode: @MainActor @Sendable (EffectTextures, EffectFrame, inout PassGraph) throws(RenderingError) -> Void

    var body: some View {
        let liveClock = clock.isRunning && cadence == .display
        let state = ProceduralSurfaceState(passID: id, chain: chain, content: context.contentIdentity, interaction: context.interaction, origin: origin, staticTime: liveClock ? nil : context.time)
        let program: MetalSurfaceProgram<ProceduralSurfaceState> = .main(
            .session { graph, drawable, _, time, surfaceState, live, budget, session throws(RenderingError) in
                let renderedTime = liveClock ? clock.time(at: live.frameTiming?.presentationTimestamp ?? time) : (surfaceState.staticTime ?? live.time)
                let rendered = context.withTime(renderedTime, destination: live.destination, frameTiming: live.frameTiming, pixelLength: live.pixelLength, headroom: live.headroom)
                try encode(
                    EffectTextures(destination: drawable.texture, session: session),
                    EffectFrame(bounds: CGRect(origin: surfaceState.origin, size: rendered.size(of: drawable.texture)), context: rendered, budget: budget), &graph)
            })
        MetalSurface(MetalSurfaceContent(state: state, program: program, cadence: cadence), configuration: configuration, pipelines: pipelines)
    }
}

private final class InlineSteps: Sendable {
    struct Step: Sendable {
        let draw: (@Sendable (EffectFrame) -> InlinePass)?
        let frame: EffectFrame
    }

    let steps: [Step]
    private let drawn = Mutex<(bounds: CGRect, passes: [InlinePass])?>(nil)

    init(_ steps: [Step]) { self.steps = steps }

    func pass(_ index: Int, over bounds: CGRect) -> InlinePass {
        switch drawn.withLock(\.self) {
        case let held? where held.bounds == bounds: return held.passes[index]
        case .some, nil:
            let passes = passes(over: bounds)
            drawn.withLock { held in held = (bounds, passes) }
            return passes[index]
        }
    }

    private func passes(over bounds: CGRect) -> [InlinePass] {
        let first: (pass: InlinePass, canvas: CGRect) = (.disabled, bounds)
        return steps.reductions(first) { last, step in
            var frame = step.frame
            (frame.bounds, frame.canvas) = (bounds, last.canvas)
            let pass = step.draw?(frame) ?? .disabled
            return (pass, last.canvas.union(bounds.insetBy(dx: -pass.spread.width, dy: -pass.spread.height)))
        }.dropFirst().map(\.pass)
    }
}

private struct InlinePassModifier: ViewModifier {
    @Environment(\.sceneLighting?.space) private var space
    let steps: InlineSteps
    let index: Int

    func body(content: Content) -> some View {
        switch index {
        case steps.steps.count...: content
        case 0: drawn(content.compositingGroup())
        default: drawn(content)
        }
    }

    private func drawn(_ content: some View) -> some View {
        content.visualEffect { [steps, index, space] view, proxy in view.applying(steps.pass(index, over: proxy.bounds(lit: space)), isEnabled: steps.steps[index].draw != nil) }.modifier(
            Self(steps: steps, index: index + 1))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VisualEffect {
    func applying(_ pass: InlinePass, isEnabled: Bool) -> some VisualEffect {
        let configuration = pass.configuration
        let (shader, reach, usage) = configuration ?? (EffectDraw.plain, .zero, .colorEffect)
        let radius: CGFloat =
            switch pass {
            case .gaussianBlur(let radius) where isEnabled: radius
            case .gaussianBlur, .color, .distortion, .layer, .unsupported: 0
            }
        return colorEffect(shader, isEnabled: isEnabled && usage == .colorEffect && configuration != nil).distortionEffect(
            shader, maxSampleOffset: reach, isEnabled: isEnabled && usage == .distortionEffect
        ).layerEffect(shader, maxSampleOffset: reach, isEnabled: isEnabled && usage == .layerEffect).blur(radius: radius)
    }
}
