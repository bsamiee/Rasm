internal import Algorithms
internal import EffectsLayout
internal import Encoding
internal import Imaging
internal import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
public import Rendering
internal import ShadingLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Glare: RenderedEffect {
    @TaggedCodable(tag: "kind") public enum Cause: Equatable, Sendable {
        case halo(share: SIMD3<Float> = SIMD3(repeating: 0.12), reach: EffectLength = .share(0.5), core: EffectLength = .share(0.001), falloff: Float = 0.25, channels: SIMD3<Float> = .one)
        case soft(share: SIMD3<Float>, deviation: EffectLength, channels: SIMD3<Float> = .one)
        case film(share: SIMD3<Float>, base: EffectLength = 0, index: Float = 1.5, sideInMeters: Float = 0.01, thicknessInMeters: Float = 0)
        case eye(years: Float = 35)
        case lobe(share: SIMD3<Float>, core: EffectLength, slope: Float, hole: EffectLength = 0, reach: EffectLength = 0)
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Air: Equatable, Sendable {
        public var extinction: SIMD3<Float> = SIMD3(repeating: 0.002)
        public var meters: Float = 100
        public var depth: Following? = nil
        public var asymmetry: Float = 0.9
    }

    public var causes: [Cause] = [.halo()]
    public var air: Air? = nil
    public var radian: EffectLength = .share(1)
    public var minimumPixels: Float = 1 / 1024
    public var threshold: Float = 0
    public var knee: Float = 0
    public var tint: EffectColor = .white
    public var restraint: Int = 1
    public var from: Following? = nil
    public var dirt: Varying = 0
    public var veil: Float = 0

    private var inputs: [Varying] { [Varying(1, follows: from), Varying(1, follows: air?.depth), dirt] }
    public var drivers: EffectDriver { EffectDriver(inputs.map(\.drivers)) }
    public var authoredColors: [EffectColor] { [tint] + inputs.flatMap(\.authoredColors) }

    private func record(
        in frame: EffectFrame, stored encoding: shading_color_encoding? = nil
    ) -> (glare: imaging_glare, stated: [(cause: imaging_glare_cause, reach: Double?, refusals: [RenderingError.Refusal])], excess: RenderingError?) {
        let (side, turned) = (Float(frame.pixels(.share(1))), max(Float(frame.pixels(radian)), .leastNormalMagnitude))
        let least = imaging_glare_lobe.held(minimumPixels / max(side, 1), at: \.core)
        let stated = causes.enumerated().map { index, cause in cause.stated(at: index, in: frame, minimum: least) }
        let (most, room) = (Int(imaging_glare_lobe_limit), Int(imaging_glare_cause_limit))
        let spreads = stated.prefix(room + 1).map { part in imaging_glare_caused(part.cause, side, turned) }
        let counts = spreads.lazy.reductions(0) { total, spread in total + Int(spread.count) }.dropFirst()
        let excess = counts.enumerated().firstNonNil { index, count -> RenderingError.Refusal? in
            let place = "causes[\(index)]"
            let crowded = RenderingError.Refusal.count(index + 1, within: 0...room, at: place, of: "causes")
            return crowded ?? .count(count, within: 0...most, at: place, of: "lobes")
        }
        let spread = encoding == nil ? spreads.reduce(imaging_glare_spread(), imaging_glare_with) : .init()
        let glare = imaging_glare(
            spread, through: air.map { air in imaging_glare_air(extinction: .init(air.extinction), distance: air.meters, asymmetry: air.asymmetry) } ?? .clear, radian: turned, above: threshold,
            knee: knee, tint: SIMD3(tint.sRGB(in: frame.context).shone(by: 1)), dirt: dirt.follows == nil ? 0 : Float(dirt.value), opacity: 1, occlusion: veil, restraint: UInt32(clamping: restraint),
            from: encoding ?? .init(), to: encoding ?? .init())
        return (glare, stated, excess.map(RenderingError.refused))
    }

    // --- [VIEWS]

    public func draw(in frame: EffectFrame) -> EffectDraw { frame.context.reduceHighlightingEffects ? .unchanged : spread(in: frame) }

    private func spread(in frame: EffectFrame) -> EffectDraw {
        let (glare, stated, excess) = record(in: frame)
        let longest = Double(max(frame.bounds.width, frame.bounds.height))
        let reach = stated.reduce(air == nil ? 0 : longest) { held, part in max(held, part.reach ?? longest) }
        let depth = Varying(1, follows: air?.depth).members(at: \effect_glare.meters, reach: .element)
        let members = Varying(1, follows: from).members(at: \effect_glare.from, reach: .element) + dirt.members(at: \effect_glare.glare.dirt) + depth
        return EffectDraw(
            effect_glare(glare: glare, from: 1, meters: depth.isEmpty ? -1 : 0), members: members, reach: .square(Float(min(reach, longest))), dithers: true, refusal: excess,
            refusals: stated.flatMap(\.refusals))
    }

    // --- [TEXTURES]

    private var fields: [imaging_glare_role: Following] {
        let stated: [imaging_glare_role: Following?] = [.coverage: from, .distance: air?.depth, .dirt: dirt.follows]
        return stated.compactMapValues(\.self)
    }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        let light: [imaging_glare_role] = frame.held == nil ? [.scene] : [.scene, .far]
        let read: [imaging_glare_role] = light + Array(fields.keys)
        return try frame.context.reduceHighlightingEffects ? .zero : plan(in: frame, size: frame.pixels, halved: frame.held?.halvings ?? 0, reading: .expected(read)).reach
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try frame.context.reduceHighlightingEffects ? graph.transferEffect(textures.content(), into: textures.destination, context: frame.context) : spread(textures, in: frame, into: &graph)
    }

    private func spread(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let read = try fields.mapValues { field throws(RenderingError) in try graph.picture(of: field, over: textures, in: frame) }
        try textures.filter(in: frame, into: &graph) { input, output, graph throws(RenderingError) in
            let encoding = frame.context.working(for: input).displayEncoding
            var light: [imaging_glare_role: Pass.Plan.Resource?] = .pictures(read)
            light[.scene] = .texture(input)
            let picture: [imaging_glare_role: Pass.Plan.Resource] = [.picture: .texture(output)]
            switch frame.survey {
            case nil: return [.plan(try plan(in: frame, stored: encoding, reading: light, writing: picture))]
            case let survey?:
                let far = try textures.standing(Self.self, [imaging_glare_role.far: .rgba16Float], size: survey.small, in: graph)
                return try survey.isTaken
                    ? [
                        .plan(plan(in: frame.covering(survey.size), stored: encoding, over: survey.size, halved: survey.halvings, reading: light, writing: .pictures(far))),
                        .plan(plan(in: frame, stored: encoding, reading: light, writing: picture))
                    ] : [.plan(plan(in: frame, stored: encoding, halved: survey.halvings, reading: light.merging(.pictures(far)) { _, far in far }, writing: picture))]
            }
        }
    }

    private func plan(
        in frame: EffectFrame, stored encoding: shading_color_encoding = .init(), size: SIMD2<Int>? = nil, over whole: SIMD2<Int>? = nil, halved halvings: Int = 0,
        reading: [imaging_glare_role: Pass.Plan.Resource?], writing: [imaging_glare_role: Pass.Plan.Resource] = [:]
    ) throws(RenderingError) -> Pass.Plan {
        let (glare, stated, excess) = record(in: frame, stored: encoding)
        try excess?.raise()
        let part = frame.part ?? (.init(), whole.map { size in shading_kernel_origin(size) } ?? .init())
        return glare.held.plan(size: size, by: stated.map(\.cause), reading: reading, halved: halvings, from: part.origin, in: part.whole, writing: writing)
    }
}

extension Glare.Cause {
    fileprivate func stated(at position: Int, in frame: EffectFrame, minimum least: Float) -> (cause: imaging_glare_cause, reach: Double?, refusals: [RenderingError.Refusal]) {
        let side = frame.shortSide
        let shareOfSide = { (length: EffectLength) in Float(frame.points(length) / side) }
        let length = { (length: EffectLength) in max(shareOfSide(length), least) }
        let lengths = { (size: EffectLength, channels: SIMD3<Float>) in packed_float3(pointwiseMax(length(size) * channels, SIMD3(repeating: least))) }
        func hold<Record: ListedRecord & BitwiseCopyable>(_ record: inout Record) -> [RenderingError.Refusal] {
            Record.layout.hold(&record).map { refusal in
                let owner = "causes[\(position)]"
                let member = refusal.place?.trimmingPrefix("\(Record.self).")
                return .init(refusal.reason, at: member.map { name in "\(owner).\(name)" } ?? owner, row: refusal.row, value: refusal.value, stating: refusal.description)
            }
        }
        var cause = imaging_glare_cause()
        switch self {
        case .halo(let share, let reach, let core, let falloff, let channels):
            (cause.kind, cause.halo) = (.halo, .init(share: .init(share), reach: lengths(reach, channels), core: length(core), falloff: falloff))
            let refusals = hold(&cause.halo)
            return (cause, side * Double(SIMD3<Float>(cause.halo.reach).max()), refusals)
        case .soft(let share, let deviation, let channels):
            (cause.kind, cause.soft) = (.soft, .init(share: .init(share), deviation: lengths(deviation, channels)))
            let refusals = hold(&cause.soft)
            return (cause, 4 * side * Double(SIMD3<Float>(cause.soft.deviation).max()), refusals)
        case .film(let share, let base, let index, let meters, let thickness):
            let span = imaging_glare_film.held(meters, at: \.side)
            let depth = max(thickness + span * shareOfSide(base), span * least)
            (cause.kind, cause.film) = (.film, .init(share: .init(share), thickness: depth, index: index, side: meters))
            let refusals = hold(&cause.film)
            return (cause, nil, refusals)
        case .eye(let years):
            (cause.kind, cause.eye) = (.eye, .init(years: years))
            let refusals = hold(&cause.eye)
            return (cause, nil, refusals)
        case .lobe(let share, let core, let slope, let hole, let reach):
            let isEndless = slope > 2 && frame.points(reach) <= 0
            (cause.kind, cause.lobe) = (.lobe, .init(share: .init(share), core: length(core), slope: slope, hole: shareOfSide(hole), reach: isEndless ? 0 : length(reach)))
            let refusals = hold(&cause.lobe)
            return (cause, isEndless ? nil : side * Double(cause.lobe.reach), refusals)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Glare {
    public static var halation: Self {
        let glare = unsafe imaging_glare_scene.halation.glare
        let soft = imaging_glare_cause.halation.soft
        let widths = SIMD3<Float>(soft.deviation)
        let edge = Glare.Cause.soft(share: SIMD3(soft.share), deviation: .share(Double(widths.x)), channels: widths / widths.x)
        return Self(causes: [edge], threshold: glare.threshold, knee: glare.knee)
    }
}
