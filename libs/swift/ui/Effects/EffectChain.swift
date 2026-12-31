internal import Algorithms
internal import Containers
internal import CoreGraphics
internal import Encoding
public import Imaging
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

// --- [VIEWS]

@resultBuilder public struct EffectChain: SurfaceEffect, EffectGroup {
    struct Key: Hashable, Sendable {
        let type: ObjectIdentifier
        var scope = ComputeEffectSession.Identity.root
        var occurrence = 0
    }

    fileprivate struct Entry: Sendable {
        var effect: any SurfaceEffect
        var key: Key
        var name: String?
        var recipe: (any SurfaceEffect)?
    }

    fileprivate let entries: ArraySlice<Entry>
}

extension EffectChain {
    public init(@EffectChain _ build: () -> Self) { self = build() }

    public init(_ effect: some SurfaceEffect, id: some Hashable & Sendable) {
        self = Self.buildExpression(effect).mapping { entry in
            entry.key.scope = ComputeEffectSession.Identity(id).appending(entry.key.scope)
            entry.name = id as? String ?? entry.name
        }
    }

    public var withoutFlashes: Self { mapping { entry in entry.effect = entry.effect.withoutFlashes } }
    public var withoutTransparency: Self { mapping { entry in entry.effect = entry.effect.withoutTransparency } }
    public var parts: [any Effect] { entries.map(\.effect) }
    public var steps: [Self] { entries.indices.map { last in Self(entries: entries[...last]) } }

    public func passes(in frame: EffectFrame) -> [EffectPass] { EffectResolution(self, in: frame).passes.map(\.pass) }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.entries.elementsEqual(rhs.entries) { lhs, rhs in lhs.key == rhs.key && lhs.effect.matches(rhs.effect) } }

    public static func buildExpression(_ chain: Self) -> Self { chain }
    public static func buildExpression(_ effect: some SurfaceEffect) -> Self { effect as? Self ?? Self(entries: [Entry(effect: effect, key: Key(type: ObjectIdentifier(type(of: effect))))]) }

    public static func buildBlock(_ chains: Self...) -> Self { buildArray(chains) }

    public static func buildArray(_ chains: [Self]) -> Self {
        var occurrences: [Key: Int] = [:]
        return Self(entries: chains.flatMap(\.entries)[...]).mapping { entry in
            entry.key.occurrence = 0
            let index = occurrences[entry.key, default: 0]
            occurrences[entry.key] = index + 1
            entry.key.occurrence = index
        }
    }

    public static func buildOptional(_ chain: Self?) -> Self { chain ?? buildBlock() }
    public static func buildEither(first chain: Self) -> Self { chain }
    public static func buildEither(second chain: Self) -> Self { chain }
    public static func buildLimitedAvailability(_ chain: Self) -> Self { chain }

    func sampled(at time: Double) -> Self {
        resolvesOverTime
            ? mapping { entry in
                let recipe = entry.recipe ?? entry.effect
                (entry.effect, entry.recipe) = (recipe.sampled(at: time) as? any SurfaceEffect ?? recipe, recipe)
            } : self
    }
    func inlinePasses(in frame: EffectFrame) -> [InlinePass] { EffectResolution(self, in: frame).passes.flatMap(\.steps) }

    private func mapping(_ change: (inout Entry) -> Void) -> Self {
        Self(
            entries: entries.map { entry in
                var changed = entry
                change(&changed)
                return changed
            }[...])
    }
}

extension EffectChain: FiniteSurfaceEffect {
    func animationWindows(in frame: EffectFrame) -> [Range<Double>]? {
        let windows = entries.map { entry in entry.effect.isEnabled(context: frame.context, budget: frame.budget) ? entry.effect.windows(in: frame) : [] }
        return windows.contains(nil) ? nil : Array(windows.compacted().joined())
    }
}

extension EffectChain: ComputeEffect, SweptEffect {
    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { try drawn(in: frame).reach(in: frame) }
    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try drawn(in: frame).encode(textures, in: frame, into: &graph) }

    func sweeps(in frame: EffectFrame) throws(RenderingError) -> [EffectSweep] { try drawn(in: frame).sweeps(in: frame) }

    private func drawn(in frame: EffectFrame) throws(RenderingError) -> ImageEffectChain {
        let shown = entries.filter { entry in entry.effect.settled(in: frame.context).isEnabled(context: frame.context, budget: frame.budget) }
        return ImageEffectChain(
            entries: try shown.map { entry throws(RenderingError) in
                let effect = try RenderingError.require(
                    entry.effect as? any ComputeEffect,
                    or: .refused(.init(.unfit, at: String(describing: type(of: entry.effect)), stating: "This effect draws on a view alone, and a texture takes a ComputeEffect")))
                return ImageEffectChain.Entry(name: entry.name, effect: effect, key: .init(entry.key))
            })
    }
}

extension EffectChain: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let (stated, parts) = (try JSONValue(from: decoder), DesignParts.effects(decoder.userInfo))
        self = .buildArray(
            (stated.list ?? [stated]).map { entry in
                let (name, effect): (String?, any SurfaceEffect) = entry.entry(by: parts, else: "draws into a texture alone, and this chain lies on a view") { unread in unread }
                return name.map { name in Self(effect, id: name) } ?? .buildExpression(effect)
            })
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let parts = DesignParts.effects(encoder.userInfo)
        try JSONValue.array(entries.map { entry throws(RenderingError) in try entry.effect.statement(named: entry.name, by: parts) }).encode(to: encoder)
    }
}

struct ResolvedEffectPass: Identifiable, Sendable {
    struct ID: Hashable, Sendable {
        let effect: EffectChain.Key
        let index: Int
    }

    let id: ID
    let effect: any SurfaceEffect
    let pass: EffectPass
    let steps: [InlinePass]
    let mask: InlinePass?
    let isRunning: Bool

    var refusals: [RenderingError] { (steps + [mask].compactMap(\.self)).compactMap(\.refusal) }
}

struct EffectDemand: Equatable, Sendable {
    var drivers: EffectDriver = []
    var ticks = false
    var boundary: Double?
    var steps = 0
}

struct EffectResolution: Sendable {
    private(set) var passes: [ResolvedEffectPass] = []
    private(set) var demand: EffectDemand
    private var canvas: CGRect

    init(_ chain: EffectChain, in frame: EffectFrame, drivers: EffectDriver = []) { self.init(sampled: chain.sampled(at: frame.context.time), in: frame, drivers: drivers) }

    init(sampled chain: EffectChain, in frame: EffectFrame, drivers: EffectDriver) {
        (demand, canvas) = (EffectDemand(drivers: drivers, ticks: drivers.contains(.clock)), frame.canvas ?? frame.bounds)
        chain.entries.forEach { entry in add(entry, in: frame) }
    }

    private mutating func add(_ entry: EffectChain.Entry, in frame: EffectFrame) {
        let effects = ((entry.effect as? EffectChain)?.entries.map(\.effect) ?? [entry.effect]).map { effect in effect.settled(in: frame.context) }
        let shown = effects.filter { effect in effect.isEnabled(context: frame.context, budget: frame.budget) }
        let (recipe, time) = (entry.recipe ?? entry.effect, frame.context.time)
        let windows = shown.isEmpty && !effects.isEmpty ? [] : (recipe as? any KeyframedEffect).map { recipe in recipe.windows(of: entry.effect, in: frame) } ?? recipe.windows(in: frame)
        let isRunning = windows.map { windows in windows.contains { window in window.contains(time) } } ?? true
        let bounds = (windows ?? []).lazy.flatMap { window in [window.lowerBound, window.upperBound] }.filter { bound in bound > time && bound.isFinite }
        let first = passes.count
        shown.forEach { effect in
            effect.passes(in: frame.over(canvas)).forEach { pass in
                let lowered = pass.lowered(in: frame.over(canvas))
                canvas = lowered.canvas
                demand.steps += lowered.steps.count
                passes.append(
                    ResolvedEffectPass(
                        id: .init(effect: entry.key, index: passes.count - first), effect: effect, pass: pass, steps: lowered.steps, mask: pass.mask(in: frame.over(canvas)), isRunning: isRunning))
            }
        }
        demand.drivers.formUnion(EffectDriver(shown.map { effect in effect.drivers }))
        demand.drivers.formUnion(recipe.resolvesOverTime ? .clock : [])
        demand.ticks = demand.ticks || isRunning && (recipe.resolvesOverTime || passes[first...].contains { pass in pass.pass.ticksHost })
        demand.boundary = bounds.reduce(demand.boundary) { first, bound in min(first ?? bound, bound) }
    }
}

// --- [TEXTURES]

public struct ImageEffectChain: ComputeEffect, EffectGroup, Equatable {
    fileprivate struct Entry: Equatable, Sendable {
        private final class Identity: Sendable {}

        let name: String?
        let effect: any ComputeEffect
        let key: ComputeEffectSession.Identity
        private let identity: Identity?

        init(name: String?, effect: any ComputeEffect, key: ComputeEffectSession.Identity) {
            (self.name, self.effect, self.key) = (name, effect, key)
            identity = effect is any Equatable ? nil : Identity()
        }

        var isOpaque: Bool { identity != nil }

        static func == (lhs: Self, rhs: Self) -> Bool {
            func same<Value: Equatable>(_ value: Value) -> Bool { value == rhs.effect as? Value }
            return lhs.key == rhs.key && lhs.name == rhs.name && ((lhs.effect as? any Equatable).map { value in same(value) } ?? (lhs.identity === rhs.identity))
        }
    }

    private struct Stage: Sendable {
        let effect: any ComputeEffect
        let key: ComputeEffectSession.Identity
        let time: Double
        let pace: @Sendable (Double) -> Double

        func textures(_ textures: EffectTextures, from source: any MTLTexture, into destination: any MTLTexture) -> EffectTextures {
            textures.with { held in (held.source, held.destination, held.session) = (source, destination, textures.session.instance(key).paced(pace)) }
        }
    }

    private var entries: [Entry]

    public init(@ListBuilder<any ComputeEffect> _ effects: () -> [any ComputeEffect]) { self.init(effects()) }
    public init(_ effects: [any ComputeEffect]) { self.init(effects.map { effect in (nil, effect) }) }

    fileprivate init(entries: [Entry]) { self.entries = entries }

    private init(_ effects: [(name: String?, effect: any ComputeEffect)]) {
        entries = effects.enumerated().flatMap { place, stated in
            let key = ComputeEffectSession.Identity(place)
            return (stated.effect as? Self)?.entries.map { entry in Entry(name: entry.name, effect: entry.effect, key: key.appending(entry.key)) } ?? [
                Entry(name: stated.name, effect: stated.effect, key: key)
            ]
        }
    }

    public var parts: [any Effect] { entries.map(\.effect) }
    public var withoutFlashes: Self { Self(entries: entries.map { entry in Entry(name: entry.name, effect: entry.effect.withoutFlashes, key: entry.key) }) }
    public var withoutTransparency: Self { Self(entries: entries.map { entry in Entry(name: entry.name, effect: entry.effect.withoutTransparency, key: entry.key) }) }

    var isOpaque: Bool { entries.contains(where: \.isOpaque) }

    public func sourceTime(at time: Double) -> Double { Self.sourceTime(entries[...], from: time, in: EffectFrame(size: .zero)) }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        try stages(in: frame).map { stage throws(RenderingError) in try stage.effect.reach(in: frame.at(stage.time)) }.reduce(PictureWindows.Reach.zero, +)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try encode(textures, encodedAs: shading_color_pixel(space: frame.context.destination), in: frame, into: &graph)
    }

    public func encode(
        _ textures: EffectTextures, encodedAs sourceColor: shading_color_pixel, highlights: HighlightMapping? = nil, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) { try Self.encode(stages(in: frame)[...], textures, encodedAs: sourceColor, highlights: highlights, in: frame, into: &graph) }

    private static func sourceTime(_ entries: ArraySlice<Entry>, from time: Double, in frame: EffectFrame) -> Double {
        entries.reversed().reduce(time) { time, entry in entry.sampled(at: time, in: frame)?.sourceTime(at: time) ?? time }
    }

    private func stages(in frame: EffectFrame) -> [Stage] {
        entries.indices.reversed().reductions((time: frame.context.time, stage: Optional<Stage>.none)) { walk, place in
            let entry = entries[place]
            let effect = entry.sampled(at: walk.time, in: frame)
            let stage = effect.map { effect in Stage(effect: effect, key: entry.key, time: walk.time) { [later = entries[(place + 1)...]] time in Self.sourceTime(later, from: time, in: frame) } }
            return (effect?.sourceTime(at: walk.time) ?? walk.time, stage)
        }.reversed().compactMap(\.stage)
    }

    private static func encode(
        _ stages: ArraySlice<Stage>, _ textures: EffectTextures, encodedAs sourceColor: shading_color_pixel, highlights: HighlightMapping? = nil, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) {
        let (source, target) = (try textures.content(), textures.destination)
        let (final, light) = (shading_color_pixel(space: frame.context.destination), shading_color_pixel(space: frame.context.destination.linear))
        let (input, output) = (sourceColor.stored(in: source.pixelFormat), final.stored(in: target.pixelFormat))
        let imports = !stages.isEmpty && (input.encoding != light.encoding || input.alpha != light.alpha)
        let isBlocked = !target.allows(.shaderWrite) || StorageIdentity.overlaps(source, target) && !imports && stages.count == 1
        let exports = !stages.isEmpty && (output.encoding != light.encoding || highlights != nil || isBlocked)
        let pictures = try textures.path(from: source, passes: max(1, stages.count + (imports ? 1 : 0) + (exports ? 1 : 0))) { count throws(RenderingError) in
            let format = target.pixelFormat.working(on: target.device)
            return try (0..<count).map { index throws(RenderingError) in
                try graph.effectTexture(like: target, format: format, label: "Effects.Chain.\(index)", usage: [.shaderRead, .shaderWrite, .renderTarget])
            }
        }
        let first = imports ? 1 : 0
        let working = frame.with { working in working.context.destination = frame.context.destination.linear }
        try graph.transferEffect(source, into: pictures[first], from: imports ? sourceColor : light, to: light)
        try zip(stages, pictures[first...].adjacentPairs()).forEach { stage, ends throws(RenderingError) in
            try graph.encode(stage.effect, stage.textures(textures, from: ends.0, into: ends.1), in: working.at(stage.time))
        }
        let last = pictures[first + stages.count]
        try graph.transferEffect(last, into: target, from: stages.isEmpty ? sourceColor : light, to: stages.isEmpty || exports ? final : light, highlights: highlights)
    }
}

extension ImageEffectChain.Entry {
    fileprivate func sampled(at time: Double, in frame: EffectFrame) -> (any ComputeEffect)? {
        let shown = (effect.sampled(at: time) as? any ComputeEffect ?? effect).settled(in: frame.context)
        return shown.isEnabled(context: frame.context, budget: frame.budget) ? shown : nil
    }
}

extension ImageEffectChain: SweptEffect {
    func sweeps(in frame: EffectFrame) throws(RenderingError) -> [EffectSweep] {
        let stages = stages(in: frame)
        let reaches = try stages.map { stage throws(RenderingError) in try stage.effect.reach(in: frame.at(stage.time)) }.reductions(PictureWindows.Reach.zero, +)
        return try stages.indices.map { place throws(RenderingError) in
            let stage = stages[place]
            return try stage.effect.swept(in: frame.at(stage.time)).map { sweep in
                EffectSweep(reach: reaches[place] + sweep.reach) { textures, frame, window, graph throws(RenderingError) in
                    let light = try textures.content()
                    let picture = try graph.effectTexture(like: light, format: light.pixelFormat.working, label: "Effects.Chain.Swept", usage: [.shaderRead, .shaderWrite, .renderTarget])
                    let working = frame.with { working in working.context.destination = frame.context.destination.linear }
                    let color = shading_color_pixel(space: frame.context.destination)
                    try Self.encode(stages[..<place], textures.with { held in held.destination = picture }, encodedAs: color, in: working, into: &graph)
                    try sweep.encode(stage.textures(textures, from: picture, into: picture), working.at(stage.time), window, &graph)
                }
            }
        }.flatMap(\.self)
    }
}

extension ImageEffectChain: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let (stated, parts) = (try JSONValue(from: decoder), DesignParts.effects(decoder.userInfo))
        self.init((stated.list ?? [stated]).map { entry in entry.entry(by: parts, else: "draws on a view alone, and this chain draws into a texture") { unread in unread } })
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let parts = DesignParts.effects(encoder.userInfo)
        try JSONValue.array(entries.map { entry throws(RenderingError) in try entry.effect.statement(named: entry.name, by: parts) }).encode(to: encoder)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EffectPass {
    fileprivate var ticksHost: Bool {
        switch self {
        case .inline, .draws: true
        case .surface(_, _, _, _, let limit, _): limit?.mix.drivers.contains(.clock) == true
        }
    }
}

extension Effect {
    func sampled(at time: Double) -> any Effect {
        switch self {
        case let recipe as any KeyframedEffect: recipe.shown(at: time).sampled(at: time)
        case let chain as EffectChain: chain.sampled(at: time)
        case let wrapped as any WrappedEffect where wrapped.layer.limit != nil: wrapped.layer.wrapping(wrapped.base.sampled(at: time))
        default: self
        }
    }
}
