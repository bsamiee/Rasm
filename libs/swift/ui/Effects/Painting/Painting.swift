internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Painting: ComputeEffect, Simulated {
    @DefaultedCodable @MemberwiseInit(.public) public struct Drawing: Equatable, Sendable {
        public var deposit: FieldPicture? = nil
        public var contact: FieldPicture? = nil
    }

    public var painting: ImagePainting
    public var width: Double = 0.3
    public var pictures: [imaging_paint_role: FieldPicture] = [:]
    public var drawings: [Drawing] = []
    public var depth: Float = 0
    public var medium: Int = 0
    public var motion: PictureMotion? = nil
    public var clock: SimulationClock = SimulationClock(stepsPerSecond: 24)

    public var drivers: EffectDriver { motion == nil ? [] : .clock }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { painting.refusals + imaging_paint_work.refusals(of: depth, at: \.depth) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        try textures.destination.requireExtent(of: [source])
        var painting = painting.held
        painting.sheet.pixel = Float(width / Double(source.width))
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            [painting] input, output, graph throws(RenderingError) in
            func read(in frame: EffectFrame, _ graph: inout PassGraph) throws(RenderingError) -> [imaging_paint_role: any MTLTexture] {
                let held = try pictures.map { role, picture throws(RenderingError) -> (imaging_paint_role, (any MTLTexture)?) in
                    let numbers = picture.holding(.data)
                    return switch role {
                    case .picture: (role, try graph.texture(laying: picture, over: textures, in: frame))
                    case .labels, .numbers: (role, try graph.texture(laying: numbers, sampling: .nearest, over: textures, in: frame))
                    case .form, .outlines, .air: (role, try graph.texture(laying: numbers, over: textures, in: frame))
                    default: (role, try graph.texture(of: numbers, over: textures, in: frame))
                    }
                }
                let moved = try graph.texture(of: motion, over: textures, in: frame)
                return Dictionary(held + [(.motion, moved)]) { given, moved in moved ?? given }.compactMapValues(\.self)
            }
            let drawings = try drawings.map { drawing throws(RenderingError) in
                (
                    deposit: try graph.texture(laying: drawing.deposit?.holding(.data), over: textures, in: frame),
                    contact: try graph.texture(laying: drawing.contact?.holding(.data), over: textures, in: frame)
                )
            }
            switch motion {
            case nil: return [.plan(try painting.plan(of: input, reading: read(in: frame, &graph), along: drawings, wet: depth, left: medium, into: [.shown: output]))]
            case let motion?:
                let drawn = try textures.streamed(Self.self, for: input.pixelFormat, like: input, by: clock, reading: read(in:_:), in: frame, into: &graph) {
                    step, picture, stream, read, _ throws(RenderingError) in
                    try painting.plan(
                        of: input, reading: read ?? pictures.mapValues { _ in input }.merging([.motion: input]) { _, input in input }, along: drawings, wet: depth, left: medium,
                        moving: motion.reading(over: input) ?? motion_field(), interval: Float(step.seconds),
                        into: [.shown: picture], on: stream, step: step.index)
                }
                return try ImagePresentation.copy(drawn.picture, into: output)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_paint_role: @retroactive CodingKeyRepresentable {}
