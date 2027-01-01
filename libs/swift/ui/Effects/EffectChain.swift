internal import Algorithms
internal import Containers
internal import CoreGraphics
internal import Encoding
public import Imaging
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout

// --- [VIEWS] ---------------------------------------------------------------------------

@resultBuilder public struct EffectChain: SurfaceEffect, EffectGroup {
    struct Key: Hashable, Sendable {
        let type: ObjectIdentifier
        var scope = ComputeEffectSession.Identity.root
        var occurrence = 0
    }

    fileprivate struct Entry: Editable, Equatable, Sendable {
        var recipe: any SurfaceEffect
        var key: Key
        var name: String?
        var sample: (time: Double, effect: any SurfaceEffect)?

        var effect: any SurfaceEffect { sample?.effect ?? recipe }

        func windows(in frame: EffectFrame) -> [Range<Double>]? {
            switch sample {
            case let sample? where sample.time == frame.context.time && frame.budget.permitsShaders:
                recipe.nesting.firstNonNil { $0 as? any KeyframedEffect }.map { $0.windows(of: sample.effect, in: frame) } ?? sample.effect.windows(in: frame)
            default: recipe.enabled(in: frame).map { $0.windows(in: frame) } ?? []
            }
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.key == rhs.key && lhs.name == rhs.name && lhs.sample?.time == rhs.sample?.time && lhs.recipe.matches(rhs.recipe) && (lhs.sample == nil || lhs.effect.matches(rhs.effect))
        }
    }

    fileprivate let entries: ArraySlice<Entry>
}

extension EffectChain {
    public init(@EffectChain _ build: () -> Self) { self = build() }
    public init(_ effects: [any SurfaceEffect]) { self = .buildArray(effects.map { effect in .buildExpression(effect) }) }

    private init(_ effect: any SurfaceEffect, named name: String?) {
        let key = Key(type: ObjectIdentifier(type(of: effect)), scope: name.map { ComputeEffectSession.Identity($0) } ?? .root)
        self.init(entries: [Entry(recipe: effect, key: key, name: name)])
    }

    public init(_ effect: some SurfaceEffect, id: some Hashable & Sendable) {
        self = Self.buildExpression(effect).mapping { entry in
            entry.key.scope = ComputeEffectSession.Identity(id).appending(entry.key.scope)
            entry.name = id as? String ?? entry.name
        }
    }

    public var withoutFlashes: Self { transforming { $0.withoutFlashes } }
    public var withoutTransparency: Self { transforming { $0.withoutTransparency } }
    public var parts: [any Effect] { entries.map(\.effect) }
    public var steps: [Self] { entries.indices.map { last in Self(entries: entries[...last]) } }
    public var resolvesOverTime: Bool { entries.contains { $0.recipe.resolvesOverTime } }
    public var drivers: EffectDriver { EffectDriver(entries.lazy.map { $0.effect.drivers.union($0.recipe.resolvesOverTime ? .clock : []) }) }

    public func passes(in frame: EffectFrame) -> [EffectPass] { EffectResolution(self, in: frame).passes.map(\.pass) }

    public static func buildExpression(_ chain: Self) -> Self { chain }
    public static func buildExpression(_ effect: some SurfaceEffect) -> Self { effect as? Self ?? Self(effect, named: nil) }

    public static func buildBlock(_ chains: Self...) -> Self { buildArray(chains) }

    public static func buildArray(_ chains: [Self]) -> Self {
        var occurrences: [Key: Int] = [:]
        return chains.count == 1
            ? chains[0]
            : Self(
                entries: ArraySlice(
                    chains.lazy.flatMap(\.entries).map { entry in
                        let base = Key(type: entry.key.type, scope: entry.key.scope)
                        let index = occurrences[base, default: 0]
                        occurrences[base] = index + 1
                        return entry.with { $0.key.occurrence = index }
                    }))
    }

    public static func buildOptional(_ chain: Self?) -> Self { chain ?? buildBlock() }
    public static func buildEither(first chain: Self) -> Self { chain }
    public static func buildEither(second chain: Self) -> Self { chain }
    public static func buildLimitedAvailability(_ chain: Self) -> Self { chain }

    func sampled(at time: Double) -> Self {
        resolvesOverTime
            ? mapping { entry in
                let value = entry.recipe.resolvesOverTime ? entry.recipe.sampled(at: time) as? any SurfaceEffect : nil
                entry.sample = value.map { (time, $0) }
            } : self
    }

    func inlinePasses(in frame: EffectFrame) -> [InlinePass] { EffectResolution(self, in: frame).passes.flatMap(\.steps) }

    private func mapping(_ change: (inout Entry) -> Void) -> Self { Self(entries: entries.map { $0.with(change) }[...]) }

    private func transforming(_ change: (any SurfaceEffect) -> any SurfaceEffect) -> Self {
        mapping { entry in
            entry.recipe = change(entry.recipe)
            entry.sample = entry.sample.map { ($0.time, change($0.effect)) }
        }
    }
}

extension EffectChain: FiniteSurfaceEffect {
    func animationWindows(in frame: EffectFrame) -> [Range<Double>]? {
        let windows = entries.map { $0.windows(in: frame) }
        return windows.contains(nil) ? nil : Array(windows.compacted().joined())
    }
}

extension EffectChain: ComputeEffect, SweptEffect {
    public func sourceTime(at time: Double) -> Double {
        entries.reversed().reduce(time) { time, entry in
            let effect = entry.sample?.time == time ? entry.effect : entry.recipe
            return (effect as? any ComputeEffect)?.sourceTime(at: time) ?? time
        }
    }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { try drawn(in: frame).reach(in: frame) }
    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try drawn(in: frame).encode(textures, in: frame, into: &graph) }

    func sweeps(in frame: EffectFrame) throws(RenderingError) -> [EffectSweep] { try drawn(in: frame).sweeps(in: frame) }

    private func drawn(in frame: EffectFrame) throws(RenderingError) -> ImageEffectChain {
        let shown = entries.lazy.filter { $0.recipe is any ComputeEffect || $0.recipe.enabled(in: frame) != nil }
        let images = try shown.map { entry throws(RenderingError) -> ImageEffectChain.Entry in
            switch entry.recipe {
            case let effect as any ComputeEffect: .init(name: entry.name, effect: effect, key: .init(entry.key))
            case let effect: throw .refused(.init(.unfit, at: String(describing: type(of: effect)), stating: "This effect draws on a view alone, and a texture takes a ComputeEffect"))
            }
        }
        return ImageEffectChain(entries: images)
    }
}

extension EffectChain: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let (stated, parts) = (try JSONValue(from: decoder), DesignParts.effects(decoder.userInfo))
        self = .buildArray(
            (stated.list ?? [stated]).map { entry in
                let (name, effect): (String?, any SurfaceEffect) = entry.entry(by: parts, else: "draws into a texture alone, and this chain lies on a view") { unread in unread }
                return Self(effect, named: name)
            })
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let parts = DesignParts.effects(encoder.userInfo)
        try JSONValue.array(entries.map { entry throws(RenderingError) in try entry.recipe.statement(named: entry.name, by: parts) }).encode(to: encoder)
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

    var refusals: [RenderingError] { chain(steps, [mask].compacted()).compactMap(\.refusal) }
}

struct EffectDemand: Equatable, Sendable {
    var drivers: EffectDriver = []
    var ticks = false
    var boundary: Double?
}

struct EffectResolution: Sendable {
    private(set) var passes: [ResolvedEffectPass] = []
    private(set) var demand: EffectDemand
    private var canvas: CGRect

    init(_ chain: EffectChain, in frame: EffectFrame, drivers: EffectDriver = []) {
        let time = frame.context.time
        let needsSample = chain.entries.contains { $0.recipe.resolvesOverTime && $0.sample?.time != time }
        self.init(sampled: needsSample ? chain.sampled(at: time) : chain, in: frame, drivers: drivers)
    }

    init(sampled chain: EffectChain, in frame: EffectFrame, drivers: EffectDriver) {
        (demand, canvas) = (EffectDemand(drivers: drivers, ticks: drivers.contains(.clock)), frame.canvas ?? frame.bounds)
        chain.entries.forEach { entry in add(entry, in: frame) }
    }

    private mutating func add(_ entry: EffectChain.Entry, in frame: EffectFrame) {
        let effects = (entry.effect as? EffectChain)?.entries ?? [entry]
        let shown = effects.lazy.compactMap { $0.effect.enabled(in: frame) }
        let (windows, time) = (entry.windows(in: frame), frame.context.time)
        let isRunning = windows?.contains { window in window.contains(time) } ?? true
        let bounds = (windows ?? []).lazy.map { time < $0.lowerBound ? $0.lowerBound : $0.upperBound }.filter { $0 > time && $0.isFinite }
        let first = passes.count
        shown.forEach { effect in
            demand.drivers.formUnion(effect.drivers)
            effect.passes(in: frame.over(canvas)).forEach { pass in
                let lowered = pass.lowered(in: frame.over(canvas))
                canvas = lowered.canvas
                passes.append(
                    ResolvedEffectPass(
                        id: .init(effect: entry.key, index: passes.count - first), effect: effect, pass: pass, steps: lowered.steps, mask: pass.mask(in: frame.over(canvas)), isRunning: isRunning))
            }
        }
        let changes = frame.budget.permitsShaders && entry.recipe.resolvesOverTime
        demand.drivers.formUnion(changes ? .clock : [])
        demand.ticks = demand.ticks || isRunning && (changes || passes[first...].contains { pass in pass.pass.ticksHost })
        demand.boundary = chain(CollectionOfOne(demand.boundary).compacted(), bounds).min()
    }
}

// --- [TEXTURES] ------------------------------------------------------------------------

public struct ImageEffectChain: ComputeEffect, EffectGroup, Equatable {
    fileprivate struct Entry: Editable, Equatable, Sendable {
        private final class Identity: Sendable {}

        let name: String?
        let effect: any ComputeEffect
        var key: ComputeEffectSession.Identity
        private let identity: Identity?

        init(name: String?, effect: any ComputeEffect, key: ComputeEffectSession.Identity) {
            (self.name, self.effect, self.key) = (name, effect, key)
            identity = effect is any Equatable ? nil : Identity()
        }

        var isOpaque: Bool { identity != nil || effect.nesting.contains { ($0 as? ImageEffectChain)?.isOpaque == true } }

        func sampled(at time: Double, in frame: EffectFrame) -> (any ComputeEffect)? { (effect.sampled(at: time) as? any ComputeEffect ?? effect).enabled(in: frame) }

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

    private let entries: [Entry]

    public init(@ListBuilder<any ComputeEffect> _ effects: () -> [any ComputeEffect]) { self.init(effects()) }

    public init(_ effects: [any ComputeEffect]) {
        entries = effects.enumerated().flatMap { place, effect in
            let key = ComputeEffectSession.Identity(place)
            return (effect as? Self)?.entries.map { entry in entry.with { $0.key = key.appending(entry.key) } } ?? [Entry(name: nil, effect: effect, key: key)]
        }
    }

    fileprivate init(entries: [Entry]) { self.entries = entries }

    public var parts: [any Effect] { entries.map(\.effect) }
    public var withoutFlashes: Self { Self(entries: entries.map { entry in Entry(name: entry.name, effect: entry.effect.withoutFlashes, key: entry.key) }) }
    public var withoutTransparency: Self { Self(entries: entries.map { entry in Entry(name: entry.name, effect: entry.effect.withoutTransparency, key: entry.key) }) }

    var isOpaque: Bool { entries.contains(where: \.isOpaque) }

    public func sourceTime(at time: Double) -> Double { Self.sourceTime(entries[...], from: time, in: EffectFrame(size: .zero)) }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        try stages(in: frame).folded(from: PictureWindows.Reach.zero) { total, stage throws(RenderingError) in try total + stage.effect.reach(in: frame.at(stage.time)) }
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
        entries.indices.reversed().lazy.reductions((time: frame.context.time, stage: Optional<Stage>.none)) { [entries] walk, place in
            let entry = entries[place]
            let effect = entry.sampled(at: walk.time, in: frame)
            let stage = effect.map { effect in Stage(effect: effect, key: entry.key, time: walk.time) { [later = entries[(place + 1)...]] time in Self.sourceTime(later, from: time, in: frame) } }
            return (effect?.sourceTime(at: walk.time) ?? walk.time, stage)
        }.compactMap(\.stage).reversed()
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
        let first = imports ? 1 : 0
        let pictures = try graph.effectPath(
            from: source, into: target, passes: stages.count + first + (exports ? 1 : 0), format: target.pixelFormat.working(on: target.device), label: "Effects.Chain",
            usage: [.shaderRead, .shaderWrite, .renderTarget])
        let working = frame.with { working in working.context.destination = frame.context.destination.linear }
        try graph.transferEffect(source, into: pictures[first], from: imports ? sourceColor : light, to: light)
        try zip(stages, pictures[first...].adjacentPairs()).forEach { stage, ends throws(RenderingError) in
            try graph.encode(stage.effect, stage.textures(textures, from: ends.0, into: ends.1), in: working.at(stage.time))
        }
        let last = pictures[first + stages.count]
        try graph.transferEffect(last, into: target, from: stages.isEmpty ? sourceColor : light, to: stages.isEmpty || exports ? final : light, highlights: highlights)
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
                    let picture = try graph.effectTexture(
                        like: light, format: light.pixelFormat.working(on: light.device), label: "Effects.Chain.Swept", usage: [.shaderRead, .shaderWrite, .renderTarget])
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
        entries = (stated.list ?? [stated]).enumerated().map { place, entry in
            let (name, effect): (String?, any ComputeEffect) = entry.entry(by: parts, else: "draws on a view alone, and this chain draws into a texture") { unread in unread }
            return Entry(name: name, effect: effect, key: .init(place))
        }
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
    fileprivate func enabled(in frame: EffectFrame) -> Self? {
        let effect = settled(in: frame.context)
        return effect.isEnabled(context: frame.context, budget: frame.budget) ? effect : nil
    }

    func sampled(at time: Double) -> any Effect {
        switch self {
        case let recipe as any KeyframedEffect: recipe.shown(at: time).sampled(at: time)
        case let chain as EffectChain: chain.sampled(at: time)
        case let wrapped as any WrappedEffect where wrapped.isShown: wrapped.layer.limit.map { wrapped.base.sampled(at: time).limited(by: $0, named: wrapped.name) } ?? self
        default: self
        }
    }
}
