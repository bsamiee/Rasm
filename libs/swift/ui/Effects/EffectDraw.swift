internal import Algorithms
public import Containers
public import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Foundation
internal import Imaging
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public protocol DrawnEffect: InlineSurfaceEffect, ComputeEffect {
    func draw(in frame: EffectFrame) -> EffectDraw
    func draws(in frame: EffectFrame) -> [EffectDraw]
}

extension DrawnEffect {
    public var appliesLimit: Bool { true }

    public func draws(in frame: EffectFrame) -> [EffectDraw] { [draw(in: frame)] }
    public func passes(in frame: EffectFrame) -> [EffectPass] { [.draws(draws(in: frame))] }
    public func inlinePass(in frame: EffectFrame) -> InlinePass { draw(in: frame).inline(in: frame) }
    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { refusals(of: draws(in: frame)) }
    func refusals(of draws: [EffectDraw]) -> [RenderingError.Refusal] { draws.flatMap(\.refusals).uniqued(on: \.place) }
    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { try reach(of: draws(in: frame), in: frame) }

    func reach(of stated: [EffectDraw], in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        let draws = stated.flatMap(\.steps)
        return try draws.folded(from: PictureWindows.Reach.zero) { total, draw throws(RenderingError) in try total + draw.reach(in: frame, passes: draws.count) }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try encode(draws(in: frame), textures, in: frame, into: &graph) }

    func encode(_ stated: [EffectDraw], _ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let draws = stated.flatMap { draw in (textures.limit.map(draw.limited) ?? draw).steps }
        let split = draws.count > 1
        try textures.with { $0.limit = split ? draws.first?.mixing : nil }.mixed(in: frame, into: &graph) { textures, frame, graph throws(RenderingError) in
            let pictures = try graph.effectPath(from: textures.content(), into: textures.destination, passes: draws.count, label: "Effects.Step")
            try zip(draws.isEmpty ? [.unchanged] : draws, pictures.adjacentPairs()).forEach { draw, ends throws(RenderingError) in
                try (split ? draw.unlimited : draw).encode(textures.with { ($0.source, $0.destination) = ends }, in: frame, passes: draws.count, into: &graph)
            }
        }
    }
}

public protocol RenderedEffect: DrawnEffect {}

extension RenderedEffect {
    public var appliesLimit: Bool { false }

    public func reach(in _: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { .whole }
}

public struct EffectDraw: Editable, Sendable {
    static let unchanged = Self(effect_image())
    static let plain = Shader(function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: unchanged.view), arguments: [])
    static let blank = Image(size: CGSize(width: 1, height: 1), colorMode: .extendedLinear) { _ in }
    static let destinationColorProbes = [Color(.sRGBLinear, white: 0.25), Color(.sRGBLinear, red: 1, green: 0, blue: 0)]

    public var usesPyramid = false

    private let bundle: ShaderBundle
    private let dithers: Bool
    private(set) var authored: AuthoredRecord
    private let palette: [EffectContext.ResolvedColor]
    private let picture: FieldPicture?
    private let reach: CGSize?
    private let spread: CGSize
    private let reads: [any MTLTexture]
    private let needsTextures: Bool
    private let time: Double?
    private var limit: EffectLimit?
    private var refusal: RenderingError?
    private let stated: [RenderingError.Refusal]
    var edges: (across: shading_texture_wrap, down: shading_texture_wrap) = (.clamp, .clamp)
    var rows: (@Sendable (_ share: Double) -> [Self])?
    private var rowed: EffectNumber?

    private var view: String { "\(authored.name)_view" }
}

extension EffectDraw {
    public init<Record: BitwiseCopyable>(
        _ record: Record, in bundle: ShaderBundle = EffectLibrary.bundle, storage: RecordStorage<Record>? = nil, members: [FieldMember<Record>] = [], payload: RecordRows = RecordRows(),
        colors: [SIMD4<Float>] = [], picture: FieldPicture? = nil, reach: CGSize? = nil, spread: CGSize? = nil, reads: [any MTLTexture] = [], time: Double? = nil, dithers: Bool = false,
        refusal: RenderingError? = nil, refusals: [RenderingError.Refusal] = []
    ) {
        self.init(
            record, in: bundle, storage: storage, members: members, payload: payload, palette: colors.map(EffectContext.ResolvedColor.init(displayP3:)), picture: picture, reach: reach, spread: spread,
            reads: reads, time: time, dithers: dithers, refusal: refusal, refusals: refusals)
    }

    init<Record: BitwiseCopyable>(
        _ record: Record, in bundle: ShaderBundle = EffectLibrary.bundle, storage: RecordStorage<Record>? = nil, members: [FieldMember<Record>] = [], payload: RecordRows = RecordRows(),
        palette: [EffectContext.ResolvedColor], picture: FieldPicture? = nil, reach: CGSize? = nil, spread: CGSize? = nil, reads: [any MTLTexture] = [], time: Double? = nil, dithers: Bool = false,
        refusal: RenderingError? = nil, refusals: [RenderingError.Refusal] = []
    ) {
        self.init(
            authored: AuthoredRecord(record, members, storage: storage).followed(by: payload), in: bundle, palette: palette, picture: picture, reach: reach, spread: spread, reads: reads, time: time,
            dithers: dithers, refusal: refusal, refusals: refusals)
    }

    init(
        authored: AuthoredRecord, in bundle: ShaderBundle = EffectLibrary.bundle, palette: [EffectContext.ResolvedColor] = [], picture: FieldPicture? = nil, reach: CGSize? = nil,
        spread: CGSize? = nil, reads: [any MTLTexture] = [], needsTextures: Bool = false, time: Double? = nil, dithers: Bool = false, refusal: RenderingError? = nil,
        refusals: [RenderingError.Refusal] = []
    ) {
        self.init(
            bundle: bundle, dithers: dithers, authored: authored, palette: palette, picture: picture, reach: reach, spread: spread ?? reach ?? .zero, reads: reads,
            needsTextures: needsTextures || !reads.isEmpty, time: time, limit: nil, refusal: refusal, stated: refusals)
    }

    var refusals: [RenderingError.Refusal] { [refusal?.refusal].compactMap(\.self) + stated + authored.refusals }
    var isActive: Bool { !(authored.name == Self.unchanged.authored.name && bundle == EffectLibrary.bundle && picture == nil && reach == nil && !dithers) }

    func refused(by error: RenderingError) -> Self { with { draw in draw.refusal = error } }

    // --- [LIMITS]

    fileprivate var mixing: EffectLimit? { limit.flatMap { limit in limit.isWhole ? nil : limit } }
    fileprivate var unlimited: Self { with { draw in draw.limit = nil } }

    fileprivate var steps: [Self] {
        let taken = rows.flatMap { rows in mixing?.scalesReach == false ? nil : rows(mixing?.mix.value ?? 1) }
        return taken ?? [rowed.map { number in refused(by: number.absent) } ?? self]
    }

    func limited(by outer: EffectLimit) -> Self { with { draw in draw.limit = limit?.within(outer) ?? outer } }

    // --- [NUMBERS]

    func draws(_ record: String) -> Bool { authored.name == record || rows?(1).contains { row in row.draws(record) } == true }

    func driven(by number: EffectNumber) -> Self {
        switch rows {
        case _ where authored.name == number.record:
            with { draw in
                let member = number.member(of: authored.layout)
                (draw.authored, draw.rows, draw.refusal) = (member.map(authored.adding) ?? authored, nil, member == nil ? number.absent : refusal)
            }
        case let rows? where rows(1).contains(where: { row in row.draws(number.record) }):
            with { draw in
                draw.rowed = number
                draw.rows = { share in rows(share).map { row in row.driven(by: number) } }
            }
        default: self
        }
    }

    // --- [LOWERING]

    struct Placed {
        let placement: effect_placement
        let record: Data
        let chain: Data
        let kinds: UInt32
        let pictures: [FieldPicture]
        let reach: CGFloat

        func function(_ name: String) -> String { chain.isEmpty ? name : "\(name)_varied" }
    }

    func placed(
        in frame: EffectFrame, passes: Int, on isTexture: Bool = false, encoding: shading_color_encoding = .init(), limit outer: EffectLimit? = nil, isSketched: Bool = false,
        preparing prepare: (Field) throws(RenderingError) -> Field? = { _ throws(RenderingError) in nil }
    ) throws(RenderingError) -> Placed {
        try RenderingError.require(frame.isMeasured, .parameters)
        let limit = limit?.within(outer) ?? outer ?? EffectLimit()
        let now = time ?? frame.context.time
        let placement = effect_placement(
            mix: Float(limit.mix.value), masked: limit.mix.control == nil ? 0 : 1, keeps_reach: limit.keepsReach ? 1 : 0, reads: UInt32(clamping: frame.reads(passes: passes)), shutter: 0,
            blending: try limit.space.parameters(limit.blend), margin: frame.margin, spread: SIMD2(Float(spread.width), Float(spread.height)), time: Float(now), texel: frame.texel, encoding: encoding,
            image: 0, chain: 0, across: edges.across, down: edges.down, backing: .white, apart: 0)
        let heading = AuthoredRecord(placement, limit.mix.members(at: \.mix))
        try RenderingError.require(none: (heading.refusals + refusals).filter { refusal in refusal.reason == .invalid })
        let lowered = try authored.lowered(behind: heading, under: FieldConditions(extent: frame.bounds.size.extent, time: now, isSketched: isSketched), types: .keys, preparing: prepare)
        let existing = isTexture && picture?.holds == .color ? nil : picture.flatMap { lowered.pictures.firstIndex(of: $0) }
        let pictures = (existing == nil ? picture : nil).map { lowered.pictures + [$0] } ?? lowered.pictures
        try RenderingError.require(pictures.count <= Int(UInt32.max), .capacity(pictures.count, limit: Int(UInt32.max)))
        var settled = lowered.heading(as: effect_placement.self)
        settled.image = picture == nil ? 0 : UInt32(existing.map { $0 + 1 } ?? pictures.count)
        return Placed(placement: settled, record: lowered.bytes, chain: lowered.chain, kinds: lowered.kinds, pictures: pictures, reach: CGFloat(lowered.reach))
    }

    // --- [DRAWING]

    public func inline(in frame: EffectFrame, passes: Int = 1) -> InlinePass {
        let waits = SubmissionWaits(showsEarlier: true)
        do throws(RenderingError) {
            let pass = try waits.collecting { () throws(RenderingError) -> InlinePass in
                let (shader, added) = try shader(in: frame, passes: passes, from: frame.window)
                return switch reach {
                case let reach?: .layer(shader, maxSampleOffset: reach, spread: spread).checked(within: frame.readable, fieldReach: added)
                case nil: added == 0 && spread == .zero ? .color(shader) : .unsupported(.samplingExtent)
                }
            }
            frame.grids?.refresh(FieldGrids.Reader(authored.name, of: authored), after: waits)
            return pass
        } catch {
            let awaited: String? =
                switch error {
                case .unmet(.measuredField(let name)): name
                default: waits.blocks(error) ? "\(error)" : nil
                }
            return awaited.flatMap { name in frame.grids?.pass(awaiting: FieldGrids.Reader(name, of: authored), after: waits) } ?? .unsupported(error)
        }
    }

    func image(in frame: EffectFrame) throws(RenderingError) -> Image {
        let size = frame.bounds.size
        let shader = try shader(in: frame, passes: 1, from: frame.bounds.origin).shader
        return Image(size: size, colorMode: .extendedLinear) { context in
            context.addFilter(.colorShader(shader))
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
        }
    }

    private func shader(in frame: EffectFrame, passes: Int, from window: CGPoint?) throws(RenderingError) -> (shader: Shader, reach: CGFloat) {
        try (refusal ?? (needsTextures ? .textureInputs : nil))?.raise()
        let placed = try placed(in: frame, passes: passes)
        let (layer, count, limit) = (frame.bounds, max(placed.record.count, palette.count + Self.destinationColorProbes.count), Int(Int32.max))
        try RenderingError.require(count <= limit, .capacity(count, limit: limit))
        let bounds = window.map { window in Shader.Argument.float4(layer.minX - window.x, layer.minY - window.y, layer.width, layer.height) } ?? .boundingRect
        let packed = try placed.pictures.packed(in: frame)
        var shader = Shader(
            function: ShaderFunction(library: bundle == EffectLibrary.bundle ? EffectLibrary.shaderLibrary : .bundle(bundle.resources), name: placed.function(view)),
            arguments: [
                bounds, .data(placed.record), .colorArray(Self.destinationColorProbes + palette.map(\.color)), .image(packed.image ?? Self.blank),
                .data(try placed.placement.laid(packed.parts, chain: placed.chain))
            ])
        shader.dithersColor = dithers
        return (shader, placed.reach)
    }

    // --- [ENCODING]

    func reach(in frame: EffectFrame, passes: Int = 1) throws(RenderingError) -> PictureWindows.Reach {
        var isUnbounded = false
        let placed = try placed(in: frame, passes: passes, on: true, isSketched: true) { field throws(RenderingError) in
            isUnbounded = isUnbounded || field.readsContent
            return Field.value(0)
        }
        let (reach, pitch) = (reach ?? .zero, frame.pixelSize)
        let texels = SIMD2(Double((reach.width + placed.reach) / pitch.width), Double((reach.height + placed.reach) / pitch.height))
        let bounded = all(texels .>= .zero) && all(texels .< SIMD2(repeating: Double(Int32.max)))
        return usesPyramid || isUnbounded || !bounded ? .whole : PictureWindows.Reach(margin: SIMD2<Int>(texels.rounded(.up)))
    }

    func encode(_ textures: EffectTextures, in frame: EffectFrame, passes: Int = 1, into graph: inout PassGraph) throws(RenderingError) {
        try refusal.flatMap { refusal in refusal == .samplingExtent ? nil : refusal }?.raise()
        let destination = textures.destination
        let stored = frame.context.destination.stored(in: destination.pixelFormat)
        let placed = try placed(in: frame, passes: passes, on: true, encoding: stored.displayEncoding, limit: textures.limit) { field throws(RenderingError) in
            frame.laid(try graph.picture(of: field, over: textures, format: destination.pixelFormat.working(on: destination.device), in: frame))
        }
        let (given, space) = (shading_color_pixel(space: frame.context.destination), shading_color_pixel(space: stored))
        let levels = try usesPyramid && frame.part == nil && destination.extent.max() > 1 ? graph.leveled(textures.source, encodedAs: given) : nil
        let source = try levels != nil && space.encoding.transfer == .linear ? levels : textures.source.map { source throws(RenderingError) in try graph.sampled(source, from: given, to: space) }
        let held = try placed.pictures.enumerated().map { index, picture throws(RenderingError) -> (texture: (any MTLTexture)?, part: PicturePart) in
            let image = index + 1 == placed.placement.image
            let samples = try image && picture.holds == .data && !destination.device.supports32BitFloatFiltering ? picture.numbers() : nil
            switch samples {
            case let samples?: return (nil, PicturePart(samples: samples))
            case nil where image && picture.holds == .color: return (try graph.opened(picture, as: space, over: textures, in: frame), PicturePart())
            case nil:
                let texture = try graph.whole(picture, over: textures, in: frame)
                return (texture, PicturePart(area: try PicturePart.area(of: picture.part, in: texture.extent)))
            }
        }
        let indirect = held.compactMap(\.texture)
        let inputs = chain([source, levels].lazy.compactMap(\.self), chain(reads, indirect))
        let isStaged = !destination.allows(.shaderWrite) || inputs.contains { StorageIdentity.overlaps($0, destination) }
        let format = destination.pixelFormat.working(on: destination.device, including: source?.pixelFormat)
        let output = try isStaged ? graph.effectTexture(like: destination, format: format, label: "Effects.Draw") : destination
        let capacity = min(Int(UInt32.max), destination.device.maxBufferLength)
        try RenderingError.require(placed.record.count <= capacity, .capacity(placed.record.count, limit: capacity))
        let placement = try placed.placement.laid(held.map(\.part), chain: placed.chain, limit: capacity)
        let most = min(Int(UInt32.max), destination.device.maxBufferLength / MemoryLayout<SIMD4<Float16>>.stride)
        try RenderingError.require(palette.count <= most, .capacity(palette.count, limit: most))
        let peak = SIMD4(repeating: Float(Float16.greatestFiniteMagnitude))
        let colors = palette.map { color in SIMD4<Float16>(color.premultiplied(in: stored).clamped(lowerBound: -peak, upperBound: peak)) }
        let images = held.map { $0.texture?.gpuResourceID ?? MTLResourceID() }
        let counts = SIMD4(UInt32(placement.count), UInt32(placed.record.count), UInt32(palette.count), UInt32(held.count))
        func upload<Element: BitwiseCopyable>(_ values: Span<Element>, reading textures: [any MTLTexture] = []) throws(RenderingError) -> Pass.Argument {
            let accesses = textures.map { texture in PassResourceUsage(resource: texture, access: .read(stages: .dispatch)) }
            let slice = try graph.scratch.allocate(values, alignment: RecordArena.alignment)
            return .buffer(slice.buffer, offset: slice.offset, length: slice.byteCount, accesses: accesses)
        }
        let inks = try colors.isEmpty ? upload(Span(ofOne: SIMD4<Float16>.zero)) : upload(colors.span)
        let pictures = try images.isEmpty ? upload(Span(ofOne: MTLResourceID())) : upload(images.span, reading: indirect)
        let bindings = try Pass.bindings([output, source, levels], buffers: [upload(placement.span), upload(placed.record.span, reading: reads), inks, pictures, upload(Span(ofOne: counts))])
        let constants: [Int: FunctionConstantValue] = placed.chain.isEmpty ? [:] : [Int(field_kinds_constant): .uint32(placed.kinds)]
        let library: Pass.Library = bundle == EffectLibrary.bundle ? EffectLibrary.planLibrary : .bundle(bundle)
        try graph.encode(Pass(placed.function(authored.name), bindings: bindings, library: library, constants: constants), label: "Effects.\(authored.name)")
        try textures.present(output, as: space, in: frame, into: &graph)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [EffectDraw] {
    var steps: [(EffectFrame) -> InlinePass] {
        let steps = flatMap(\.steps)
        return steps.count > 1 && steps[0].mixing != nil ? [{ _ in .unsupported(.dependentLimit) }] : steps.map { draw in { frame in draw.inline(in: frame, passes: steps.count) } }
    }
}

extension Angle { var direction: SIMD2<Float> { SIMD2(Float(cos(radians)), Float(sin(radians))) } }

extension CGSize {
    static func square(_ points: Float) -> Self { Self(width: CGFloat(points), height: CGFloat(points)) }

    func covering(_ other: Self) -> Self { Self(width: max(width, other.width), height: max(height, other.height)) }
}
