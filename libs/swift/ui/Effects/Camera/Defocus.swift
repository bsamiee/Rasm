internal import CoreGraphics
internal import EffectsLayout
internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Defocus: RenderedEffect {
    @TaggedCodable(tag: "kind") public enum Amount: Equatable, Sendable {
        case even(_ radius: EffectLength)
        case depth(_ meters: Following)

        fileprivate var meters: Following? {
            switch self {
            case .even: nil
            case .depth(let meters): meters
            }
        }
    }

    private static let far: [imaging_defocus_role: MTLPixelFormat] = [.front: .rgba16Float, .front_radius: .rg16Float, .back: .rgba16Float, .back_radius: .rg16Float]

    @Init(label: "_") public var amount: Amount = .even(.share(0.006))
    public var look: imaging_defocus = .portrait
    public var opening: FieldPicture? = nil
    public var behind: FieldPicture? = nil
    public var grain: FieldPicture? = nil

    public var appliesLimit: Bool { true }
    private var pictures: [FieldPicture] { [opening, behind, grain].compactMap(\.self) }
    public var drivers: EffectDriver { (amount.meters?.field.drivers ?? []).union(pictures.drivers) }
    public var authoredColors: [EffectColor] { (amount.meters?.authoredColors ?? []) + pictures.authoredColors }

    func record(in frame: EffectFrame, source: (any MTLTexture)? = nil) -> imaging_defocus {
        let share = frame.share.value
        var record = look
        record.lens = look.lens.stopped(over: frame.pixels(of: source))
        record.time = Float(frame.context.time)
        switch amount {
        case .even(let radius):
            let height = source.map { picture in frame.size(of: picture).height } ?? frame.bounds.height
            record.radius = Float(frame.points(radius) * share / Double(max(height, .leastNormalMagnitude)))
            record.limit = abs(record.radius)
        case .depth: record.strength *= Float(share)
        }
        return record
    }

    // --- [VIEWS]

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let record = record(in: frame)
        let held = record.held
        let widest = Float(frame.bounds.height) * held.limit * imaging_defocus_spread(held.lens.pupil, held.channel_scale)
        let members = Varying(1, follows: amount.meters).members(at: \effect_defocus.depth, reach: .element)
        let readsTextures = opening != nil || behind != nil || grain != nil || !imaging_lens_glass_bare(record.lens.glass)
        return EffectDraw(
            effect_defocus(defocus: record, depth: members.isEmpty ? -1 : 0), members: members, reach: .square(widest), spread: .zero, dithers: true, refusal: readsTextures ? .textureInputs : nil)
    }

    // --- [WINDOWS]

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { try survey(in: frame).reach }

    private func reach(in frame: EffectFrame, halved halvings: Int, making made: Set<imaging_defocus_role> = []) throws(RenderingError) -> PictureWindows.Reach {
        let stated: [imaging_defocus_role: Bool] = [.scene: true, .share: frame.share.isSpatial, .depth: amount.meters != nil, .aperture: opening != nil, .behind: behind != nil, .grain: grain != nil]
        let held = halvings > 0 && made.isEmpty ? Array(Self.far.keys) : []
        let record = record(in: frame).held
        return try record.plan(size: frame.pixels, reading: .expected(stated.filter { _, isRead in isRead }.keys + held), halved: halvings, making: made).reach
    }

    private func survey(in frame: EffectFrame) throws(RenderingError) -> (halvings: Int, reach: PictureWindows.Reach) {
        let direct = try reach(in: frame, halved: 0)
        switch frame.held?.halvings {
        case let halvings? where 1...11 ~= halvings:
            let reduced = try reach(in: frame, halved: halvings)
            return (reduced == direct ? 0 : halvings, reduced)
        case .some, nil: return (0, direct)
        }
    }

    private func far(beside frame: EffectFrame, halved halvings: Int, of textures: EffectTextures, in graph: borrowing PassGraph) throws(RenderingError) -> [imaging_defocus_role: any MTLTexture] {
        let pixels = frame.pixels
        try RenderingError.require(pixels.min() > 0, .matchingExtent)
        let size = SIMD2(1 + ((pixels.x - 1) >> halvings), 1 + ((pixels.y - 1) >> halvings))
        return try textures.standing(Self.self, Self.far, size: size, in: graph)
    }

    // --- [TEXTURES]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try textures.drawing(in: frame, into: &graph) { share, textures, frame, graph throws(RenderingError) in
            let (record, measures) = try measured(textures, sharing: share, in: frame, into: &graph)
            let (halvings, part) = (try frame.held.map { _ throws(RenderingError) in try survey(in: frame).halvings } ?? 0, frame.part ?? (.init(), .init()))
            let far = try halvings == 0 ? [:] : far(beside: frame, halved: halvings, of: textures, in: graph)
            try textures.filter(in: frame, into: &graph) { input, output, _ throws(RenderingError) in
                let read = measures.merging(far) { _, far in far }.merging([.scene: input]) { _, light in light }
                return [.plan(record.plan(reading: .pictures(read), halved: halvings, from: part.origin, in: part.whole, writing: [.picture: .texture(output)]))]
            }
        }
    }

    private func measured(
        _ textures: EffectTextures, sharing share: EffectShare, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> (record: imaging_defocus, measures: [imaging_defocus_role: any MTLTexture]) {
        let depth = try amount.meters.map { meters throws(RenderingError) in try graph.picture(of: meters, over: textures, in: frame) }
        let own: [imaging_defocus_role: (any MTLTexture)?] = [.depth: depth, .share: share.picture, .aperture: try graph.texture(of: opening, over: textures, in: frame)]
        let beside: [imaging_defocus_role: any MTLTexture] = try graph.textures(of: [.behind: behind, .grain: grain], over: textures, in: frame)
        let record = try record(in: frame, source: textures.content()).held
        return (record, own.compactMapValues(\.self).merging(beside) { own, _ in own })
    }
}

extension Defocus: SweptEffect {
    func sweeps(in frame: EffectFrame) throws(RenderingError) -> [EffectSweep] {
        switch try survey(in: frame).halvings {
        case 0: return []
        case let halvings:
            let reach = try reach(in: frame, halved: halvings, making: Set(Self.far.keys))
            return [
                EffectSweep(reach: reach) { textures, frame, window, graph throws(RenderingError) in
                    let share = try textures.share(in: frame, into: &graph)
                    try gather(textures, sharing: share, in: frame.sharing(share), over: window, halved: halvings, into: &graph)
                }
            ]
        }
    }

    private func gather(
        _ textures: EffectTextures, sharing share: EffectShare, in frame: EffectFrame, over window: PictureWindows.Window, halved halvings: Int, into graph: inout PassGraph
    ) throws(RenderingError) {
        let far = try far(beside: frame, halved: halvings, of: textures, in: graph)
        let (record, measures) = try measured(textures, sharing: share, in: frame, into: &graph)
        let light = try textures.working(.linear, in: frame, into: &graph).picture
        let small = window.halved(halvings)
        let drawn = try far.mapValues { whole throws(RenderingError) in try graph.effectTexture(like: whole, size: small.size, label: "Effects.Defocus.Far") }
        let read = measures.merging([.scene: light]) { _, light in light }
        let gathering = record.plan(size: window.size, reading: .pictures(read), halved: halvings, from: window.origin, in: shading_kernel_origin(frame.pixels), writing: .pictures(drawn))
        let laid: [Pass] = far.compactMap { role, whole in drawn[role].map { part in Pass.copy(from: part, region: small.shown, to: whole, at: small.place) } }
        try graph.encode([.plan(gathering)] + laid)
    }
}
