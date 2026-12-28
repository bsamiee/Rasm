public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Datamosh: ComputeEffect {
    public var stream: imaging_codec_stream = .datamosh
    public var drag: PictureMotion? = nil
    public var motion: PictureMotion? = nil
    public var older: (any MTLTexture)? = nil
    public var controls: [FieldControl] = []
    public var cuts: [Double] = []
    public var openings: [Double] = []
    public var drawLength: Double = 0
    public var clock: SimulationClock = SimulationClock(stepsPerSecond: 30)
    public var changes: (@Sendable (inout Datamosh, Double) -> Void)? = nil

    public var drivers: EffectDriver { .clock }

    public func varying(_ member: KeyPath<imaging_codec_stream, some FieldNumber>, following: Following) -> Self { with { mosh in mosh.controls.append(FieldControl(member, following: following)) } }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        with { [changes] mosh in changes?(&mosh, frame.context.looped(frame.context.time)) }.stream.refusals + controls.flatMap(\.following.field.refusals)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (picture, encoding) = try textures.working(.srgb, in: frame, into: &graph)
        let motions = [imaging_codec_role_motion: motion, imaging_codec_role_drag: drag].compactMapValues(\.self)
        let fields = motions.compactMapValues(\.drawn)
        let roles = Array(fields.keys)
        let stated = {
            @Sendable (read: [any MTLTexture], step: SimulationStep, stream: Pass.Plan.Stream, made: (any PictureSource) throws(RenderingError) -> any MTLTexture) throws(RenderingError) -> Pass.Plan
            in
            let time = frame.context.looped(step.time)
            let drawn = Dictionary(uniqueKeysWithValues: zip(roles, read))
            let moving = Dictionary(uniqueKeysWithValues: motions.map { role, motion in (role, motion.read(drawn[role], over: picture)) })
            return try with { [changes] mosh in changes?(&mosh, time) }.plan(of: picture, moving: moving, at: time, step, in: frame.context, on: stream, made: made)
        }
        let shown = try textures.streamed(
            Self.self, for: picture.pixelFormat, like: picture, by: clock, showing: imaging_codec_role_shown, reading: roles.compactMap { role in fields[role] },
            decidedBy: { step in try? stated([], step, Pass.Plan.Stream()) { _ throws(RenderingError) in picture }.past }, in: frame, into: &graph
        ) { step, _, stream, read, made throws(RenderingError) in try stated(read, step, stream, made) }
        try textures.present(shown.picture, as: encoding, in: frame, into: &graph)
    }

    private func plan(
        of picture: any MTLTexture, moving motions: [imaging_codec_role: (picture: any MTLTexture, field: motion_field?)], at time: Double, _ step: SimulationStep, in context: EffectContext,
        on stream: Pass.Plan.Stream, made: (any PictureSource) throws(RenderingError) -> any MTLTexture
    ) throws(RenderingError) -> Pass.Plan {
        func pictures(in seconds: Double) -> Double { (seconds * clock.stepsPerSecond + 1e-6).rounded(.down) }
        func since(_ moments: [Double]) -> Double? { moments.map { moment in pictures(in: context.looped(step.time - moment)) }.filter { count in count >= 0 }.min() }
        let opens = since(openings) == 0
        let sinceStart = pictures(in: context.loop.map { loop in step.time < loop ? step.time : loop + time } ?? step.time)
        let draw = (time * (drawLength > 0 ? 1 / drawLength : clock.stepsPerSecond) + 1e-6).rounded(.down)
        var coded = self.stream.held
        coded.damage.seed.draw &+= UInt32(truncatingIfNeeded: Int(draw))
        (coded.interval, coded.time) = (Float(1 / clock.stepsPerSecond), Float(time))
        coded.frame = UInt32(clamping: Int(since(cuts + openings) ?? sinceStart))
        (coded.damage.pictures, coded.damage.holds) = opens ? (.zero, 0) : (coded.damage.pictures, coded.damage.holds)
        coded.motion.field = (motions[imaging_codec_role_motion]?.field ?? coded.motion.field).stated(over: -coded.interval)
        coded.drag.field = (motions[imaging_codec_role_drag]?.field ?? coded.drag.field).stated(over: -coded.interval)
        let earlier = [imaging_codec_role_older: older].compactMapValues(\.self)
        return try coded.plan(of: picture, reading: motions.mapValues(\.picture).merging(earlier) { motion, _ in motion }, following: opens ? [] : controls, on: stream, step: step.index, made: made)
    }
}
