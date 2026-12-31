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

    private struct Read {
        let pictures: [imaging_paint_role: any MTLTexture]
        let drawings: [(deposit: (any MTLTexture)?, contact: (any MTLTexture)?)]
    }

    public var painting: ImagePainting
    public var width: Double = 0.3
    public var pictures: [imaging_paint_role: FieldPicture] = [:]
    public var drawings: [Drawing] = []
    public var depth: Float = 0
    public var medium: Int = 0
    public var motion: PictureMotion? = nil
    public var clock: SimulationClock = SimulationClock(stepsPerSecond: 24)

    private var strokes: [FieldPicture] { drawings.flatMap { drawing in [drawing.deposit, drawing.contact] }.compactMap(\.self) }
    public var drivers: EffectDriver { [pictures.values.drivers, strokes.drivers, motion.map { motion in motion.drivers.union(.clock) } ?? []] }
    public var authoredColors: [EffectColor] { pictures.values.authoredColors + strokes.authoredColors + (motion?.authoredColors ?? []) }

    private var excess: [RenderingError.Refusal] {
        let counts: [RenderingError.Refusal?] = [
            .count(painting.media.count, within: 0...Int(imaging_paint_limit.media.rawValue), at: "painting.media", of: "media"),
            .count(drawings.count, within: 0...Int(imaging_paint_limit.drawings.rawValue), at: "drawings")
        ]
        return counts.compactMap(\.self)
    }

    public static func illuminated(along drawing: Drawing, width: Double = 0.3) -> Self {
        var gold = imaging_paint_step.gilded
        (gold.medium, gold.drawing) = (2, 1)
        let painting = ImagePainting(
            sheet: .hotPressed, media: [.gouache, .illumination], steps: [.washed, gold], light: .init(toward: .init(x: -0.35, y: -0.2, z: 1), ambient: 0.5, spread: 0.08, polarized: 0, behind: 0))
        return Self(painting: painting, width: width, drawings: [drawing])
    }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { unsafe excess + painting.refusals + imaging_paint_work.refusals(of: depth, at: \.depth) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        try RenderingError.require(none: excess)
        try RenderingError.requireMatchingExtent([source], textures.destination)
        var painting = painting.held
        painting.sheet.pixel = Float(width / Double(source.width))
        try textures.filter(in: frame, into: &graph) { [painting] input, output, graph throws(RenderingError) in
            func read(in frame: EffectFrame, _ graph: inout PassGraph) throws(RenderingError) -> Read {
                let given: [imaging_paint_role: any MTLTexture] = try graph.textures(of: pictures, over: textures, in: frame) { role in
                    switch role {
                    case .picture: .picture()
                    case .labels: .integers
                    case .numbers: .labels
                    case .form, .outlines, .air: .map()
                    default: .table
                    }
                }
                let moved: [imaging_paint_role: (any MTLTexture)?] = [.motion: try graph.texture(of: motion, over: textures, in: frame)]
                let strokes = try drawings.map { drawing throws(RenderingError) -> (deposit: (any MTLTexture)?, contact: (any MTLTexture)?) in
                    (
                        deposit: try graph.texture(laying: drawing.deposit?.holding(.data), over: textures, in: frame),
                        contact: try graph.texture(laying: drawing.contact?.holding(.data), over: textures, in: frame)
                    )
                }
                return Read(pictures: given.merging(moved.compactMapValues(\.self)) { _, moved in moved }, drawings: strokes)
            }
            let led: [imaging_paint_role: any MTLTexture] = pictures.mapValues { _ in input }.merging([.motion: input]) { _, input in input }
            let standing = Read(pictures: led, drawings: drawings.map { drawing in (deposit: drawing.deposit.map { _ in input }, contact: drawing.contact.map { _ in input }) })
            let key = ComputeEffectSession.Identity(
                input.pixelFormat, ComputeEffectSession.RecordKey(painting.sheet), painting.media.map(ComputeEffectSession.RecordKey.init), painting.steps.map(ComputeEffectSession.RecordKey.init))
            let moving = motion.map { _ in clock }
            return try textures.passes(Self.self, for: key, of: input, into: output, by: moving, reading: read(in:_:), in: frame, into: &graph) { step, given, picture, stream throws(RenderingError) in
                let given = given ?? standing
                return try painting.plan(
                    of: input, reading: given.pictures, along: given.drawings, wet: depth, left: medium, moving: motion?.reading(over: input) ?? shading_motion_field(), interval: Float(step.seconds),
                    into: [.shown: picture], on: stream, step: stream.map { _ in step.index })
            }
        }
    }
}
