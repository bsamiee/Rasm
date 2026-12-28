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
    public var closing: imaging_iris_closing = .init()
    public var opening: FieldPicture? = nil
    public var behind: FieldPicture? = nil
    public var grain: FieldPicture? = nil

    public var appliesLimit: Bool { true }
    public var drivers: EffectDriver { Varying(1, follows: amount.meters).drivers }

    internal func record(over size: CGSize, in frame: EffectFrame, share: Double = 1) -> imaging_defocus {
        var record = look
        record.lens = look.lens.filming(size, pixelLength: frame.context.pixelLength)
        record.lens.pupil = look.lens.pupil.closed(to: look.lens.focus.f_number, as: closing)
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
        let readsTextures = opening != nil || behind != nil || grain != nil || !lens_glass_clear(record.lens.glass)
        return EffectDraw(
            effect_defocus(defocus: record, depth: members.isEmpty ? -1 : 0), members: members, reach: .square(widest), spread: .zero, dithers: true, refusal: readsTextures ? .textureInputs : nil)
    }

    // --- [TEXTURES]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let share = try textures.share(in: frame, into: &graph)
        let record = record(over: frame.context.size(of: source), in: frame, share: share.value).held
        let depth = try amount.meters.map { meters throws(RenderingError) in try graph.picture(of: meters, over: textures, in: frame) }
        let own: [imaging_defocus_role: (any MTLTexture)?] = [.depth: depth, .share: share.picture, .aperture: try graph.texture(of: opening, over: textures, in: frame)]
        let beside: [imaging_defocus_role: any MTLTexture] = try graph.textures(laying: [.behind: behind, .grain: grain], over: textures, in: frame)
        let measures = own.compactMapValues(\.self).merging(beside) { own, _ in own }
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in [.plan(record.plan(of: input, reading: measures, into: output))]
        }
    }
}
