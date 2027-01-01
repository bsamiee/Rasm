internal import Algorithms
public import Containers
public import CoreGraphics
internal import Desktop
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

    var isDrawable: Bool { frame.isFiniteNonEmpty && opacity.isFinite && opacity > 0 }
    fileprivate var readsContent: Bool { isDrawable && (layer.beside.picture?.source == .content || picture?.readsContent == true) }

    fileprivate var unplaced: [RenderingError.Refusal] {
        let finishes = [layer.foil == nil ? nil : "foil", layer.flakes == nil ? nil : "flakes"]
        return finishes.compactMap(\.self).map { finish in
            .init(.unsupported, at: finish, stating: "A sheet draws the body and the styles of its layers. Lay the \(finish) over the finished sheet, as a layer whose outline is its content")
        }
    }

    public func holding(_ groups: [Self]) -> Self {
        with { holder in holder.picture = .sheet(groups.map { group in group.with { group in group.frame = group.frame.offsetBy(dx: -frame.minX, dy: -frame.minY) } }) }
    }

    public func spread(in context: EffectContext = .idle) -> CGFloat { isDrawable ? CGFloat(reach(in: context).thrown) : 0 }

    func opening(in context: EffectContext) -> CGFloat { layer.surface == nil && picture == nil ? CGFloat(reach(in: context).opening) : -1 }

    private func reach(in context: EffectContext) -> effect_layer_reach {
        let rows = layer.lowered(in: EffectFrame(bounds: frame, context: context))
        return RecordArena.with { arena in unsafe rows.layer(arena).reach(in: frame.size) }
    }

    fileprivate func covers(_ other: Self) -> Bool { isDrawable && frame == other.frame && layer.outline == other.layer.outline && layer.styles.contains(where: \.fillsRegion) }

    fileprivate func solid(over covered: Bool) -> Self {
        with { group in
            group.layer.surface = (covered || picture != nil) && layer.degradesOnReduceTransparency ? nil : layer.withoutTransparency.surface
            let filled: [LayerStyle] = layer.styles.contains(where: \.fillsRegion) ? [.fill()] : []
            group.layer.styles = filled + layer.styles.map(\.solid)
            group.picture = picture?.withoutTransparency
        }
    }
}

extension RegionGroup: EffectInput {
    var drivers: EffectDriver { isDrawable ? layer.drivers.union(picture.map { picture in picture.drivers.union(layer.outlineDrivers) } ?? []) : [] }
    var authoredColors: [EffectColor] { isDrawable ? layer.authoredColors + (picture?.authoredColors ?? []) : [] }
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

    fileprivate var drivers: EffectDriver {
        switch self {
        case .picture(let picture): picture.drivers
        case .sheet(let groups): groups.drivers
        case .change(let transition, let leaving, let arriving, _, _): transition.drivers.union(leaving.drivers).union(arriving?.drivers ?? [])
        }
    }

    fileprivate var authoredColors: [EffectColor] {
        switch self {
        case .picture(let picture): picture.authoredColors
        case .sheet(let groups): groups.authoredColors
        case .change(let transition, let leaving, let arriving, _, _): transition.authoredColors + leaving.authoredColors + (arriving?.authoredColors ?? [])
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

    private static func placementFailure(in frame: EffectFrame) -> RenderingError.Refusal? {
        frame.bounds.isFiniteNonEmpty ? nil : .init(.invalid, at: "within", stating: "A transition needs a finite placement of positive size")
    }

    fileprivate func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        switch self {
        case .picture(let picture): return FieldPreview(.picture(picture)).refusals(in: frame)
        case .sheet(let groups): return RegionSheet(groups: groups).refusals(in: frame)
        case .change(let transition, let leaving, let arriving, let progress, let place):
            let own = place.map(frame.placing) ?? frame
            let from = leaving.refusals(in: own).map { refusal in refusal.within("from") }
            let to = arriving?.refusals(in: own).map { refusal in refusal.within("to") } ?? []
            let placement = [Self.placementFailure(in: own)].compactMap(\.self)
            return placement + transition.refusals(in: TransitionStage(progress: progress, frame: own)) + from + to
        }
    }

    fileprivate func drawn(in frame: EffectFrame, by textures: EffectTextures, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let size = frame.bounds.size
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
            let own = place.map(frame.placing) ?? frame
            func side(_ picture: Self, _ index: Int, _ graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
                try RenderingError.located(at: index == 0 ? "from" : "to") { () throws(RenderingError) in
                    try picture.drawn(in: own, by: textures.with { held in held.session = textures.session.instance(index) }, into: &graph)
                }
            }
            try RenderingError.require(none: Self.placementFailure(in: own))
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
        let index: Int
        let group: RegionGroup
        let picture: (any MTLTexture)?
        let beside: (any MTLTexture)?
    }

    private struct Run {
        let groups: ArraySlice<Placed>
        let pictures: [ObjectIdentifier: (offset: Int, texture: any MTLTexture)]

        init(taking remaining: inout ArraySlice<Placed>) {
            var table: [ObjectIdentifier: (offset: Int, texture: any MTLTexture)] = [:]
            groups = remaining.prefix { row in
                let added = [row.picture, row.picture === row.beside ? nil : row.beside].compactMap(\.self).filter { picture in table[ObjectIdentifier(picture)] == nil }
                let first = table.count
                switch first + added.count {
                case ...Int(effect_layer_most_pictures):
                    table.merge(added.enumerated().lazy.map { index, picture in (ObjectIdentifier(picture), (offset: first + index, texture: picture)) }) { held, _ in held }
                    return true
                default: return false
                }
            }
            pictures = table
            remaining.removeFirst(groups.count)
        }

        func number(_ picture: (any MTLTexture)?) -> UInt32 { picture.flatMap { picture in pictures[ObjectIdentifier(picture)].map { slot in UInt32(slot.offset + 1) } } ?? 0 }
    }

    public var groups: [RegionGroup]

    public var drivers: EffectDriver { groups.drivers }
    public var authoredColors: [EffectColor] { groups.authoredColors }
    public var withoutTransparency: Self { Self(groups: groups.enumerated().map { index, group in group.solid(over: groups.prefix(index).contains { below in below.covers(group) }) }) }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        groups.enumerated().flatMap { index, group -> [RenderingError.Refusal] in
            let own = frame.placing(group.frame)
            let layer = (group.unplaced + group.layer.refusals(in: own)).map { refusal in refusal.within("groups[\(index)].layer") }
            return layer + (group.picture?.refusals(in: own).map { refusal in refusal.within("groups[\(index)].picture") } ?? [])
        }
    }

    public func reach(in _: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { groups.contains(where: \.readsContent) ? .whole : .zero }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try encode(textures, over: textures.source, in: frame, into: &graph) }

    fileprivate func encode(_ textures: EffectTextures, over background: (any MTLTexture)?, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let placed: [Placed] = try groups.enumerated().filter(\.element.isDrawable).map { index, group throws(RenderingError) -> Placed in
            let (beside, own) = (group.layer.beside, frame.placing(group.frame))
            try RenderingError.require(none: group.unplaced.map { refusal in refusal.within("groups[\(index)].layer") })
            let read = textures.with { held in held.session = textures.session.instance(index) }
            let picture = try RenderingError.located(at: "groups[\(index)].picture") { () throws(RenderingError) in try group.picture?.drawn(in: own, by: read, into: &graph) }
            let adjacent = try RenderingError.located(at: "groups[\(index)].layer") { () throws(RenderingError) in
                try beside.refusal?.raise()
                return try graph.texture(of: beside.picture, over: read, in: own)
            }
            return Placed(index: index, group: group, picture: picture, beside: adjacent)
        }
        let runs = sequence(state: placed[...]) { remaining -> Run? in remaining.isEmpty ? nil : Run(taking: &remaining) }
        let passes = try runs.enumerated().map { index, run throws(RenderingError) in
            Pass.plan(try Self.plan(of: run, onto: textures.destination, isCleared: index == 0 && background == nil, in: frame))
        }
        switch (background, passes.first) {
        case (let source?, nil): try graph.transferEffect(source, into: textures.destination, context: frame.context)
        case (nil, nil): try graph.clearEffect(textures.destination)
        case (let source?, .some):
            try graph.transferEffect(source, into: textures.destination, context: frame.context)
            try graph.encode(passes)
        case (nil, .some): try graph.encode(passes)
        }
    }

    private static func plan(of run: Run, onto target: any MTLTexture, isCleared: Bool, in frame: EffectFrame) throws(RenderingError) -> Pass.Plan {
        let whole = frame.canvas ?? frame.bounds
        let encoding = frame.context.destination.stored(in: target.pixelFormat).displayEncoding
        let placed = try run.groups.map { drawn throws(RenderingError) in
            let (group, own) = (drawn.group, frame.placing(drawn.group.frame))
            let place = own.bounds.offsetBy(dx: -whole.minX, dy: -whole.minY)
            let rectangle = SIMD4(Float(place.minX), Float(place.minY), Float(place.width), Float(place.height))
            let layer = group.layer.lowered(in: own, storing: target.pixelFormat)
            try RenderingError.require(none: layer.failure?.within("groups[\(drawn.index)].layer"))
            let (picture, beside) = (run.number(drawn.picture), run.number(drawn.beside))
            let (edges, opacity) = (group.layer.edges, Float(group.opacity.unitClamped))
            return (rectangle, layer, opacity, picture, beside, edges)
        }
        let pictures = try run.pictures.values.map { index, picture throws(RenderingError) -> (Pass.Plan.Role, Pass.Plan.Resource?) in
            (try Pass.Plan.Role(effect_layer_sheet_role.pictures, offset: index), .texture(picture))
        }
        return unsafe Pass.Plan(
            effect_layer_sheet_plan, reading: Dictionary(uniqueKeysWithValues: pictures), writing: [Pass.Plan.Role(effect_layer_sheet_role.target): .texture(target)],
            library: EffectLibrary.planLibrary
        ) { arena in
            let groups = unsafe placed.lazy.map { rectangle, rows, opacity, picture, beside, edges in
                unsafe effect_layer_placed(rectangle: rectangle, layer: arena.value(rows.layer(arena)), opacity: opacity, picture: picture, beside: beside, across: edges.across, down: edges.down)
            }
            return unsafe effect_layer_sheet(groups: arena.buffer(groups), group_count: placed.count, size: packed_float2(whole.size), encoding: encoding, cleared: isCleared ? 1 : 0)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RenderingError {
    fileprivate static func located<Value>(at path: String, _ operation: () throws(Self) -> Value) throws(Self) -> Value {
        do throws(Self) { return try operation() } catch {
            switch error {
            case .refused(let refusal): throw .refused(refusal.within(path))
            default: throw error
            }
        }
    }
}

extension LayerStyle {
    fileprivate var fillsRegion: Bool { isVisible && line == nil && style.side == effect_layer_style_side.over }
    fileprivate var solid: Self { with { style in style.line?.line.opacity = line.map { line in line.line.opacity.replacing(with: 1, where: line.line.opacity .> 0) } ?? .zero } }
}

extension PairedTransition { fileprivate func matches(_ other: any PairedTransition) -> Bool { self == other as? Self } }
