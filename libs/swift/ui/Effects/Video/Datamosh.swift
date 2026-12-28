public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Datamosh: ComputeEffect {
    public enum Motion: Sendable {
        case texture(any MTLTexture)
        case field(Field)

        fileprivate var parts: (texture: (any MTLTexture)?, field: Field?) {
            switch self {
            case .texture(let texture): (texture, nil)
            case .field(let field): (nil, field)
            }
        }
    }

    public var stream: imaging_codec_stream = .datamosh
    public var drag: Motion? = nil
    public var motion: Motion? = nil
    public var older: (any MTLTexture)? = nil
    public var controls: [FieldControl] = []
    public var cuts: [Double] = []
    public var drawLength: Double = 0
    public var clock: SimulationClock = SimulationClock(stepsPerSecond: 30)
    public var changes: (@Sendable (inout Datamosh, Double) -> Void)? = nil

    public var drivers: EffectDriver { .clock }

    public func varying(_ member: KeyPath<imaging_codec_stream, some FieldNumber>, following: Following) -> Self {
        with { mosh in mosh.controls.append(FieldControl(member, following: following)) }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (picture, encoding) = try textures.working(.srgb, in: frame, into: &graph)
        let fields = [imaging_codec_role_motion: motion, imaging_codec_role_drag: drag].compactMapValues { motion in motion?.parts.field }
        let shown = try textures.streamed(
            Self.self, for: picture.pixelFormat, like: picture, by: clock, showing: imaging_codec_role_shown, reading: Array(fields.values), in: frame, into: &graph
        ) { step, _, stream, read throws(RenderingError) in
            let time = frame.context.looped(step.time)
            let velocities = Dictionary(uniqueKeysWithValues: zip(fields.keys, read))
            return try with { [changes] mosh in changes?(&mosh, time) }.plan(of: picture, moving: velocities, at: time, step, in: frame.context, on: stream)
        }
        try textures.present(shown.picture, as: encoding, in: frame, into: &graph)
    }

    private func plan(
        of picture: any MTLTexture, moving velocities: [imaging_codec_role: any MTLTexture], at time: Double, _ step: SimulationStep, in context: EffectContext, on stream: Pass.Plan.Stream
    ) throws(RenderingError) -> Pass.Plan {
        func pictures(in seconds: Double) -> Double { (seconds * clock.stepsPerSecond + 1e-6).rounded(.down) }
        let sinceCut = cuts.map { cut in pictures(in: context.looped(step.time - cut)) }.filter { count in count >= 0 }.min()
        let sinceStart = context.loop.map { loop in pictures(in: step.time < loop ? step.time : loop + time) } ?? Double(step.index)
        let draw = (time * (drawLength > 0 ? 1 / drawLength : clock.stepsPerSecond) + 1e-6).rounded(.down)
        var coded = self.stream
        coded.damage.seed.draw &+= UInt32(truncatingIfNeeded: Int(draw))
        (coded.interval, coded.time) = (Float(1 / clock.stepsPerSecond), Float(time))
        coded.frame = step.index == 0 ? 0 : UInt32(clamping: Int(sinceCut ?? sinceStart))
        let side = Float(min(picture.width, picture.height))
        let perSecond = motion_field(across: SIMD2(side, 0), down: SIMD2(0, side), span: 1, moment: 0, confident: 0, fit: .stretched)
        coded.motion.field = velocities[imaging_codec_role_motion] == nil ? coded.motion.field : perSecond
        coded.drag.field = velocities[imaging_codec_role_drag] == nil ? coded.drag.field : perSecond
        let given: [imaging_codec_role: (any MTLTexture)?] = [
            imaging_codec_role_motion: motion?.parts.texture, imaging_codec_role_drag: drag?.parts.texture, imaging_codec_role_older: older
        ]
        let supplied = given.compactMapValues(\.self).merging(velocities) { _, drawn in drawn }
        return try coded.plan(of: picture, reading: supplied, following: controls, on: stream, step: step.index)
    }
}
