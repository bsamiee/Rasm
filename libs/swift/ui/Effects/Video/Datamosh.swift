public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Datamosh: ComputeEffect {
    public var stream: imaging_codec_stream = .datamosh
    public var drag: (any MTLTexture)? = nil
    public var motion: (any MTLTexture)? = nil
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
        func plan(of step: SimulationStep, on stream: Pass.Plan.Stream) throws(RenderingError) -> Pass.Plan {
            let time = frame.context.looped(step.time)
            return try with { [changes] mosh in changes?(&mosh, time) }.plan(of: picture, at: time, step, in: frame.context, on: stream)
        }
        let (stream, last, share) = try textures.session.evolve(
            Self.self, for: picture.pixelFormat, over: [picture.width, picture.height], clock: clock, to: frame.context.time, into: &graph,
            make: { allocator throws(RenderingError) in
                let stream = Pass.Plan.Stream()
                try stream.allocate(plan(of: .first, on: stream), on: allocator.device, reusing: allocator.earlier)
                allocator.track(stream.allocations)
                return stream
            }, step: { stream, step, graph throws(RenderingError) in _ = try graph.encode(plan(of: step, on: stream)) })
        let (before, after) = stream.states(of: imaging_codec_role_shown, at: last.index)
        switch (share > 0 ? after : before)?.texture {
        case let shown?: try textures.present(shown, as: encoding, in: frame, into: &graph)
        case nil: throw .unmet(.requiredInput)
        }
    }

    private func plan(of picture: any MTLTexture, at time: Double, _ step: SimulationStep, in context: EffectContext, on stream: Pass.Plan.Stream) throws(RenderingError) -> Pass.Plan {
        func pictures(in seconds: Double) -> Double { (seconds * clock.stepsPerSecond + 1e-6).rounded(.down) }
        let sinceCut = cuts.map { cut in pictures(in: context.looped(step.time - cut)) }.filter { count in count >= 0 }.min()
        let sinceStart = context.loop.map { loop in pictures(in: step.time < loop ? step.time : loop + time) } ?? Double(step.index)
        let draw = (time * (drawLength > 0 ? 1 / drawLength : clock.stepsPerSecond) + 1e-6).rounded(.down)
        var coded = self.stream
        coded.damage.seed.draw &+= UInt32(truncatingIfNeeded: Int(draw))
        (coded.interval, coded.time) = (Float(1 / clock.stepsPerSecond), Float(time))
        coded.frame = step.index == 0 ? 0 : UInt32(clamping: Int(sinceCut ?? sinceStart))
        let supplied: [imaging_codec_role: (any MTLTexture)?] = [imaging_codec_role_motion: motion, imaging_codec_role_drag: drag, imaging_codec_role_older: older]
        return try coded.plan(of: picture, reading: supplied.compactMapValues(\.self), following: controls, on: stream, step: step.index)
    }
}
