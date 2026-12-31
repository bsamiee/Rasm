internal import Algorithms
public import Containers
public import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct RegionGroup: Editable, Equatable, Sendable {
    public var frame: CGRect
    public var layer: LayerBody = LayerBody(surface: nil)
    public var picture: RegionPicture? = nil
    public var opacity: Double = 1

    public init(_ regions: [effect_layer_region], flow: CGFloat = 0, layer: LayerBody, picture: RegionPicture? = nil, opacity: Double = 1) {
        let drawn = regions.filter(\.isDrawable)
        let frame = drawn.reduce(CGRect.null) { bounds, region in bounds.union(region.frame) }
        let local = drawn.map { region in region.with { region in region.rectangle -= SIMD4(Float(frame.minX), Float(frame.minY), 0, 0) } }
        self.init(frame: frame, layer: layer.with { layer in layer.outline = .joined(local, flow: .points(flow)) }, picture: picture, opacity: opacity)
    }

    public init(_ region: effect_layer_region, layer: LayerBody, picture: RegionPicture? = nil, opacity: Double = 1) { self.init([region], layer: layer, picture: picture, opacity: opacity) }

    public func holding(_ groups: [Self]) -> Self {
        with { holder in holder.picture = .sheet(groups.map { group in group.with { group in group.frame = group.frame.offsetBy(dx: -frame.minX, dy: -frame.minY) } }) }
    }

    public func spread(in context: EffectContext = .idle) -> CGFloat { isDrawable ? CGFloat(reach(in: context).thrown) : 0 }

    func opening(in context: EffectContext) -> CGFloat { layer.surface == nil && picture == nil ? CGFloat(reach(in: context).opening) : -1 }

    private func reach(in context: EffectContext) -> effect_layer_reach {
        let arena = RecordArena()
        let layer = unsafe layer.lowered(in: EffectFrame(bounds: frame, context: context), by: arena).layer
        return withExtendedLifetime(arena) { unsafe layer.reach(in: frame.size) }
    }

    var isDrawable: Bool { !frame.isNull && !frame.isInfinite && !frame.isEmpty && opacity > 0 }

    fileprivate var effects: [any Effect] { [layer] + (picture?.effects ?? []) }

    fileprivate var readsContent: Bool { layer.beside.picture?.source == .content || picture?.readsContent == true }

    fileprivate var unplaced: [RenderingError.Refusal] {
        let finishes = [layer.foil == nil ? nil : "foil", layer.flakes == nil ? nil : "flakes"]
        return finishes.compactMap(\.self).map { finish in
            .init(.unsupported, at: finish, stating: "A sheet draws the body and the styles of its layers. Lay the \(finish) over the finished sheet, as a layer whose outline is its content")
        }
    }

    fileprivate func covers(_ other: Self) -> Bool { frame == other.frame && layer.outline == other.layer.outline && layer.styles.contains(where: \.fillsRegion) }

    fileprivate func solid(over covered: Bool) -> Self {
        with { group in
            group.layer.surface = (covered || picture != nil) && layer.degradesOnReduceTransparency ? nil : layer.withoutTransparency.surface
            let filled: [LayerStyle] = layer.styles.contains(where: \.fillsRegion) ? [.fill()] : []
            group.layer.styles = filled + layer.styles.map(\.solid)
            group.picture = picture?.withoutTransparency
        }
    }
}

public indirect enum RegionPicture: Codable, Equatable, Sendable {
    case picture(FieldPicture)
    case sheet([RegionGroup])
    case change(any PairedTransition, from: Self, to: Self? = nil, progress: Double, within: CGRect? = nil)

    private enum CodingKeys: CodingKey { case picture, sheet }

    public init(from decoder: any Decoder) throws(any Error) {
        let stated = try decoder.container(keyedBy: CodingKeys.self)
        self = try stated.decodeIfPresent(FieldPicture.self, forKey: .picture).map(Self.picture) ?? .sheet(stated.decode([RegionGroup].self, forKey: .sheet))
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var stated = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .picture(let picture): try stated.encode(picture, forKey: .picture)
        case .sheet(let groups): try stated.encode(groups, forKey: .sheet)
        case .change: throw RenderingError.refused(.init(.unfit, at: "picture", stating: "A picture caught between two others is made in code alone"))
        }
    }

    public static func == (left: Self, right: Self) -> Bool {
        switch (left, right) {
        case (.picture(let held), .picture(let other)): held == other
        case (.sheet(let held), .sheet(let other)): held == other
        case (.change(let held, let leaving, let arriving, let progress, let place), .change(let other, let first, let second, let share, let frame)):
            held.matches(other) && leaving == first && arriving == second && progress == share && place == frame
        case (.picture, _), (.sheet, _), (.change, _): false
        }
    }

    fileprivate var effects: [any Effect] {
        switch self {
        case .picture(let picture): [FieldPreview(.picture(picture))]
        case .sheet(let groups): groups.flatMap(\.effects)
        case .change(let transition, let leaving, let arriving, let progress, _): [transition.effect(at: progress)] + leaving.effects + (arriving?.effects ?? [])
        }
    }

    fileprivate func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        switch self {
        case .picture: return effects.flatMap { effect in effect.refusals(in: frame) }
        case .sheet(let groups): return RegionSheet(groups: groups).refusals(in: frame)
        case .change(let transition, let leaving, let arriving, let progress, let place):
            let own: [RenderingError.Refusal] = transition.effect(at: progress).refusals(in: place.map(frame.placing) ?? frame)
            return own + leaving.refusals(in: frame) + (arriving?.refusals(in: frame) ?? [])
        }
    }

    fileprivate var readsContent: Bool {
        switch self {
        case .picture(let picture): picture.source == .content
        case .sheet(let groups): groups.contains(where: \.readsContent)
        case .change(_, let leaving, let arriving, _, _): leaving.readsContent || arriving?.readsContent == true
        }
    }

    fileprivate var withoutTransparency: Self {
        switch self {
        case .picture: self
        case .sheet(let groups): .sheet(RegionSheet(groups: groups).withoutTransparency.groups)
        case .change(let transition, let leaving, let arriving, let progress, let place):
            .change(transition, from: leaving.withoutTransparency, to: arriving?.withoutTransparency, progress: progress, within: place)
        }
    }

    fileprivate func drawn(over size: CGSize, in frame: EffectFrame, by textures: EffectTextures, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let form = shading_color_pixel(space: frame.context.destination)
        func page(_ extent: SIMD2<Int>, _ graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
            try graph.effectTexture(like: textures.destination, size: extent, label: "Effects.RegionPicture", usage: [.shaderRead, .shaderWrite, .renderTarget])
        }
        func shown(_ page: any MTLTexture, layer: CGRect? = nil) -> EffectFrame { EffectFrame(covering: page, showing: size, layer: layer, context: frame.context, budget: frame.budget) }
        switch self {
        case .picture(let picture): return try graph.opened(picture, as: form, over: textures, in: frame)
        case .sheet(let groups):
            let page = try page(frame.texels(covering: size), &graph)
            try RegionSheet(groups: groups).encode(textures.with { held in held.destination = page }, over: nil, in: shown(page), into: &graph)
            return page
        case .change(let transition, let leaving, let arriving, let progress, let place):
            func side(_ picture: Self, _ index: Int, _ graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
                try picture.drawn(over: place?.size ?? size, in: frame, by: textures.with { held in held.session = textures.session.instance(index) }, into: &graph)
            }
            let first = try side(leaving, 0, &graph)
            let second = try arriving.map { arriving throws(RenderingError) in try side(arriving, 1, &graph) }
            let most: SIMD2<Int> = pointwiseMax(first.extent, second?.extent ?? .one)
            let page = try page(place == nil ? most : frame.texels(covering: size), &graph)
            try transition.encode(from: first, progress: progress, into: page, graph: &graph, to: second, pixels: (form, form, form), in: shown(page, layer: place), session: textures.session)
            return page
        }
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct RegionSheet: ComputeEffect {
    private struct Placed {
        let group: RegionGroup
        let picture: (any MTLTexture)?
        let beside: (any MTLTexture)?
    }

    private struct Run {
        var groups: [Placed] = []
        var pictures: [any MTLTexture] = []
        var numbers: [ObjectIdentifier: UInt32] = [:]

        func adding(_ placed: Placed) -> Self {
            let fresh = [placed.picture, placed.beside].compactMap(\.self).uniqued(on: ObjectIdentifier.init).filter { picture in numbers[ObjectIdentifier(picture)] == nil }
            return Self(
                groups: groups + [placed], pictures: pictures + fresh, numbers: numbers.merging(zip(fresh.map(ObjectIdentifier.init), UInt32(pictures.count + 1)...)) { held, _ in held })
        }

        func number(_ picture: (any MTLTexture)?) -> UInt32 { picture.flatMap { picture in numbers[ObjectIdentifier(picture)] } ?? 0 }
    }

    public var groups: [RegionGroup]

    public var drivers: EffectDriver { EffectDriver(groups.flatMap(\.effects).map { effect in effect.drivers }) }
    public var authoredColors: [EffectColor] { groups.flatMap(\.effects).flatMap { effect in effect.authoredColors } }
    public var withoutTransparency: Self { Self(groups: groups.enumerated().map { index, group in group.solid(over: groups.prefix(index).contains { below in below.covers(group) }) }) }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        groups.flatMap { group -> [RenderingError.Refusal] in
            let own = frame.placing(group.frame)
            let parts: [[RenderingError.Refusal]] = [group.unplaced, group.layer.refusals(in: own), group.picture?.refusals(in: own) ?? []]
            return Array(parts.joined())
        }
    }

    public func reach(in _: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { groups.contains(where: \.readsContent) ? .whole : .zero }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try encode(textures, over: textures.source, in: frame, into: &graph) }

    fileprivate func encode(_ textures: EffectTextures, over background: (any MTLTexture)?, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let placed: [Placed] = try groups.enumerated().filter(\.element.isDrawable).map { index, group throws(RenderingError) -> Placed in
            let (beside, own) = (group.layer.beside, frame.placing(group.frame))
            try RenderingError.require(none: group.unplaced)
            try beside.refusal?.raise()
            let read = textures.with { held in held.session = textures.session.instance(index) }
            let picture = try group.picture.map { picture throws(RenderingError) in try picture.drawn(over: group.frame.size, in: own, by: read, into: &graph) }
            return Placed(group: group, picture: picture, beside: try graph.texture(of: beside.picture, over: read, in: own))
        }
        let runs: [Run] = placed.reduce(into: []) { runs, placed in
            let joined = (runs.last ?? Run()).adding(placed)
            let fits: Bool = joined.pictures.count <= Int(effect_layer_most_pictures)
            let kept: [Run] = fits ? runs.dropLast() : runs
            runs = kept + [fits ? joined : Run().adding(placed)]
        }
        switch background {
        case let background?: try graph.transferEffect(background, into: textures.destination, context: frame.context)
        case nil where runs.isEmpty: try graph.clearEffect(textures.destination)
        case nil: break
        }
        try runs.enumerated().forEach { index, run throws(RenderingError) in try graph.encode(try Self.plan(of: run, onto: textures.destination, isCleared: index == 0 && background == nil, in: frame)) }
    }

    private static func plan(of run: Run, onto target: any MTLTexture, isCleared: Bool, in frame: EffectFrame) throws(RenderingError) -> Pass.Plan {
        nonisolated(unsafe) let arena = RecordArena()
        let whole = frame.canvas ?? frame.bounds
        let placed = try unsafe run.groups.map { drawn throws(RenderingError) -> effect_layer_placed in
            let (group, own) = (drawn.group, frame.placing(drawn.group.frame))
            let (place, backing) = (own.bounds.offsetBy(dx: -whole.minX, dy: -whole.minY), group.layer.surface?.backing ?? LayerBacking())
            let (layer, _, refusals) = unsafe group.layer.lowered(in: own, storing: target.pixelFormat, by: arena)
            try RenderingError.require(none: refusals.filter { refusal in refusal.reason == .invalid })
            return unsafe effect_layer_placed(
                rectangle: SIMD4(Float(place.minX), Float(place.minY), Float(place.width), Float(place.height)), layer: UnsafePointer(arena.list([layer]).unsafelyUnwrapped),
                opacity: Float(group.opacity.unitClamped), picture: run.number(drawn.picture), beside: run.number(drawn.beside), across: backing.across, down: backing.down)
        }
        nonisolated(unsafe) let sheet = unsafe effect_layer_sheet(
            groups: arena.list(placed), group_count: placed.count, size: packed_float2(whole.size), encoding: frame.context.destination.stored(in: target.pixelFormat).displayEncoding,
            cleared: isCleared ? 1 : 0)
        let pictures = try run.pictures.enumerated().map { index, picture throws(RenderingError) -> (Pass.Plan.Role, Pass.Plan.Resource?) in
            (try Pass.Plan.Role(effect_layer_sheet_role.pictures, offset: index), .texture(picture))
        }
        return Pass.Plan(
            size: target.extent, reading: Dictionary(uniqueKeysWithValues: pictures), writing: [Pass.Plan.Role(effect_layer_sheet_role.target): .texture(target)], library: EffectLibrary.planLibrary
        ) { request, storage, bytes, refusal in
            unsafe withExtendedLifetime(arena) { unsafe withUnsafePointer(to: sheet) { sheet in unsafe effect_layer_sheet_plan(sheet, request, storage, bytes, refusal) } }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LayerStyle {
    fileprivate var fillsRegion: Bool { line == nil && style.side == effect_layer_style_side.over }

    fileprivate var solid: Self { with { style in style.line?.line.opacity = line.map { line in line.line.opacity.replacing(with: 1, where: line.line.opacity .> 0) } ?? .zero } }
}

extension PairedTransition {
    fileprivate func effect(at progress: Double) -> any Effect { frame(at: progress) }

    fileprivate func matches(_ other: any PairedTransition) -> Bool { self == other as? Self }
}
