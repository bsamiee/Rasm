internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Datamosh: ComputeEffect, FieldFollower {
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

    public var drivers: EffectDriver { .clock }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        AuthoredRecord(with { [changes] mosh in changes?(&mosh, at: frame.context.looped(frame.context.time)) }.stream, members).refusals
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (picture, encoding) = try textures.working(.srgb, in: frame, into: &graph)
        let motions = [imaging_codec_role_motion: motion, imaging_codec_role_drag: drag].compactMapValues(\.self)
        func read(in frame: EffectFrame, _ graph: inout PassGraph) throws(RenderingError) -> [imaging_codec_role: any MTLTexture] {
            let moved = try motions.mapValues { motion throws(RenderingError) in try graph.texture(of: motion, over: textures, in: frame) }
            let older = try graph.texture(laying: older, as: encoding, over: textures, in: frame).map { older throws(RenderingError) in try older.planes() }
            return moved.merging([imaging_codec_role_older: older]) { _, older in older }.compactMapValues(\.self)
        }
        let standing: [imaging_codec_role: any MTLTexture] = motions.mapValues { _ in picture }.merging(older.map { _ in [imaging_codec_role_older: picture] } ?? [:]) { _, older in older }
        let ways = motions.compactMapValues { motion in motion.reading(over: picture) }
        let stated = {
            @Sendable (
                read: [imaging_codec_role: any MTLTexture]?, step: SimulationStep, stream: Pass.Plan.Stream, made: (any PictureSource) throws(RenderingError) -> any MTLTexture
            ) throws(RenderingError) -> Pass.Plan in
            let time = frame.context.looped(step.time)
            let mosh = with { [changes] mosh in changes?(&mosh, at: time) }
            return try mosh.plan(of: picture, holding: encoding, reading: read ?? standing, moving: ways, at: time, step, in: frame.context, on: stream, made: made)
        }
        let shown = try textures.streamed(
            Self.self, for: picture.pixelFormat, like: picture, by: clock, showing: imaging_codec_role_shown, reading: read(in:_:),
            decidedBy: { step in try? stated(nil, step, Pass.Plan.Stream()) { _ throws(RenderingError) in picture }.past }, in: frame, into: &graph
        ) { step, _, stream, read, made throws(RenderingError) in try stated(read, step, stream, made) }
        try textures.present(shown.picture, as: encoding, in: frame, into: &graph)
    }

    private func plan(
        of picture: any MTLTexture, holding pixels: metal_pixel_encoding, reading pictures: [imaging_codec_role: any MTLTexture], moving ways: [imaging_codec_role: motion_field], at time: Double,
        _ step: SimulationStep, in context: EffectContext, on stream: Pass.Plan.Stream, made: (any PictureSource) throws(RenderingError) -> any MTLTexture
    ) throws(RenderingError) -> Pass.Plan {
        func count(in seconds: Double) -> Double { (seconds * clock.stepsPerSecond + 1e-6).rounded(.down) }
        func since(_ moments: [Double]) -> Double? { moments.map { moment in count(in: context.looped(step.time - moment)) }.filter { count in count >= 0 }.min() }
        let opens = since(openings) == 0
        let sinceStart = count(in: context.loop.map { loop in step.time < loop ? step.time : loop + time } ?? step.time)
        let draw = (time * (drawLength > 0 ? 1 / drawLength : clock.stepsPerSecond) + 1e-6).rounded(.down)
        var coded = self.stream.held
        coded.damage.seed.draw &+= UInt32(truncatingIfNeeded: Int(draw))
        (coded.interval, coded.time) = (Float(1 / clock.stepsPerSecond), Float(time))
        coded.frame = UInt32(clamping: Int(since(cuts + openings) ?? sinceStart))
        (coded.damage.pictures, coded.damage.holds) = opens ? (.zero, 0) : (coded.damage.pictures, coded.damage.holds)
        coded.motion.field = (ways[imaging_codec_role_motion] ?? coded.motion.field).stated(over: -coded.interval)
        coded.drag.field = (ways[imaging_codec_role_drag] ?? coded.drag.field).stated(over: -coded.interval)
        return try coded.plan(of: picture, holding: pixels, reading: pictures, following: opens ? [] : members, on: stream, step: step.index, made: made)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLTexture {
    fileprivate func planes() throws(RenderingError) -> any MTLTexture {
        let planes: (any MTLTexture)? = textureType == .type2DArray ? self : makeTextureView(pixelFormat: pixelFormat, textureType: .type2DArray, levels: 0..<1, slices: 0..<1)
        switch planes {
        case let planes?: return planes
        case nil: throw .unmet(.textureType(.type2DArray))
        }
    }
}
