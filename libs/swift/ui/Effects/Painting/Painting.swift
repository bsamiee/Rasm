internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Painting: ComputeEffect, LayerEffect, Simulated {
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

    public static func illuminated(along drawing: Drawing, width: Double = 0.3) -> Self {
        var gold = imaging_paint_step.gilded
        (gold.medium, gold.drawing) = (2, 1)
        let painting = ImagePainting(
            sheet: .hotPressed, media: [.gouache, .illumination], steps: [.washed, gold],
            light: .init(toward: .init(x: -0.35, y: -0.2, z: 1), ambient: 0.5, spread: 0.08, polarized: 0, behind: 0))
        return Self(painting: painting, width: width, drawings: [drawing])
    }

    public var drivers: EffectDriver {
        let strokes: [FieldPicture?] = drawings.flatMap { drawing in [drawing.deposit, drawing.contact] }
        return [pictures.values.drivers, strokes.compactMap(\.self).drivers, motion.map { motion in motion.drivers.union(.clock) } ?? []]
    }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { unsafe painting.refusals + imaging_paint_work.refusals(of: depth, at: \.depth) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        try textures.destination.requireExtent(of: [source])
        var painting = painting.held
        painting.sheet.pixel = Float(width / Double(source.width))
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            [painting] input, output, graph throws(RenderingError) in
            func read(in frame: EffectFrame, _ graph: inout PassGraph) throws(RenderingError) -> [imaging_paint_role: any MTLTexture] {
                let given = try graph.textures(of: pictures, over: textures, in: frame) { role in
                    switch role {
                    case .picture: .picture()
                    case .labels: .integers
                    case .numbers: .labels
                    case .form, .outlines, .air: .map()
                    default: .table
                    }
                }
                return try graph.texture(of: motion, over: textures, in: frame).map { moved in given.merging([.motion: moved]) { _, moved in moved } } ?? given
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
                let drawn = try textures.streamed(Self.self, for: .init(input.pixelFormat), like: input, by: clock, reading: read(in:_:), in: frame, into: &graph) {
                    step, picture, stream, read, _ throws(RenderingError) in
                    let led: [imaging_paint_role: any MTLTexture] = read ?? pictures.mapValues { _ in input }.merging([.motion: input]) { _, input in input }
                    return try painting.plan(
                        of: input, reading: led, along: drawings, wet: depth, left: medium, moving: motion.reading(over: input) ?? shading_motion_field(), interval: Float(step.seconds),
                        into: [.shown: picture], on: stream, step: step.index)
                }
                return try ImagePresentation.copy(drawn.picture, into: output)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_paint_role: @retroactive CodingKeyRepresentable {}
