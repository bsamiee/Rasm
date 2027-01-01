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
        let mosh = with { mosh in changes?(&mosh, at: frame.context.looped(frame.context.time)) }
        return AuthoredRecord(mosh.stream, mosh.members).refusals
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let sample = changes?.recording(self, in: frame.context, by: clock)
        let (picture, encoding) = try textures.working(.srgb, in: frame, into: &graph)
        func read(in frame: EffectFrame, _ graph: inout PassGraph) throws(RenderingError) -> [imaging_codec_role: any MTLTexture] {
            let mosh = sample?(frame.context.time) ?? self
            var reading = try mosh.motions.mapValues { motion throws(RenderingError) in try graph.texture(of: motion, over: textures, in: frame) }.compactMapValues(\.self)
            reading[.older] = try graph.texture(laying: mosh.older, as: encoding, over: textures, in: frame)?.planes()
            return reading
        }
        let stated = {
            @Sendable (
                read: [imaging_codec_role: any MTLTexture]?, step: SimulationStep, stream: Pass.Plan.Stream, made: (any PictureSource) throws(RenderingError) -> any MTLTexture
            ) throws(RenderingError) -> Pass.Plan in
            let mosh = sample?(step.time) ?? self
            return try mosh.plan(of: picture, holding: encoding, reading: read, at: step, by: clock, in: frame.context, on: stream, made: made)
        }
        let shown = try textures.streamed(
            Self.self, for: .init(picture.pixelFormat), like: picture, by: clock, showing: imaging_codec_role.shown, reading: read(in:_:),
            decidedBy: { step throws(RenderingError) in try stated(nil, step, Pass.Plan.Stream()) { _ throws(RenderingError) in picture }.past }, in: frame, into: &graph,
            { step, _, stream, read, made throws(RenderingError) in try stated(read, step, stream, made) })
        try textures.present(shown.picture, as: encoding, in: frame, into: &graph)
    }

    private func plan(
        of picture: any MTLTexture, holding pixels: shading_color_pixel, reading given: [imaging_codec_role: any MTLTexture]?, at step: SimulationStep, by clock: SimulationClock,
        in context: EffectContext, on stream: Pass.Plan.Stream, made: (any PictureSource) throws(RenderingError) -> any MTLTexture
    ) throws(RenderingError) -> Pass.Plan {
        func count(in seconds: Double) -> Double { EffectClock.periods(through: seconds, at: clock.stepsPerSecond) }
        func since(_ moments: [Double]) -> Double? { moments.lazy.map { moment in count(in: context.looped(step.time - moment)) }.filter { count in (0..<Double.infinity).contains(count) }.min() }
        let (time, opening) = (context.looped(step.time), since(openings))
        let opens = opening == 0
        let sinceStart = count(in: context.loop.map { loop in step.time < loop ? step.time : loop + time } ?? step.time)
        let draw = drawLength > 0 ? EffectClock.periods(through: time, every: drawLength) : count(in: time)
        let elapsed = [since(cuts), opening].compactMap(\.self).min() ?? sinceStart
        try RenderingError.require(elapsed.isFinite, .parameters)
        var coded = self.stream.held
        coded.damage.seed.draw &+= try RenderingError.require(EffectContext.wrapped(draw), or: .unmet(.parameters))
        (coded.interval, coded.time) = (Float(1 / clock.stepsPerSecond), Float(time))
        coded.frame = UInt32(min(max(elapsed, 0), Double(UInt32.max)))
        (coded.damage.pictures, coded.damage.holds) = opens ? (.zero, 0) : (coded.damage.pictures, coded.damage.holds)
        coded.motion.field = (motion?.reading(over: picture) ?? coded.motion.field).stated(over: -coded.interval)
        coded.drag.field = (drag?.reading(over: picture) ?? coded.drag.field).stated(over: -coded.interval)
        func standing() -> [imaging_codec_role: any MTLTexture] {
            var reading = motions.mapValues { _ in picture }
            reading[.older] = older.map { _ in picture }
            return reading
        }
        return try coded.plan(of: picture, holding: pixels, reading: given ?? standing(), following: opens ? [] : members, on: stream, step: step.index, made: made)
    }
}
