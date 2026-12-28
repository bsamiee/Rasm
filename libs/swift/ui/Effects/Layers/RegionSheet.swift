internal import Algorithms
public import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import Foundation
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
}

public indirect enum RegionPicture: Sendable {
    case picture(FieldPicture)
    case sheet([RegionGroup])
    case change(any PairedTransition, from: Self, to: Self? = nil, progress: Double, within: CGRect? = nil)
}

@DefaultedCodable @MemberwiseInit(.public) public struct RegionSheet: ComputeEffect {
    private struct Placed {
        let group: RegionGroup
        let picture: (any MTLTexture)?
        let beside: (any MTLTexture)?

        var textures: [any MTLTexture] { [picture, beside].compactMap(\.self) }
    }

    public var groups: [RegionGroup]

    public var drivers: EffectDriver { EffectDriver(groups.flatMap(\.effects).map { effect in effect.drivers }) }
    public var authoredColors: [EffectColor] { groups.flatMap(\.effects).flatMap { effect in effect.authoredColors } }
    public var withoutTransparency: Self { Self(groups: groups.enumerated().map { index, group in group.solid(over: groups.prefix(index).contains { below in below.covers(group) }) }) }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        groups.flatMap { group in group.unplaced + group.layer.refusals(in: EffectFrame(bounds: group.frame, context: frame.context, budget: frame.budget)) }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let target = textures.destination
        switch textures.source {
        case let source? where source !== target: try graph.encode(ImagePresentation(blend: .disabled).passes(source, into: target))
        case .some, nil: ()
        }
        let placed = try groups.filter(\.isDrawable).map { group throws(RenderingError) -> Placed in
            let beside = group.layer.beside
            switch (group.unplaced.first, beside.refusal) {
            case (let refusal?, _): throw .refused(refusal)
            case (nil, let refusal?): throw refusal
            case (nil, nil): ()
            }
            let picture = try group.picture.map { picture throws(RenderingError) in try picture.drawn(over: group.frame.size, in: frame, by: textures, into: &graph) }
            let own = EffectFrame(bounds: group.frame, context: frame.context, budget: frame.budget)
            return Placed(group: group, picture: picture, beside: try graph.texture(of: beside.picture, over: textures, in: own))
        }
        let counted = placed.reductions((run: 0, held: Set<ObjectIdentifier>())) { state, group in
            let own = Set(group.textures.map { picture in ObjectIdentifier(picture) })
            let joined = state.held.union(own)
            return joined.count <= Int(effect_layer_most_pictures) ? (run: state.run, held: joined) : (run: state.run + 1, held: own)
        }
        let runs = Array(zip(placed, counted.dropFirst())).chunked { left, right in left.1.run == right.1.run }.map { run in run.map(\.0) }
        switch (textures.source, runs.isEmpty) {
        case (nil, true): try graph.renderPass(descriptor: .color(target, load: .clear), label: "Effects.Clear") { _ in }
        default: ()
        }
        _ = try runs.enumerated().map { index, run throws(RenderingError) in try graph.encode(Self.plan(of: run, onto: target, isCleared: index == 0 && textures.source == nil, in: frame)) }
    }

    private static func plan(of groups: [Placed], onto target: any MTLTexture, isCleared: Bool, in frame: EffectFrame) -> Pass.Plan {
        nonisolated(unsafe) let arena = RecordArena()
        let (context, whole) = (frame.context, frame.canvas ?? frame.bounds)
        let corner = CGSize(width: frame.bounds.minX - whole.minX, height: frame.bounds.minY - whole.minY)
        let pictures = Array(groups.flatMap(\.textures).uniqued { picture in ObjectIdentifier(picture) })
        func number(_ picture: (any MTLTexture)?) -> UInt32 { picture.flatMap { held in pictures.firstIndex { place in place === held } }.map { index in UInt32(index + 1) } ?? 0 }
        let placed = unsafe groups.map { drawn in
            let (group, own) = (drawn.group, EffectFrame(bounds: drawn.group.frame, context: context, budget: frame.budget))
            let (place, backing) = (group.frame.offsetBy(dx: corner.width, dy: corner.height), group.layer.surface?.backing ?? LayerBacking())
            return unsafe effect_layer_placed(
                rectangle: SIMD4(Float(place.minX), Float(place.minY), Float(place.width), Float(place.height)),
                layer: arena.record(group.layer.lowered(in: own, storing: target.pixelFormat, by: arena).layer), opening: group.opening(in: own), opacity: Float(group.opacity.unit),
                picture: number(drawn.picture), beside: number(drawn.beside), across: backing.across, down: backing.down)
        }
        nonisolated(unsafe) let sheet = unsafe effect_layer_sheet(
            groups: arena.list(placed), group_count: placed.count, pixel: Float(context.pixelLength), encoding: context.destination.stored(in: target.pixelFormat).displayEncoding,
            cleared: isCleared ? 1 : 0, reserved: 0)
        let reading = pictures.enumerated().compactMap { index, picture in
            effect_layer_sheet_role(rawValue: effect_layer_sheet_role.pictures.rawValue + UInt32(index)).map { role in (role, Pass.Plan.Resource?.some(.texture(picture))) }
        }
        return Pass.Plan(
            size: SIMD2(target.width, target.height), reading: Dictionary(uniqueKeysWithValues: reading), writing: [effect_layer_sheet_role.target: .texture(target)],
            library: .bundle(EffectLibrary.bundle)
        ) { request, storage, bytes, refusal in withExtendedLifetime(arena) { unsafe withUnsafePointer(to: sheet) { sheet in unsafe effect_layer_sheet_plan(sheet, request, storage, bytes, refusal) } } }
    }
}

// --- [DOCUMENTS] -----------------------------------------------------------------------

extension RegionPicture: Codable {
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GROUPS]

extension RegionGroup {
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

    public func spread(in context: EffectContext = .idle) -> CGFloat {
        let arena = RecordArena()
        let thrown = unsafe isDrawable ? layer.lowered(in: EffectFrame(bounds: frame, context: context), by: arena).layer.reach(in: frame.size).thrown : 0
        return withExtendedLifetime(arena) { CGFloat(thrown) }
    }

    internal var isDrawable: Bool { !frame.isNull && !frame.isInfinite && !frame.isEmpty && opacity > 0 }

    internal var effects: [any Effect] { [layer] + (picture?.effects ?? []) }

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
            group.layer.styles = (layer.styles.contains(where: \.fillsRegion) ? [.fill()] : []) + layer.styles.map(\.solid)
            group.picture = picture?.withoutTransparency
        }
    }

    internal func opening(in frame: EffectFrame) -> Float {
        let depths = layer.styles.compactMap(\.depth)
        let depth = max(depths.max() ?? 0, 0)
        switch (layer.outline, layer.surface, picture) {
        case (.bounds, nil, nil) where depths.count == layer.styles.count: return effect_layer_opening(0, depth)
        case (.figures, nil, nil) where depths.count == layer.styles.count:
            let regions = layer.outline.edge(in: frame).regions
            let inset = regions.count == 1 ? regions[0].inset(within: frame.bounds.size) : nil
            return inset.map { inset in inset + effect_layer_opening(regions[0].radii.max(), depth) } ?? -1
        case (_, _, _): return -1
        }
    }
}

extension effect_layer_region {
    fileprivate func inset(within size: CGSize) -> Float? {
        let isPlain = sides == 0 && tracing == .none && growth == 0 && hole <= 0 && (arc.y <= 0 || arc.y >= 1)
        return isPlain ? max(rectangle.x, rectangle.y, Float(size.width) - rectangle.x - rectangle.z, Float(size.height) - rectangle.y - rectangle.w) : nil
    }
}

extension LayerStyle {
    fileprivate var fillsRegion: Bool { line == nil && style.side == effect_layer_style_side_over }

    fileprivate var solid: Self {
        with { style in
            style.line = line.map { line in
                var line = line
                line.line.opacity.replace(with: 1, where: line.line.opacity .> 0)
                return line
            }
        }
    }

    fileprivate var depth: Float? {
        switch (line, style.side) {
        case (let line?, _): effect_layer_line_reach(line.line, -1) + max(abs(style.offset.x), abs(style.offset.y)) + max(-style.spread, 0)
        case (nil, effect_layer_style_side_around): 0
        case (nil, _): nil
        }
    }
}

extension RecordArena {
    @unsafe fileprivate func record<Record: BitwiseCopyable>(_ record: Record) -> UnsafePointer<Record> { unsafe UnsafePointer(list([record]).unsafelyUnwrapped) }
}

// --- [PICTURES]

extension RegionPicture: Equatable {
    public static func == (left: Self, right: Self) -> Bool {
        switch (left, right) {
        case (.picture(let held), .picture(let other)): held == other
        case (.sheet(let held), .sheet(let other)): held == other
        case (.change(let held, let leaving, let arriving, let progress, let place), .change(let other, let first, let second, let share, let frame)):
            held.matches(other) && leaving == first && arriving == second && progress == share && place == frame
        case (.picture, _), (.sheet, _), (.change, _): false
        }
    }
}

extension PairedTransition {
    fileprivate var effect: any Effect { frame(at: 0) }

    fileprivate func matches(_ other: any PairedTransition) -> Bool { self == other as? Self }
}

extension RegionPicture {
    fileprivate var effects: [any Effect] {
        switch self {
        case .picture: []
        case .sheet(let groups): groups.flatMap(\.effects)
        case .change(let transition, let leaving, let arriving, _, _): [transition.effect] + leaving.effects + (arriving?.effects ?? [])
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
        let (context, form) = (frame.context, metal_pixel_encoding(space: frame.context.destination))
        let pixels = SIMD2(Int((size.width / context.pixelLength).rounded(.up)), Int((size.height / context.pixelLength).rounded(.up)))
        func blank(_ extent: SIMD2<Int>, _ graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
            let format = textures.destination.pixelFormat
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(extent.x, 1), height: max(extent.y, 1), mipmapped: false)
            (descriptor.usage, descriptor.storageMode) = ([.shaderRead, .shaderWrite, .renderTarget], .private)
            return try graph.texture(descriptor, label: "Effects.RegionPicture")
        }
        switch self {
        case .picture(let picture):
            switch try graph.texture(of: picture, as: form, over: textures, in: frame) {
            case let texture?: return texture
            case nil: throw .unmet(.requiredInput)
            }
        case .sheet(let groups):
            let page = try blank(pixels, &graph)
            let shown = EffectFrame(covering: page, showing: size, context: context, budget: frame.budget)
            try RegionSheet(groups: groups).encode(EffectTextures(destination: page, session: textures.session), in: shown, into: &graph)
            return page
        case .change(let transition, let leaving, let arriving, let progress, let place):
            let first = try leaving.drawn(over: place?.size ?? size, in: frame, by: textures, into: &graph)
            let second = try arriving.map { picture throws(RenderingError) in try picture.drawn(over: place?.size ?? size, in: frame, by: textures, into: &graph) }
            let most = [second].compactMap(\.self).reduce(SIMD2(first.width, first.height)) { most, picture in pointwiseMax(most, SIMD2(picture.width, picture.height)) }
            let page = try blank(place == nil ? most : pixels, &graph)
            let shown = EffectFrame(covering: page, showing: size, layer: place, context: context, budget: frame.budget)
            try transition.encode(from: first, progress: progress, into: page, graph: &graph, to: second, pixels: (form, form, form), in: shown)
            return page
        }
    }
}
