public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Painting: ComputeEffect {
    public var layers: [ImagePainting]
    public var width: Double = 0.3
    public var pictures: [imaging_paint_role: any MTLTexture] = [:]
    public var drawings: [(deposit: (any MTLTexture)?, contact: (any MTLTexture)?)] = []
    public var depth: Float = 0
    public var motion: PictureMotion? = nil
    public var clock: SimulationClock = SimulationClock(stepsPerSecond: 24)

    public var drivers: EffectDriver { motion == nil ? [] : .clock }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        try textures.destination.requireExtent(of: [source])
        let layers = layers.map { layer in
            var layer = layer
            layer.sheet.pixel = Float(width / Double(source.width))
            return layer
        }
        try RenderingError.require(motion == nil ? !layers.isEmpty : layers.count == 1, .parameters)
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, graph throws(RenderingError) in
            switch motion {
            case nil: return [.plan(try laid(layers[...], over: pictures, of: input, into: output, by: &graph))]
            case let motion?:
                let drawn = try textures.streamed(Self.self, for: input.pixelFormat, like: input, by: clock, reading: [motion.drawn].compactMap(\.self), in: frame, into: &graph) {
                    step, picture, stream, read throws(RenderingError) in
                    let moved = motion.read(read.first, over: input)
                    return try layers[0].plan(
                        of: input, reading: pictures.merging([.motion: moved.picture]) { _, motion in motion }, along: drawings, wet: depth, moving: moved.field ?? motion_field(),
                        interval: Float(step.seconds), into: [.shown: picture], on: stream, step: step.index)
                }
                return try ImagePresentation.copy(drawn.picture, into: output)
            }
        }
    }

    private func laid(
        _ layers: ArraySlice<ImagePainting>, over pictures: [imaging_paint_role: any MTLTexture], of input: any MTLTexture, into output: any MTLTexture, by graph: inout PassGraph
    ) throws(RenderingError) -> Pass.Plan {
        let layer = layers[layers.startIndex]
        let depth = layers.startIndex == 0 ? depth : 0
        switch layers.count {
        case 1: return try layer.plan(of: input, reading: pictures, along: drawings, wet: depth, into: [.shown: output])
        default:
            var dried = layer
            dried.steps.append(.glazed)
            let made = try graph.encode(dried.plan(of: input, reading: pictures, along: drawings, wet: depth, into: [:], making: [.painting, .ground]))
            let dry: [imaging_paint_role: (any MTLTexture)?] = [.painted_before: made[imaging_paint_role.painting]?.texture, .ground_before: made[imaging_paint_role.ground]?.texture]
            return try laid(layers.dropFirst(), over: pictures.merging(dry.compactMapValues(\.self)) { _, dry in dry }, of: input, into: output, by: &graph)
        }
    }
}
