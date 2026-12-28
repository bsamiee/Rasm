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
        case film(share: SIMD3<Float>, base: EffectLength, index: Float = 1.5)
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
    public var threshold: Float = 0
    public var knee: Float = 0
    public var tint: EffectColor = .white
    public var restraint: Int = 1
    public var from: Following? = nil
    public var dirt: Varying = 0
    public var veil: Float = 0

    public var drivers: EffectDriver { [Varying(1, follows: from), Varying(1, follows: air?.depth), dirt].reduce([]) { held, number in held.union(number.drivers) } }
    public var authoredColors: [EffectColor] { [tint] }

    private func record(
        in frame: EffectFrame, stored encoding: shading_color_encoding = .init()
    ) -> (glare: imaging_glare, causes: [imaging_glare_cause], reach: Double, refusals: [RenderingError.Refusal]) {
        let light = tint.sRGB(in: frame.context)
        let stated = causes.map { cause in cause.stated(in: frame) }
        let side = Float(max(1, min(frame.bounds.width, frame.bounds.height)) / frame.context.pixelLength)
        let turned = max(Float(frame.points(radian) / frame.context.pixelLength), .leastNormalMagnitude)
        let spreads = stated.map { part in imaging_glare_caused(part.cause, side, turned) }
        let lobes = spreads.reduce(0) { held, spread in held + Int(spread.count) }
        let most = Int(imaging_glare_lobe_limit)
        let glare = imaging_glare(
            spreads.reduce(.init(), imaging_glare_with),
            through: air.map { air in imaging_glare_air(extinction: .init(air.extinction), distance: air.meters, asymmetry: air.asymmetry) } ?? .clear, radian: turned, above: threshold, knee: knee,
            tint: light.w * SIMD3(light.x, light.y, light.z), dirt: dirt.follows == nil ? 0 : Float(dirt.value), opacity: 1, occlusion: veil, restraint: UInt32(clamping: restraint), from: encoding,
            to: encoding)
        let longest = Double(max(frame.bounds.width, frame.bounds.height))
        let reach = stated.reduce(air == nil ? 0 : longest) { held, part in max(held, part.reach ?? longest) }
        let crowded = RenderingError.Refusal(.outside(0...Double(most)), at: "causes", stating: "The causes of a glare make \(lobes) lobes, and one glare holds \(most)")
        let refusals: [RenderingError.Refusal] = stated.flatMap(\.refusals)
        return (glare, stated.map(\.cause), min(reach, longest), lobes > most ? refusals + [crowded] : refusals)
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let (glare, _, reach, refusals) = record(in: frame)
        let depth = Varying(1, follows: air?.depth).members(at: \effect_glare.meters, reach: .element)
        let members = Varying(1, follows: from).members(at: \effect_glare.from, reach: .element) + dirt.members(at: \effect_glare.glare.dirt) + depth
        return EffectDraw(effect_glare(glare: glare, from: 1, meters: depth.isEmpty ? -1 : 0), members: members, reach: .square(Float(reach)), dithers: true, refusals: refusals)
    }

    // --- [TEXTURES]

    private var fields: [imaging_glare_role: Following] {
        let stated: [imaging_glare_role: Following?] = [.coverage: from, .distance: air?.depth, .dirt: dirt.follows]
        return stated.compactMapValues(\.self)
    }

    private func plan(
        in frame: EffectFrame, stored encoding: shading_color_encoding = .init(), size: SIMD2<Int>? = nil, over whole: SIMD2<Int>? = nil, halved halvings: Int = 0,
        reading: [imaging_glare_role: Pass.Plan.Resource?], writing: [imaging_glare_role: Pass.Plan.Resource] = [:]
    ) -> Pass.Plan {
        let (glare, causes, _, _) = record(in: frame, stored: encoding)
        let part = frame.part ?? (.init(), whole.map { size in shading_kernel_origin(size) } ?? .init())
        return glare.held.plan(size: size, by: causes, reading: reading, halved: halvings, from: part.origin, in: part.whole, writing: writing)
    }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        let light: [imaging_glare_role] = frame.held == nil ? [.scene] : [.scene, .far]
        let read: [imaging_glare_role] = light + Array(fields.keys)
        return try plan(in: frame, size: frame.pixels, halved: frame.held?.halvings ?? 0, reading: .expected(read)).reach
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let encoding = frame.context.destination.stored(in: source.pixelFormat).linear.displayEncoding
        let read = try fields.mapValues { field throws(RenderingError) in try graph.picture(of: field, over: textures, in: frame) }
        let far = try frame.survey.map { survey throws(RenderingError) in
            try textures.standing(Self.self, [imaging_glare_role.far: .rgba16Float], size: survey.small, in: graph).mapValues { texture in Pass.Plan.Resource.texture(texture) }
        }
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in
            let light = read.merging([.scene: input]) { _, light in light }.mapValues { texture in Pass.Plan.Resource?.some(.texture(texture)) }
            let picture: [imaging_glare_role: Pass.Plan.Resource] = [.picture: .texture(output)]
            return switch (frame.survey, far) {
            case (let survey?, let far?) where survey.isTaken:
                [
                    .plan(plan(in: frame.covering(survey.size), stored: encoding, over: survey.size, halved: survey.halvings, reading: light, writing: far)),
                    .plan(plan(in: frame, stored: encoding, reading: light, writing: picture))
                ]
            case (let survey?, let far?): [.plan(plan(in: frame, stored: encoding, halved: survey.halvings, reading: light.merging(far.mapValues(Optional.some)) { _, far in far }, writing: picture))]
            case (nil, _), (_, nil): [.plan(plan(in: frame, stored: encoding, reading: light, writing: picture))]
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Glare {
    public static var halation: Self { Self(causes: [.soft(share: SIMD3(0.24, 0.084, 0), deviation: .share(12.8 / 3240), channels: SIMD3(1, 0.35, 0.35))], threshold: 0.65, knee: 0.15) }
}

extension Glare.Cause {
    fileprivate func stated(in frame: EffectFrame) -> (cause: imaging_glare_cause, reach: Double?, refusals: [RenderingError.Refusal]) {
        let side = Double(max(1, min(frame.bounds.width, frame.bounds.height)))
        let least = Float(frame.context.pixelLength / side) / 1024
        let length = { (length: EffectLength) in max(Float(frame.points(length) / side), least) }
        let lengths = { (size: EffectLength, channels: SIMD3<Float>) in packed_float3(pointwiseMax(length(size) * channels, SIMD3(repeating: least))) }
        var cause = imaging_glare_cause()
        switch self {
        case .halo(let share, let reach, let core, let falloff, let channels):
            let halo = imaging_glare_halo(share: packed_float3(share), reach: lengths(reach, channels), core: length(core), falloff: falloff)
            (cause.kind, cause.halo) = (.halo, halo.held)
            return (cause, frame.points(reach) * Double(channels.max()), halo.refusals)
        case .soft(let share, let deviation, let channels):
            let soft = imaging_glare_soft(share: packed_float3(share), deviation: lengths(deviation, channels))
            (cause.kind, cause.soft) = (.soft, soft.held)
            return (cause, 4 * frame.points(deviation) * Double(channels.max()), soft.refusals)
        case .film(let share, let base, let index):
            let film = imaging_glare_film(share: packed_float3(share), thickness: 0.01 * length(base), index: index, side: 0.01)
            (cause.kind, cause.film) = (.film, film.held)
            return (cause, nil, film.refusals)
        case .eye(let years):
            let eye = imaging_glare_eye(years: years)
            (cause.kind, cause.eye) = (.eye, eye.held)
            return (cause, nil, eye.refusals)
        case .lobe(let share, let core, let slope, let hole, let reach):
            let isEndless = slope > 2 && frame.points(reach) <= 0
            let lobe = imaging_glare_lobe(
                share: packed_float3(share), core: length(core), slope: slope, hole: Float(frame.points(hole) / side), reach: isEndless ? 0 : length(reach))
            (cause.kind, cause.lobe) = (.lobe, lobe.held)
            return (cause, isEndless ? nil : frame.points(reach), lobe.refusals)
        }
    }
}
