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

    @Init(label: "_") public var amount: Amount = .even(.share(0.006))
    public var look: imaging_defocus = .portrait
    public var opening: FieldPicture? = nil
    public var behind: FieldPicture? = nil
    public var grain: FieldPicture? = nil

    public var appliesLimit: Bool { true }
    public var drivers: EffectDriver { Varying(1, follows: amount.meters).drivers.union([opening, behind, grain].compactMap(\.self).drivers) }

    internal func record(over size: CGSize, in frame: EffectFrame, share: Double = 1) -> imaging_defocus {
        var record = look
        record.lens = look.lens.stopped(over: size, pixelLength: frame.context.pixelLength)
        record.time = Float(frame.context.time)
        switch amount {
        case .even(let radius):
            record.radius = Float(frame.points(radius) * share / Double(max(size.height, .leastNormalMagnitude)))
            record.limit = abs(record.radius)
        case .depth: record.strength *= Float(share)
        }
        return record
    }

    // --- [VIEWS]

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let record = record(over: frame.bounds.size, in: frame)
        let held = record.held
        let widest = Float(frame.bounds.height) * held.limit * imaging_defocus_spread(held.lens.pupil, held.channel_scale)
        let members = Varying(1, follows: amount.meters).members(at: \effect_defocus.depth, reach: .element)
        let readsTextures = opening != nil || behind != nil || grain != nil || !imaging_lens_glass_clear(record.lens.glass)
        return EffectDraw(
            effect_defocus(defocus: record, depth: members.isEmpty ? -1 : 0), members: members, reach: .square(widest), spread: .zero, dithers: true, refusal: readsTextures ? .textureInputs : nil)
    }

    // --- [WINDOWS]

    private static let far: [imaging_defocus_role: MTLPixelFormat] = [.front: .rgba16Float, .front_radius: .rg16Float, .back: .rgba16Float, .back_radius: .rg16Float]

    private func reach(in frame: EffectFrame, halved halvings: Int, holdsFar: Bool = false, makesFar: Bool = false) throws(RenderingError) -> PictureWindows.Reach {
        let read: [imaging_defocus_role: Bool] = [.scene: true, .depth: amount.meters != nil, .aperture: opening != nil, .behind: behind != nil, .grain: grain != nil]
        let given: [imaging_defocus_role] = Array(read.filter { _, isRead in isRead }.keys)
        let roles: [imaging_defocus_role] = holdsFar ? given + Array(Self.far.keys) : given
        let record = record(over: frame.bounds.size, in: frame).held
        return try record.plan(size: frame.pixels, reading: .expected(roles), halved: halvings, making: makesFar ? Set(Self.far.keys) : []).reach
    }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { try reach(in: frame, halved: frame.held?.halvings ?? 0, holdsFar: frame.held != nil) }

    private func far(
        beside frame: EffectFrame, halved halvings: Int, of textures: EffectTextures, in graph: borrowing PassGraph
    ) throws(RenderingError) -> [imaging_defocus_role: any MTLTexture] {
        try textures.standing(Self.self, Self.far, size: (frame.pixels &+ ((1 << halvings) - 1)) &>> SIMD2(repeating: halvings), in: graph)
    }

    // --- [TEXTURES]

    private func measured(
        _ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> (record: imaging_defocus, measures: [imaging_defocus_role: any MTLTexture]) {
        let share = try textures.share(in: frame, into: &graph)
        let depth = try amount.meters.map { meters throws(RenderingError) in try graph.picture(of: meters, over: textures, in: frame) }
        let own: [imaging_defocus_role: (any MTLTexture)?] = [.depth: depth, .share: share.picture, .aperture: try graph.texture(of: opening, over: textures, in: frame)]
        let beside: [imaging_defocus_role: any MTLTexture] = try graph.textures(of: [.behind: behind, .grain: grain], over: textures, in: frame)
        let record = record(over: frame.size(of: try textures.content()), in: frame, share: share.value).held
        return (record, own.compactMapValues(\.self).merging(beside) { own, _ in own })
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (record, measures) = try measured(textures, in: frame, into: &graph)
        let halvings = try sweeps(in: frame).isEmpty ? 0 : frame.held?.halvings ?? 0
        let far = try halvings == 0 ? [:] : far(beside: frame, halved: halvings, of: textures, in: graph)
        let part = frame.part ?? (.init(), .init())
        try EffectLibrary.filter(Self.self, source: textures.content(), destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in
            let read = measures.merging(far) { _, far in far }.merging([.scene: input]) { _, light in light }
            return [.plan(record.plan(reading: read.mapValues { texture in .texture(texture) }, halved: halvings, from: part.origin, in: part.whole, writing: [.picture: .texture(output)]))]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Defocus: SweptEffect {
    internal func sweeps(in frame: EffectFrame) throws(RenderingError) -> [EffectSweep] {
        switch frame.held?.halvings {
        case nil: return []
        case let halvings?:
            let isSpread = try reach(in: frame) != reach(in: frame, halved: 0)
            let gathered = try isSpread ? [reach(in: frame, halved: halvings, makesFar: true)] : []
            return gathered.map { reach in
                EffectSweep(reach: reach) { textures, frame, window, graph throws(RenderingError) in try gather(textures, in: frame, over: window, halved: halvings, into: &graph) }
            }
        }
    }

    private func gather(
        _ textures: EffectTextures, in frame: EffectFrame, over window: PictureWindows.Window, halved halvings: Int, into graph: inout PassGraph
    ) throws(RenderingError) {
        let far = try far(beside: frame, halved: halvings, of: textures, in: graph)
        let (record, measures) = try measured(textures, in: frame, into: &graph)
        let light = try textures.working(.linear, in: frame, into: &graph).picture
        let small = window.halved(halvings)
        let drawn = try far.mapValues { whole throws(RenderingError) in try graph.effectTexture(like: whole, size: small.size, label: "Effects.Defocus.Far") }
        let read = measures.merging([.scene: light]) { _, light in light }
        let gathering = record.plan(
            size: window.size, reading: read.mapValues { texture in .texture(texture) }, halved: halvings, from: window.origin, in: shading_kernel_origin(frame.pixels),
            writing: drawn.mapValues { texture in .texture(texture) })
        let laid: [Pass] = far.compactMap { role, whole in drawn[role].map { part in Pass.copy(from: part, region: small.shown, to: whole, at: small.place) } }
        let passes: [Pass] = [.plan(gathering)] + laid
        try graph.encode(passes)
    }
}
