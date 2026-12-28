public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Painting: ComputeEffect {
    public var painting: ImagePainting
    public var width: Double = 0.3
    public var pictures: [imaging_paint_role: any MTLTexture] = [:]
    public var drawings: [(deposit: (any MTLTexture)?, contact: (any MTLTexture)?)] = []
    public var depth: Float = 0
    public var medium: Int = 0
    public var motion: PictureMotion? = nil
    public var clock: SimulationClock = SimulationClock(stepsPerSecond: 24)

    public var drivers: EffectDriver { motion == nil ? [] : .clock }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        painting.refusals + [imaging_paint_work.refusal(of: Double(depth), at: \.depth)].compactMap(\.self)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        try textures.destination.requireExtent(of: [source])
        var painting = painting.held
        painting.sheet.pixel = Float(width / Double(source.width))
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            [painting] input, output, graph throws(RenderingError) in
            switch motion {
            case nil: return [.plan(try painting.plan(of: input, reading: pictures, along: drawings, wet: depth, left: medium, into: [.shown: output]))]
            case let motion?:
                let drawn = try textures.streamed(Self.self, for: input.pixelFormat, like: input, by: clock, reading: [motion.drawn].compactMap(\.self), in: frame, into: &graph) {
                    step, picture, stream, read, _ throws(RenderingError) in
                    let moved = motion.read(read.first, over: input)
                    return try painting.plan(
                        of: input, reading: pictures.merging([.motion: moved.picture]) { _, motion in motion }, along: drawings, wet: depth, left: medium, moving: moved.field ?? motion_field(),
                        interval: Float(step.seconds), into: [.shown: picture], on: stream, step: step.index)
                }
                return try ImagePresentation.copy(drawn.picture, into: output)
            }
        }
    }
}
