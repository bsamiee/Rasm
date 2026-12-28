internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Datamosh: ComputeEffect {
    @MemberwiseInit(.public) public struct Moment: Sendable {
        public var during: Range<Double>
        public var damage: imaging_codec_damage
    }

    public var stream: imaging_codec_stream = .datamosh
    public var drag: (any MTLTexture)? = nil
    public var motion: (any MTLTexture)? = nil
    public var older: (any MTLTexture)? = nil
    public var moments: [Moment] = []
    public var cuts: [Double] = []
    public var drawLength: Double = 0
    public var clock: SimulationClock = SimulationClock(stepsPerSecond: 30)

    public var drivers: EffectDriver { .clock }

    private func coded(at step: SimulationStep) -> imaging_codec_stream {
        let sinceShot = cuts.map { cut in ((step.time - cut) * clock.stepsPerSecond + 1e-6).rounded(.down) }.filter { pictures in pictures >= 0 }.min() ?? Double(step.index)
        var coded = stream
        coded.damage = moments.last { moment in moment.during.contains(step.time) }?.damage ?? stream.damage
        coded.damage.seed.draw = stream.damage.seed.draw &+ UInt32(truncatingIfNeeded: drawLength > 0 ? Int((step.time / drawLength).rounded(.down)) : step.index)
        (coded.interval, coded.time) = (Float(1 / clock.stepsPerSecond), Float(step.time))
        coded.frame = step.index == 0 ? 0 : UInt32(clamping: Int(sinceShot))
        return coded
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        try textures.destination.requireExtent(of: [source])
        let authored = metal_pixel_encoding(space: frame.context.destination)
        let input = frame.context.destination.stored(in: source.pixelFormat).displayEncoding
        let codes = shading_color_encoding(primaries: input.primaries, transfer: .srgb)
        let coded = metal_pixel_encoding(encoding: codes, alpha: .premultiplied)
        let given = try input == codes ? source : graph.effectTexture(like: source, format: .rgba16Float, label: "Datamosh.Codes")
        try graph.encode(input == codes ? [] : ImagePresentation.copy(source, into: given, color: .init(from: authored, to: coded)))
        let (stream, last, share) = try textures.session.evolve(
            Self.self, for: input.primaries, over: [source.width, source.height], clock: clock, to: frame.context.time, into: &graph,
            make: { allocator throws(RenderingError) in
                let stream = Pass.Plan.Stream()
                try stream.allocate(plan(of: SimulationStep(index: 0, time: 0, seconds: 0), on: stream, reading: given), on: allocator.device, reusing: allocator.earlier)
                allocator.track(stream.allocations)
                return stream
            }, step: { stream, step, graph throws(RenderingError) in _ = try graph.encode(plan(of: step, on: stream, reading: given)) })
        let (before, after) = stream.states(of: imaging_codec_role_shown, at: last.index)
        switch (share > 0 ? after : before)?.texture {
        case let shown?: try graph.encode(ImagePresentation.copy(shown, into: textures.destination, color: .init(from: coded, to: authored)))
        case nil: throw .unmet(.requiredInput)
        }
    }

    private func plan(of step: SimulationStep, on stream: Pass.Plan.Stream, reading picture: any MTLTexture) -> Pass.Plan {
        let fields: [imaging_codec_role: (any MTLTexture)?] = [imaging_codec_role_picture: picture, imaging_codec_role_motion: motion, imaging_codec_role_drag: drag, imaging_codec_role_older: older]
        let coded = coded(at: step)
        return Pass.Plan(
            size: SIMD2(picture.width, picture.height), reading: fields.mapValues { image in image.map { image in .texture(image) } }, stream: stream, step: step.index, library: .imaging
        ) { request, storage, bytes, refusal in withUnsafePointer(to: imaging_codec(stream: coded, fields: nil)) { clip in unsafe imaging_codec_plan(clip, request, storage, bytes, refusal) } }
    }
}
