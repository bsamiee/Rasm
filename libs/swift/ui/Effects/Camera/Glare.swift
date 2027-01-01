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
        in frame: EffectFrame, stored encoding: shading_color_encoding = .init()
    ) -> (glare: imaging_glare, causes: [imaging_glare_cause], reach: Double, refusals: [RenderingError.Refusal], excess: RenderingError?) {
        let (side, turned) = (Float(frame.pixels(.share(1))), max(Float(frame.pixels(radian)), .leastNormalMagnitude))
        let least = imaging_glare_lobe.held(minimumPixels / max(side, 1), at: \.core)
        let stated = causes.map { cause in cause.stated(in: frame, minimum: least) }
        let spreads = stated.map { part in imaging_glare_caused(part.cause, side, turned) }
        let lobes = spreads.reductions(0) { held, spread in held + Int(spread.count) }.dropFirst()
        let (most, room) = (Int(imaging_glare_lobe_limit), Int(imaging_glare_cause_limit))
        let crowded = lobes.enumerated().first { index, count in index >= room || count > most }
        let glare = imaging_glare(
            spreads.reduce(.init(), imaging_glare_with), through: air.map { air in imaging_glare_air(extinction: .init(air.extinction), distance: air.meters, asymmetry: air.asymmetry) } ?? .clear,
            radian: turned, above: threshold, knee: knee, tint: SIMD3(tint.sRGB(in: frame.context).shone(by: 1)), dirt: dirt.follows == nil ? 0 : Float(dirt.value), opacity: 1, occlusion: veil,
            restraint: UInt32(clamping: restraint), from: encoding, to: encoding)
        let longest = Double(max(frame.bounds.width, frame.bounds.height))
        let reach = stated.reduce(air == nil ? 0 : longest) { held, part in max(held, part.reach ?? longest) }
        let excess = crowded.map { index, count in
            RenderingError.refused(
                .init(.outside(0...Double(most)), at: "causes[\(index)]", stating: "One glare takes \(room) causes and \(most) lobes, and this cause brings it to \(index + 1) and \(count)"))
        }
        return (glare, stated.map(\.cause), min(reach, longest), stated.flatMap(\.refusals), excess)
    }

    // --- [VIEWS]

    public func draw(in frame: EffectFrame) -> EffectDraw { frame.context.reduceHighlightingEffects ? .unchanged : spread(in: frame) }

    private func spread(in frame: EffectFrame) -> EffectDraw {
        let (glare, _, reach, refusals, excess) = record(in: frame)
        let depth = Varying(1, follows: air?.depth).members(at: \effect_glare.meters, reach: .element)
        let members = Varying(1, follows: from).members(at: \effect_glare.from, reach: .element) + dirt.members(at: \effect_glare.glare.dirt) + depth
        return EffectDraw(effect_glare(glare: glare, from: 1, meters: depth.isEmpty ? -1 : 0), members: members, reach: .square(Float(reach)), dithers: true, refusal: excess, refusals: refusals)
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
        let source = try textures.content()
        let encoding = frame.context.destination.stored(in: source.pixelFormat).linear.displayEncoding
        let read = try fields.mapValues { field throws(RenderingError) in try graph.picture(of: field, over: textures, in: frame) }
        let far = try frame.survey.map { survey throws(RenderingError) -> [imaging_glare_role: Pass.Plan.Resource] in
            .pictures(try textures.standing(Self.self, [imaging_glare_role.far: .rgba16Float], size: survey.small, in: graph))
        }
        try textures.filter(in: frame, into: &graph) { input, output, _ throws(RenderingError) in
            let light: [imaging_glare_role: Pass.Plan.Resource?] = .pictures(read.merging([.scene: input]) { _, light in light })
            let picture: [imaging_glare_role: Pass.Plan.Resource] = [.picture: .texture(output)]
            return switch (frame.survey, far) {
            case (let survey?, let far?) where survey.isTaken:
                [
                    .plan(try plan(in: frame.covering(survey.size), stored: encoding, over: survey.size, halved: survey.halvings, reading: light, writing: far)),
                    .plan(try plan(in: frame, stored: encoding, reading: light, writing: picture))
                ]
            case (let survey?, let far?):
                [.plan(try plan(in: frame, stored: encoding, halved: survey.halvings, reading: light.merging(far.mapValues(Optional.some)) { _, far in far }, writing: picture))]
            case (nil, _), (_, nil): [.plan(try plan(in: frame, stored: encoding, reading: light, writing: picture))]
            }
        }
    }

    private func plan(
        in frame: EffectFrame, stored encoding: shading_color_encoding = .init(), size: SIMD2<Int>? = nil, over whole: SIMD2<Int>? = nil, halved halvings: Int = 0,
        reading: [imaging_glare_role: Pass.Plan.Resource?], writing: [imaging_glare_role: Pass.Plan.Resource] = [:]
    ) throws(RenderingError) -> Pass.Plan {
        let (glare, causes, _, _, excess) = record(in: frame, stored: encoding)
        try excess?.raise()
        let part = frame.part ?? (.init(), whole.map { size in shading_kernel_origin(size) } ?? .init())
        return glare.held.plan(size: size, by: causes, reading: reading, halved: halvings, from: part.origin, in: part.whole, writing: writing)
    }
}

extension Glare.Cause {
    fileprivate func stated(in frame: EffectFrame, minimum least: Float) -> (cause: imaging_glare_cause, reach: Double?, refusals: [RenderingError.Refusal]) {
        let side = frame.shortSide
        let shareOfSide = { (length: EffectLength) in Float(frame.points(length) / side) }
        let length = { (length: EffectLength) in max(shareOfSide(length), least) }
        let lengths = { (size: EffectLength, channels: SIMD3<Float>) in packed_float3(pointwiseMax(length(size) * channels, SIMD3(repeating: least))) }
        var cause = imaging_glare_cause()
        switch self {
        case .halo(let share, let reach, let core, let falloff, let channels):
            let halo = imaging_glare_halo(share: packed_float3(share), reach: lengths(reach, channels), core: length(core), falloff: falloff)
            (cause.kind, cause.halo) = (.halo, halo.held)
            return (cause, side * Double(SIMD3<Float>(cause.halo.reach).max()), halo.refusals)
        case .soft(let share, let deviation, let channels):
            let soft = imaging_glare_soft(share: packed_float3(share), deviation: lengths(deviation, channels))
            (cause.kind, cause.soft) = (.soft, soft.held)
            return (cause, 4 * side * Double(SIMD3<Float>(cause.soft.deviation).max()), soft.refusals)
        case .film(let share, let base, let index, let meters, let thickness):
            let span = imaging_glare_film.held(meters, at: \.side)
            let depth = max(thickness + span * shareOfSide(base), span * least)
            let film = imaging_glare_film(share: packed_float3(share), thickness: depth, index: index, side: meters)
            (cause.kind, cause.film) = (.film, film.held)
            return (cause, nil, film.refusals)
        case .eye(let years):
            let eye = imaging_glare_eye(years: years)
            (cause.kind, cause.eye) = (.eye, eye.held)
            return (cause, nil, eye.refusals)
        case .lobe(let share, let core, let slope, let hole, let reach):
            let isEndless = slope > 2 && frame.points(reach) <= 0
            let lobe = imaging_glare_lobe(share: packed_float3(share), core: length(core), slope: slope, hole: shareOfSide(hole), reach: isEndless ? 0 : length(reach))
            (cause.kind, cause.lobe) = (.lobe, lobe.held)
            return (cause, isEndless ? nil : side * Double(cause.lobe.reach), lobe.refusals)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Glare {
    public static var halation: Self {
        let glare = unsafe imaging_glare_scene.halation.glare
        let edge = Glare.Cause.soft(share: SIMD3(imaging_glare_soft.redEdge.share), deviation: .share(12.8 / 3240), channels: SIMD3(1, 0.35, 0.35))
        return Self(causes: [edge], threshold: glare.threshold, knee: glare.knee)
    }
}
