internal import Algorithms
internal import ConcurrencyExtras
public import CoreGraphics
internal import Encoding
public import Foundation
public import Imaging
public import Interface
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PASSES]

public enum InlinePass: Sendable {
    case color(Shader)
    case distortion(Shader, maxSampleOffset: CGSize, spread: CGSize? = nil)
    case layer(Shader, maxSampleOffset: CGSize, spread: CGSize? = nil)
    case gaussianBlur(radius: CGFloat)
    case unsupported(RenderingError)

    internal static let disabled = EffectDraw.unchanged.inline()

    internal var configuration: (shader: Shader, reach: CGSize, usage: Shader.UsageType)? {
        switch self {
        case .color(let shader): (shader, .zero, .colorEffect)
        case .distortion(let shader, let reach, _): (shader, reach, .distortionEffect)
        case .layer(let shader, let reach, _): (shader, reach, .layerEffect)
        case .gaussianBlur, .unsupported: nil
        }
    }

    internal var refusal: RenderingError? {
        switch self {
        case .unsupported(let refusal): refusal
        case .color, .distortion, .layer, .gaussianBlur: nil
        }
    }

    internal var spread: CGSize {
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

extension EffectPass {
    internal static func drawn(by effect: some ComputeEffect) -> Self {
        .surface(.overlay, configuration: .init(drawableAccess: .shaderReadWrite)) { textures, frame, graph throws(RenderingError) in try graph.encode(effect, textures, in: frame) }
    }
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

public protocol Effect: Ranged<EffectFrame>, Codable, Editable, Sendable {
    var drivers: EffectDriver { get }
    var authoredColors: [EffectColor] { get }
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

    func sourceTime(at time: Double) -> Double
    func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError)
}

internal protocol FiniteSurfaceEffect: SurfaceEffect { func animationWindows(in frame: EffectFrame) -> [Range<Double>]? }

extension Effect {
    public var drivers: EffectDriver { [] }
    public var authoredColors: [EffectColor] { [] }
    public var degradesOnReduceTransparency: Bool { false }
    public var withoutFlashes: Self { self }
    public var withoutTransparency: Self { self }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { [] }

    internal func settled(in context: EffectContext) -> Self { context.reduceTransparency ? withoutTransparency : self }

    internal func isEnabled(context: EffectContext, budget: EffectBudget) -> Bool { !(self is UnreadEffect) && budget.permitsShaders && !(context.reduceTransparency && degradesOnReduceTransparency) }
}

extension ComputeEffect {
    public var appliesLimit: Bool { false }

    public func sourceTime(at time: Double) -> Double { time }
}

extension SurfaceEffect {
    public var resolvesOverTime: Bool { false }

    fileprivate func matches(_ other: any SurfaceEffect) -> Bool { self == other as? Self }
}

extension InlineSurfaceEffect { public func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] { [.inline(inlinePass(in:))] } }

// --- [CHAINS]

@resultBuilder public struct EffectChain: SurfaceEffect {
    private let entries: [(effect: any SurfaceEffect, key: ResolvedEffectPass.EffectKey, occurrence: Int)]

    public init(@EffectChain _ build: () -> Self) { self = build() }

    public init(_ effect: some SurfaceEffect, id: some Hashable & Sendable) {
        let key = ConcurrencyExtras.AnyHashableSendable(id)
        self.init(Self.buildExpression(effect).entries.map { ($0.effect, .init(type: $0.key.type, scope: [key] + $0.key.scope)) })
    }

    private init(_ effects: [(effect: any SurfaceEffect, key: ResolvedEffectPass.EffectKey)]) {
        entries = effects.indexed().map { index, value in (value.effect, value.key, effects[..<index].count { earlier in earlier.key == value.key }) }
    }

    private func map(_ change: (any SurfaceEffect) -> any SurfaceEffect) -> Self { Self(entries.map { entry in (change(entry.effect), entry.key) }) }

    public var withoutFlashes: Self { map { effect in effect.withoutFlashes } }
    public var withoutTransparency: Self { map { effect in effect.withoutTransparency } }

    public var drivers: EffectDriver { EffectDriver(entries.lazy.map(\.effect.drivers)) }
    public var authoredColors: [EffectColor] { entries.flatMap(\.effect.authoredColors) }
    public var degradesOnReduceTransparency: Bool { entries.contains(where: \.effect.degradesOnReduceTransparency) }
    public var resolvesOverTime: Bool { entries.contains(where: \.effect.resolvesOverTime) }

    public var steps: [Self] { entries.indices.map { last in Self(entries.prefix(through: last).map { entry in (entry.effect, entry.key) }) } }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { entries.flatMap { entry in entry.effect.refusals(in: frame) } }

    private func active(in context: EffectContext, budget: EffectBudget) -> some Sequence<any SurfaceEffect> { entries.lazy.map(\.effect).filter { $0.isEnabled(context: context, budget: budget) } }

    internal func drivers(context: EffectContext, budget: EffectBudget) -> EffectDriver { EffectDriver(active(in: context, budget: budget).map(\.drivers)) }

    internal func animationWindows(in frame: EffectFrame) -> [Range<Double>]? {
        let animated = active(in: frame.context, budget: frame.budget).filter { effect in effect.drivers.contains(.clock) }
        let windows = animated.compactMap { effect in (effect as? any FiniteSurfaceEffect)?.animationWindows(in: frame) }
        return windows.count == animated.count ? windows.flatMap(\.self) : nil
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

    internal func inlinePasses(in frame: EffectFrame) -> [InlinePass] {
        resolvedPasses(context: frame.context, budget: frame.budget).compactMap { resolved in
            switch resolved.pass {
            case .inline(let draw): draw(frame)
            case .surface: nil
            }
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.entries.elementsEqual(rhs.entries) { lhs, rhs in lhs.key == rhs.key && lhs.effect.matches(rhs.effect) } }

    public static func buildExpression(_ chain: Self) -> Self { chain }

    public static func buildExpression(_ effect: some SurfaceEffect) -> Self { effect as? Self ?? Self([(effect, .init(type: ObjectIdentifier(type(of: effect)), scope: []))]) }

    public static func buildBlock(_ chains: Self...) -> Self { buildArray(chains) }

    public static func buildArray(_ chains: [Self]) -> Self { Self(chains.flatMap { $0.entries.map { ($0.effect, $0.key) } }) }

    public static func buildOptional(_ chain: Self?) -> Self { chain ?? buildBlock() }

    public static func buildEither(first chain: Self) -> Self { chain }

    public static func buildEither(second chain: Self) -> Self { chain }

    public static func buildLimitedAvailability(_ chain: Self) -> Self { chain }
}

extension EffectChain: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let parts = DesignParts.of(decoder.userInfo)
        parts.know(.effects)
        let stated = try JSONValue(from: decoder)
        self = .buildArray((stated.list ?? [stated]).map { entry in Self.read(entry, by: parts) })
    }

    private static func read(_ stated: JSONValue, by parts: DesignParts) -> Self {
        let effect = stated.effect(by: parts)
        let shown = effect as? any SurfaceEffect ?? UnreadEffect(stated, for: .refused(.init(.unfit, at: stated["effect"]?.text, stating: "This effect draws into a texture alone, and this chain lies on a view")))
        return stated["name"].map { name in Self(shown, id: name.text) } ?? .buildExpression(shown)
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let parts = DesignParts.of(encoder.userInfo)
        parts.know(.effects)
        try JSONValue.array(entries.map { entry throws(RenderingError) in try entry.effect.statement(named: entry.key.scope.first?.base as? String, by: parts) }).encode(to: encoder)
    }
}

public struct ImageEffectChain: ComputeEffect {
    private let effects: [any ComputeEffect]

    public init(@ListBuilder<any ComputeEffect> _ effects: () -> [any ComputeEffect]) { self.init(effects()) }

    public init(_ effects: [any ComputeEffect]) { self.effects = effects.flatMap { effect in (effect as? Self)?.effects ?? [effect] } }

    public var drivers: EffectDriver { EffectDriver(effects.lazy.map(\.drivers)) }
    public var authoredColors: [EffectColor] { effects.flatMap(\.authoredColors) }
    public var degradesOnReduceTransparency: Bool { effects.contains(where: \.degradesOnReduceTransparency) }
    public var withoutFlashes: Self { Self(effects.map { effect in effect.withoutFlashes }) }
    public var withoutTransparency: Self { Self(effects.map { effect in effect.withoutTransparency }) }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { effects.flatMap { effect in effect.refusals(in: frame) } }

    public func sourceTime(at time: Double) -> Double { Self.sourceTime(behind: effects, at: time) }

    private static func sourceTime(behind effects: some BidirectionalCollection<any ComputeEffect>, at time: Double) -> Double {
        effects.reversed().reduce(time) { time, effect in effect.sourceTime(at: time) }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try encode(textures, encodedAs: metal_pixel_encoding(space: frame.context.destination), in: frame, into: &graph)
    }

    public func encode(
        _ textures: EffectTextures, encodedAs sourceColor: metal_pixel_encoding, highlights: HighlightMapping? = nil, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) {
        let source = try textures.content()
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
            let working = frame.with { working in working.context.destination = frame.context.destination.linear }
            let firstEffect = prepare ? 1 : 0
            let lastEffect = firstEffect + active.count - 1
            try graph.encode(prepare ? ImagePresentation.copy(source, into: links[0], color: ImagePresentation.ColorMapping(from: sourceColor, to: workingColor)) : [])
            _ = try active.enumerated().map { index, entry throws(RenderingError) in
                let step = firstEffect + index
                let from = step == 0 ? source : links[(step - 1) % count]
                let to = step == lastEffect && !finish ? textures.destination : links[step % count]
                let pace = { @Sendable [later = effects.dropFirst(entry.offset + 1)] (time: Double) in Self.sourceTime(behind: later, at: time) }
                let held = textures.with { held in (held.source, held.destination, held.session) = (from, to, textures.session.instance(entry.offset).paced(pace)) }
                try graph.encode(entry.element, held, in: working.at(pace(working.context.time)))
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

extension ImageEffectChain: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let parts = DesignParts.of(decoder.userInfo)
        parts.know(.effects)
        let stated = try JSONValue(from: decoder)
        self.init(
            (stated.list ?? [stated]).map { entry in
                entry.effect(by: parts) as? any ComputeEffect ?? UnreadEffect(entry, for: .refused(.init(.unfit, at: entry["effect"]?.text, stating: "This effect draws on a view alone, and this chain draws into a texture")))
            })
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let parts = DesignParts.of(encoder.userInfo)
        parts.know(.effects)
        try JSONValue.array(effects.map { effect throws(RenderingError) in try effect.statement(by: parts) }).encode(to: encoder)
    }
}

extension EffectChain: ComputeEffect {
    public func sourceTime(at time: Double) -> Double { ImageEffectChain(entries.compactMap { entry in entry.effect as? any ComputeEffect }).sourceTime(at: time) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let drawn = try entries.map { entry throws(RenderingError) -> any ComputeEffect in
            switch entry.effect as? any ComputeEffect {
            case let effect?: effect
            case nil: throw .refused(.init(.unfit, at: String(describing: type(of: entry.effect)), stating: "This effect draws on a view alone, and a texture takes a ComputeEffect"))
            }
        }
        try ImageEffectChain(drawn).encode(textures, in: frame, into: &graph)
    }
}

extension PassGraph {
    public mutating func encode(_ stated: some ComputeEffect, _ textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) {
        let effect = stated.settled(in: frame.context)
        switch (effect.isEnabled(context: frame.context, budget: frame.budget), textures.source) {
        case (true, _): try looped(effect, textures, in: frame)
        case (false, let source?): try transferEffect(source, into: textures.destination, context: frame.context)
        case (false, nil): try renderPass(descriptor: .color(textures.destination, load: .clear), label: "Effects.Clear") { _ in }
        }
    }
}

// --- [REFUSALS]

extension RenderingError {
    public static let samplingExtent = Self.refused(.init(.unsupported, stating: "This effect reads farther than a layer of a view reaches. A texture has no such limit"))
    public static let distinctImages = Self.refused(.init(.unsupported, stating: "A view hands an effect one image, and this effect states several"))
    public static let textureInputs = Self.refused(.init(.unsupported, stating: "A view hands an effect no textures. State the picture as an image, or draw this effect into a texture"))
}

// --- [EFFECTS]

public struct ShaderEffect: InlineSurfaceEffect, UnkeptEffect {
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

public struct SurfaceKeyframeEffect<Input: Equatable & Sendable>: FiniteSurfaceEffect, UnkeptEffect {
    public let input: Input
    public let start: Double
    public let plays: Double
    public let drivers: EffectDriver
    public let authoredColors: [EffectColor]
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

    private func shown(at time: Double) -> EffectChain {
        let played = duration > 0 ? min(max((time - start) / duration, 0), plays) : 0
        let turn = played.truncatingRemainder(dividingBy: 1)
        return chain((played == plays && turn == 0 ? 1 : turn) * duration)
    }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] { shown(at: context.time).passes(context: context, budget: budget) }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { shown(at: frame.context.time).refusals(in: frame) }
}

extension SurfaceKeyframeEffect: ComputeEffect {
    public func sourceTime(at time: Double) -> Double { shown(at: time).sourceTime(at: time) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try graph.encode(shown(at: frame.context.time), textures, in: frame) }
}

extension SurfaceKeyframeEffect where Input == EmptyAnimatableData {
    public init<Value: Sendable>(
        initialValue: Value, start: Double = 0, plays: Double = .infinity, @EffectChain effects: @escaping @Sendable (Value) -> EffectChain,
        @KeyframesBuilder<Value> keyframes: @escaping @Sendable () -> some Keyframes<Value> & SendableMetatype
    ) { self.init(input: EmptyAnimatableData(), initialValue: initialValue, start: start, plays: plays, effects: effects) { _ in keyframes() } }
}
