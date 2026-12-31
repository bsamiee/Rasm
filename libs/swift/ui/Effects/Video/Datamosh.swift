internal import Containers
internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Datamosh: ComputeEffect, LayerEffect, FieldFollower {
    private enum CodingKeys: CodingKey { case stream, drag, motion, older, members, cuts, openings, drawLength, clock }

    public var stream: imaging_codec_stream = .datamosh
    public var drag: PictureMotion? = nil
    public var motion: PictureMotion? = nil
    public var older: FieldPicture? = nil
    public var members: [FieldMember<imaging_codec_stream>] = []
    public var cuts: [Double] = []
    public var openings: [Double] = []
    public var drawLength: Double = 0
    public var clock: SimulationClock = SimulationClock(stepsPerSecond: 30)
    public var changes: EffectChanges<Datamosh>? = nil

    public var drivers: EffectDriver { [.clock, older?.drivers ?? [], members.map(\.part).drivers, motions.values.drivers] }
    public var authoredColors: [EffectColor] { members.map(\.part).authoredColors + motions.values.authoredColors + (older?.authoredColors ?? []) }

    private var motions: [imaging_codec_role: PictureMotion] {
        let stated: [imaging_codec_role: PictureMotion?] = [.motion: motion, .drag: drag]
        return stated.compactMapValues(\.self)
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        let mosh = moved(at: frame.context.time, in: frame.context)
        return AuthoredRecord(mosh.stream, mosh.members).refusals
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (picture, encoding) = try textures.working(.srgb, in: frame, into: &graph)
        func read(in frame: EffectFrame, _ graph: inout PassGraph) throws(RenderingError) -> [imaging_codec_role: any MTLTexture] {
            let mosh = moved(at: frame.context.time, in: frame.context)
            let moved: [imaging_codec_role: (any MTLTexture)?] = try mosh.motions.mapValues { motion throws(RenderingError) in try graph.texture(of: motion, over: textures, in: frame) }
            let older: (any MTLTexture)? = try graph.texture(laying: mosh.older, as: encoding, over: textures, in: frame).map { older throws(RenderingError) in try older.planes() }
            let given: [imaging_codec_role: (any MTLTexture)?] = moved.merging([.older: older]) { _, older in older }
            return given.compactMapValues(\.self)
        }
        let stated = {
            @Sendable (
                read: [imaging_codec_role: any MTLTexture]?, step: SimulationStep, stream: Pass.Plan.Stream, made: (any PictureSource) throws(RenderingError) -> any MTLTexture
            ) throws(RenderingError) -> Pass.Plan in
            try moved(at: step.time, in: frame.context).plan(of: picture, holding: encoding, reading: read, at: step, in: frame.context, on: stream, made: made)
        }
        let shown = try textures.streamed(
            Self.self, for: .init(picture.pixelFormat), like: picture, by: clock, showing: imaging_codec_role.shown, reading: read(in:_:),
            decidedBy: { step throws(RenderingError) in try stated(nil, step, Pass.Plan.Stream()) { _ throws(RenderingError) in picture }.past }, in: frame, into: &graph,
            { step, _, stream, read, made throws(RenderingError) in try stated(read, step, stream, made) })
        try textures.present(shown.picture, as: encoding, in: frame, into: &graph)
    }

    private func moved(at time: Double, in context: EffectContext) -> Self { with { [changes] mosh in changes?(&mosh, at: context.looped(time)) } }

    private func plan(
        of picture: any MTLTexture, holding pixels: shading_color_pixel, reading given: [imaging_codec_role: any MTLTexture]?, at step: SimulationStep, in context: EffectContext,
        on stream: Pass.Plan.Stream, made: (any PictureSource) throws(RenderingError) -> any MTLTexture
    ) throws(RenderingError) -> Pass.Plan {
        func count(in seconds: Double) -> Double { (seconds * clock.stepsPerSecond + 1e-6).rounded(.down) }
        func since(_ moments: [Double]) -> Double? { moments.map { moment in count(in: context.looped(step.time - moment)) }.filter { count in (0..<Double.infinity).contains(count) }.min() }
        let (time, opens) = (context.looped(step.time), since(openings) == 0)
        let sinceStart = count(in: context.loop.map { loop in step.time < loop ? step.time : loop + time } ?? step.time)
        let draw = (time * (drawLength > 0 ? 1 / drawLength : clock.stepsPerSecond) + 1e-6).rounded(.down)
        try RenderingError.require(draw.isFinite, .parameters)
        var coded = self.stream.held
        coded.damage.seed.draw &+= UInt32(draw - (draw / 0x1p32).rounded(.down) * 0x1p32)
        (coded.interval, coded.time) = (Float(1 / clock.stepsPerSecond), Float(time))
        coded.frame = UInt32(clamping: Int(since(cuts + openings) ?? sinceStart))
        (coded.damage.pictures, coded.damage.holds) = opens ? (.zero, 0) : (coded.damage.pictures, coded.damage.holds)
        coded.motion.field = (motion?.reading(over: picture) ?? coded.motion.field).stated(over: -coded.interval)
        coded.drag.field = (drag?.reading(over: picture) ?? coded.drag.field).stated(over: -coded.interval)
        let followed: [imaging_codec_role: any MTLTexture] = older == nil ? [:] : [.older: picture]
        let standing: [imaging_codec_role: any MTLTexture] = motions.mapValues { _ in picture }.merging(followed) { _, older in older }
        return try coded.plan(of: picture, holding: pixels, reading: given ?? standing, following: opens ? [] : members, on: stream, step: step.index, made: made)
    }
}
