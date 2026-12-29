internal import Algorithms
internal import ConcurrencyExtras
public import Containers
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

    static let disabled = EffectDraw.unchanged.inline()

    var configuration: (shader: Shader, reach: CGSize, usage: Shader.UsageType)? {
        switch self {
        case .color(let shader): (shader, .zero, .colorEffect)
        case .distortion(let shader, let reach, _): (shader, reach, .distortionEffect)
        case .layer(let shader, let reach, _): (shader, reach, .layerEffect)
        case .gaussianBlur, .unsupported: nil
        }
    }

    var refusal: RenderingError? {
        switch self {
        case .unsupported(let refusal): refusal
        case .color, .distortion, .layer, .gaussianBlur: nil
        }
    }

    var spread: CGSize {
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
    static func drawn(by effect: some ComputeEffect) -> Self {
        .surface(.overlay, configuration: .init(drawableAccess: .shaderReadWrite)) { textures, frame, graph throws(RenderingError) in try graph.encode(effect, textures, in: frame) }
    }
}

struct ResolvedEffectPass: Identifiable, Sendable {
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
    func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach
    func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError)
}

protocol LayerEffect: ComputeEffect {}

public protocol EffectGroup: Effect { var parts: [any Effect] { get } }

protocol FiniteSurfaceEffect: SurfaceEffect { func animationWindows(in frame: EffectFrame) -> [Range<Double>]? }

extension Effect {
    public var drivers: EffectDriver { [] }
    public var authoredColors: [EffectColor] { [] }
    public var degradesOnReduceTransparency: Bool { false }
    public var withoutFlashes: Self { self }
    public var withoutTransparency: Self { self }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { [] }

    func settled(in context: EffectContext) -> Self { context.reduceTransparency ? withoutTransparency : self }

    func isEnabled(context: EffectContext, budget: EffectBudget) -> Bool { !(self is UnreadEffect) && budget.permitsShaders && !(context.reduceTransparency && degradesOnReduceTransparency) }
}

extension ComputeEffect {
    public var appliesLimit: Bool { false }

    public func sourceTime(at time: Double) -> Double { time }

    public func reach(in _: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { .whole }
}

extension EffectGroup {
    public var drivers: EffectDriver { EffectDriver(parts.map { part in part.drivers }) }
    public var authoredColors: [EffectColor] { parts.flatMap { part in part.authoredColors } }
    public var degradesOnReduceTransparency: Bool { parts.contains { part in part.degradesOnReduceTransparency } }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { parts.flatMap { part in part.refusals(in: frame) } }
}

extension EffectGroup where Self: SurfaceEffect { public var resolvesOverTime: Bool { parts.contains { part in (part as? any SurfaceEffect)?.resolvesOverTime == true } } }

extension EffectGroup where Self: ComputeEffect { public func sourceTime(at time: Double) -> Double { parts.compactMap { part in part as? any ComputeEffect }.sourceTime(at: time) } }

extension SurfaceEffect {
    public var resolvesOverTime: Bool { false }

    fileprivate func matches(_ other: any SurfaceEffect) -> Bool { self == other as? Self }
}

extension InlineSurfaceEffect { public func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] { [.inline(inlinePass(in:))] } }

// --- [CHAINS]

@resultBuilder public struct EffectChain: SurfaceEffect, EffectGroup { private let entries: ArraySlice<(effect: any SurfaceEffect, key: ResolvedEffectPass.EffectKey, occurrence: Int)> }

extension EffectChain {
    public init(@EffectChain _ build: () -> Self) { self = build() }

    public init(_ effect: some SurfaceEffect, id: some Hashable & Sendable) {
        let scope = ConcurrencyExtras.AnyHashableSendable(id)
        self.init(
            entries: Self.buildExpression(effect).entries.map { entry in (entry.effect, ResolvedEffectPass.EffectKey(type: entry.key.type, scope: [scope] + entry.key.scope), entry.occurrence) }[...])
    }

    private func map(_ change: (any SurfaceEffect) -> any SurfaceEffect) -> Self { Self(entries: entries.map { entry in (change(entry.effect), entry.key, entry.occurrence) }[...]) }

    public var withoutFlashes: Self { map { effect in effect.withoutFlashes } }
    public var withoutTransparency: Self { map { effect in effect.withoutTransparency } }

    public var parts: [any Effect] { entries.map { entry in entry.effect } }
    public var steps: [Self] { entries.indices.map { last in Self(entries: entries[...last]) } }

    private func active(in context: EffectContext, budget: EffectBudget) -> some Sequence<any SurfaceEffect> { entries.lazy.map(\.effect).filter { $0.isEnabled(context: context, budget: budget) } }

    func drivers(context: EffectContext, budget: EffectBudget) -> EffectDriver { EffectDriver(active(in: context, budget: budget).map(\.drivers)) }

    func animationWindows(in frame: EffectFrame) -> [Range<Double>]? {
        let animated = active(in: frame.context, budget: frame.budget).filter { effect in effect.drivers.contains(.clock) }
        let windows = animated.compactMap { effect in (effect as? any FiniteSurfaceEffect)?.animationWindows(in: frame) }
        return windows.count == animated.count ? windows.flatMap(\.self) : nil
    }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] { active(in: context, budget: budget).flatMap { $0.passes(context: context, budget: budget) } }

    func resolvedPasses(context: EffectContext, budget: EffectBudget) -> [ResolvedEffectPass] {
        let frame = EffectFrame(size: .zero, context: context, budget: budget)
        return entries.flatMap { effect, key, occurrence in
            let enabled = effect.isEnabled(context: context, budget: budget)
            let clocked = effect.drivers.contains(.clock)
            return effect.passes(context: context, budget: budget).enumerated().map { offset, pass in
                ResolvedEffectPass(id: .init(effect: key, occurrence: occurrence, passIndex: offset), pass: pass, frame: frame, isEnabled: enabled, isClocked: clocked)
            }
        }
    }

    func inlinePasses(in frame: EffectFrame) -> [InlinePass] {
        resolvedPasses(context: frame.context, budget: frame.budget).compactMap { resolved in
            switch resolved.pass {
            case .inline(let draw): draw(frame)
            case .surface: nil
            }
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.entries.elementsEqual(rhs.entries) { lhs, rhs in lhs.key == rhs.key && lhs.effect.matches(rhs.effect) } }

    public static func buildExpression(_ chain: Self) -> Self { chain }

    public static func buildExpression(_ effect: some SurfaceEffect) -> Self { effect as? Self ?? Self(entries: [(effect, .init(type: ObjectIdentifier(type(of: effect)), scope: []), 0)]) }

    public static func buildBlock(_ chains: Self...) -> Self { buildArray(chains) }

    public static func buildArray(_ chains: [Self]) -> Self {
        var occurrences: [ResolvedEffectPass.EffectKey: Int] = [:]
        return Self(
            entries: chains.map(\.entries).joined().map { entry in
                let index = occurrences[entry.key, default: 0]
                occurrences[entry.key] = index + 1
                return (entry.effect, entry.key, index)
            }[...])
    }

    public static func buildOptional(_ chain: Self?) -> Self { chain ?? buildBlock() }

    public static func buildEither(first chain: Self) -> Self { chain }

    public static func buildEither(second chain: Self) -> Self { chain }

    public static func buildLimitedAvailability(_ chain: Self) -> Self { chain }
}

extension EffectChain: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let (stated, parts) = (try JSONValue(from: decoder), DesignParts.effects(decoder.userInfo))
        self = .buildArray(
            (stated.list ?? [stated]).map { entry in
                let effect: any SurfaceEffect = entry.effect(by: parts, else: "draws into a texture alone, and this chain lies on a view") { unread in unread }
                return entry["name"].map { name in Self(effect, id: name.text) } ?? .buildExpression(effect)
            })
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let parts = DesignParts.effects(encoder.userInfo)
        try JSONValue.array(entries.map { entry throws(RenderingError) in try entry.effect.statement(named: entry.key.scope.first?.base as? String, by: parts) }).encode(to: encoder)
    }
}

public struct ImageEffectChain: ComputeEffect, EffectGroup {
    private struct Stage: Sendable {
        let offset: Int
        let effect: any ComputeEffect
        let pace: @Sendable (Double) -> Double

        func frame(_ frame: EffectFrame) -> EffectFrame { frame.at(pace(frame.context.time)) }

        func session(_ session: ComputeEffectSession) -> ComputeEffectSession { session.instance(offset).paced(pace) }
    }

    private let effects: [any ComputeEffect]

    public init(@ListBuilder<any ComputeEffect> _ effects: () -> [any ComputeEffect]) { self.init(effects()) }

    public init(_ effects: [any ComputeEffect]) { self.effects = effects.flatMap { effect in (effect as? Self)?.effects ?? [effect] } }

    public var parts: [any Effect] { effects }
    public var withoutFlashes: Self { Self(effects.map { effect in effect.withoutFlashes }) }
    public var withoutTransparency: Self { Self(effects.map { effect in effect.withoutTransparency }) }

    private func stages(in frame: EffectFrame) -> [Stage] {
        effects.enumerated().filter { $0.element.isEnabled(context: frame.context, budget: frame.budget) }.map { offset, effect in
            Stage(offset: offset, effect: effect) { [later = effects.dropFirst(offset + 1)] time in later.sourceTime(at: time) }
        }
    }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        try stages(in: frame).map { stage throws(RenderingError) in try stage.effect.reach(in: stage.frame(frame)) }.reduce(PictureWindows.Reach.zero, +)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try encode(textures, encodedAs: shading_color_pixel(space: frame.context.destination), in: frame, into: &graph)
    }

    public func encode(
        _ textures: EffectTextures, encodedAs sourceColor: shading_color_pixel, highlights: HighlightMapping? = nil, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) {
        let source = try textures.content()
        let active = stages(in: frame)
        let finalColor = shading_color_pixel(space: frame.context.destination)
        let workingColor = shading_color_pixel(space: frame.context.destination.linear)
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
                    try textures.session.resources(of: Self.self, for: .init(width, height, format, count), in: graph) { allocator throws(RenderingError) in
                        try (0..<count).map { index throws(RenderingError) in
                            try allocator.texture(width: width, height: height, pixelFormat: format, label: "Effects.Chain.\(index)", usage: [.shaderRead, .shaderWrite, .renderTarget])
                        }
                    }
                }
            let working = frame.with { working in working.context.destination = frame.context.destination.linear }
            let firstEffect = prepare ? 1 : 0
            let lastEffect = firstEffect + active.count - 1
            try graph.encode(prepare ? ImagePresentation.copy(source, into: links[0], color: ImagePresentation.ColorMapping(from: sourceColor, to: workingColor)) : [])
            _ = try active.enumerated().map { index, stage throws(RenderingError) in
                let step = firstEffect + index
                let from = step == 0 ? source : links[(step - 1) % count]
                let to = step == lastEffect && !finish ? textures.destination : links[step % count]
                let held = textures.with { held in (held.source, held.destination, held.session) = (from, to, stage.session(textures.session)) }
                try graph.encode(stage.effect, held, in: stage.frame(working))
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

extension ImageEffectChain: SweptEffect {
    func sweeps(in frame: EffectFrame) throws(RenderingError) -> [EffectSweep] {
        let stages = stages(in: frame)
        let reaches = try stages.map { stage throws(RenderingError) in try stage.effect.reach(in: stage.frame(frame)) }
        return try zip(stages, reaches.reductions(PictureWindows.Reach.zero, +)).map { stage, before throws(RenderingError) in
            try stage.effect.swept(in: stage.frame(frame)).map { sweep in
                EffectSweep(reach: before + sweep.reach) { textures, frame, window, graph throws(RenderingError) in
                    let light = try textures.content()
                    let picture = try graph.effectTexture(like: light, format: light.pixelFormat.working, label: "Effects.Chain.Swept", usage: [.shaderRead, .shaderWrite, .renderTarget])
                    let working = frame.with { working in working.context.destination = frame.context.destination.linear }
                    let pace = { @Sendable (time: Double) in stage.effect.sourceTime(at: stage.pace(time)) }
                    try Self(Array(effects.prefix(stage.offset))).encode(
                        textures.with { held in (held.destination, held.session) = (picture, textures.session.paced(pace)) }, encodedAs: shading_color_pixel(space: frame.context.destination),
                        in: working.at(pace(working.context.time)), into: &graph)
                    try sweep.encode(
                        textures.with { held in (held.source, held.destination, held.session) = (picture, picture, stage.session(textures.session)) }, stage.frame(working), window, &graph)
                }
            }
        }.flatMap(\.self)
    }
}

extension ImageEffectChain: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let (stated, parts) = (try JSONValue(from: decoder), DesignParts.effects(decoder.userInfo))
        self.init((stated.list ?? [stated]).map { entry in entry.effect(by: parts, else: "draws on a view alone, and this chain draws into a texture") { unread in unread } })
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let parts = DesignParts.effects(encoder.userInfo)
        try JSONValue.array(effects.map { effect throws(RenderingError) in try effect.statement(by: parts) }).encode(to: encoder)
    }
}

extension EffectChain: ComputeEffect, SweptEffect {
    private func drawn() throws(RenderingError) -> ImageEffectChain {
        ImageEffectChain(
            try entries.map { entry throws(RenderingError) -> any ComputeEffect in
                switch entry.effect as? any ComputeEffect {
                case let effect?: effect
                case nil: throw .refused(.init(.unfit, at: String(describing: type(of: entry.effect)), stating: "This effect draws on a view alone, and a texture takes a ComputeEffect"))
                }
            })
    }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { try drawn().reach(in: frame) }

    func sweeps(in frame: EffectFrame) throws(RenderingError) -> [EffectSweep] { try drawn().sweeps(in: frame) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try drawn().encode(textures, in: frame, into: &graph) }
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

    func animationWindows(in _: EffectFrame) -> [Range<Double>]? {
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

extension SurfaceKeyframeEffect: ComputeEffect, SweptEffect {
    public func sourceTime(at time: Double) -> Double { shown(at: time).sourceTime(at: time) }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { try shown(at: frame.context.time).reach(in: frame) }

    func sweeps(in frame: EffectFrame) throws(RenderingError) -> [EffectSweep] { try shown(at: frame.context.time).sweeps(in: frame) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try graph.encode(shown(at: frame.context.time), textures, in: frame) }
}

extension SurfaceKeyframeEffect where Input == EmptyAnimatableData {
    public init<Value: Sendable>(
        initialValue: Value, start: Double = 0, plays: Double = .infinity, @EffectChain effects: @escaping @Sendable (Value) -> EffectChain,
        @KeyframesBuilder<Value> keyframes: @escaping @Sendable () -> some Keyframes<Value> & SendableMetatype
    ) { self.init(input: EmptyAnimatableData(), initialValue: initialValue, start: start, plays: plays, effects: effects) { _ in keyframes() } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension BidirectionalCollection where Element == any ComputeEffect {
    fileprivate func sourceTime(at time: Double) -> Double { reversed().reduce(time) { time, effect in effect.sourceTime(at: time) } }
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
