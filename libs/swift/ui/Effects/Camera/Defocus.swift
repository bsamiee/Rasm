internal import CoreGraphics
internal import EffectsLayout
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Defocus: RenderedEffect {
    public enum Amount: Equatable, Sendable {
        case even(EffectLength)
        case depth(Field)

        fileprivate var field: Field? {
            switch self {
            case .even: nil
            case .depth(let meters): meters
            }
        }
    }

    @Init(label: "_") public var amount: Amount = .even(.share(0.006))
    public var look: imaging_defocus = .portrait
    public var closing: imaging_iris_closing = .init()
    public var opening: (any MTLTexture)? = nil
    public var behind: (any MTLTexture)? = nil
    public var grain: (any MTLTexture)? = nil

    public var appliesLimit: Bool { true }
    public var drivers: EffectDriver { amount.field?.isMoving == true ? .clock : [] }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.amount == rhs.amount && identical(lhs.look, rhs.look) && identical(lhs.closing, rhs.closing) && lhs.opening === rhs.opening && lhs.behind === rhs.behind && lhs.grain === rhs.grain
    }

    private func record(over size: CGSize, in frame: EffectFrame, share: Double = 1) -> imaging_defocus {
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
        let widest = Float(frame.bounds.height) * record.limit * lens_reach(record.lens.pupil) * record.channel_scale.max()
        let (depth, members): (Float, [FieldMember<effect_defocus>]) =
            switch amount {
            case .even: (-1, [])
            case .depth(let meters): (0, [.varying(\.depth, following: Following(meters, reach: .element))])
            }
        let readsTextures = opening != nil || behind != nil || grain != nil || !lens_glass_clear(record.glass)
        return EffectDraw(
            CameraFunction.defocus, effect_defocus(defocus: record, depth: depth), members: members, reach: .square(widest), spread: .zero, inlineFailure: readsTextures ? .textureInputs : nil)
    }

    // --- [TEXTURES]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let share = try textures.share(in: frame, into: &graph)
        let record = record(over: frame.context.size(of: source), in: frame, share: share.value)
        let depth = try amount.field.map { meters throws(RenderingError) in try graph.prepared(meters, over: source, like: source, format: .r32Float, in: frame) }
        let measures: [imaging_defocus_role: (any MTLTexture)?] = [.depth: depth, .share: share.picture, .aperture: opening, .behind: behind, .grain: grain]
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in [.plan(record.plan(of: input, reading: measures.compactMapValues(\.self), into: output))]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Defocus {
    public static var defocus: Self { Self() }
    public static func defocus(radius: EffectLength) -> Self { Self(.even(radius)) }
}
