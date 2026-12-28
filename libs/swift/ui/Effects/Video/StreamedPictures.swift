internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum PictureMotion: Sendable {
    case texture(any MTLTexture, field: motion_field? = nil)
    case field(Field)

    internal var drawn: Field? {
        switch self {
        case .texture: nil
        case .field(let field): field
        }
    }

    internal func read(_ drawn: (any MTLTexture)?, over picture: any MTLTexture) -> (picture: any MTLTexture, field: motion_field?) {
        switch self {
        case .texture(let texture, let field): return (texture, field)
        case .field:
            let side = Float(min(picture.width, picture.height))
            return (drawn ?? picture, motion_field(across: SIMD2(side, 0), down: SIMD2(0, side), span: 1, moment: 0, confident: 0, fit: .stretched))
        }
    }
}

internal final class TimedStream: Sendable {
    let stream = Pass.Plan.Stream()
    private let shown = Mutex<Double?>(nil)

    func interval(to time: Double, in graph: inout PassGraph) -> Double {
        let passed = shown.withLock { shown in shown.map { shown in time - shown } } ?? 0
        graph.onSubmission(of: self) { [self] in shown.withLock { shown in shown = time } }
        switch passed {
        case ..<0:
            stream.removeAll()
            return 0
        default: return passed
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension motion_field { internal func stated(over seconds: Float) -> Self { span == 0 ? motion_field_displacement(seconds) : self } }

extension SimulationStep { internal static let first = Self(index: 0, time: 0, seconds: 0) }

extension EffectTextures {
    internal func working(_ transfer: shading_color_transfer, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> (picture: any MTLTexture, encoding: metal_pixel_encoding) {
        let input = try frame.context.destination.stored(in: content().pixelFormat).displayEncoding
        return try working(in: shading_color_encoding(primaries: input.primaries, transfer: transfer), of: frame, into: &graph)
    }

    internal func working(in wanted: shading_color_encoding, of frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> (picture: any MTLTexture, encoding: metal_pixel_encoding) {
        let source = try content()
        try destination.requireExtent(of: [source])
        let isWorking = frame.context.destination.stored(in: source.pixelFormat).displayEncoding == wanted
        let encoding = metal_pixel_encoding(encoding: wanted, alpha: .premultiplied)
        let picture = try isWorking ? source : graph.effectTexture(like: source, format: .rgba16Float, label: "Effects.Working")
        let authored = metal_pixel_encoding(space: frame.context.destination)
        try graph.encode(isWorking ? [] : ImagePresentation.copy(source, into: picture, color: .init(from: authored, to: encoding)))
        return (picture, encoding)
    }

    internal func present(_ picture: any MTLTexture, as encoding: metal_pixel_encoding, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try graph.encode(ImagePresentation.copy(picture, into: destination, color: .init(from: encoding, to: metal_pixel_encoding(space: frame.context.destination))))
    }

    internal func streamed<each Key: Hashable & Sendable>(
        _ owner: Any.Type, for key: (repeat each Key), like picture: any MTLTexture, by clock: SimulationClock, showing role: imaging_codec_role? = nil, reading fields: [Field] = [],
        decidedBy past: (@Sendable (SimulationStep) -> Pass.Plan.Past?)? = nil, in frame: EffectFrame, into graph: inout PassGraph,
        _ plan: (SimulationStep, any MTLTexture, Pass.Plan.Stream, [any MTLTexture], (any PictureSource) throws(RenderingError) -> any MTLTexture) throws(RenderingError) -> Pass.Plan
    ) throws(RenderingError) -> (picture: any MTLTexture, last: SimulationStep) {
        func stated(_ step: SimulationStep, into shown: [any MTLTexture], on stream: Pass.Plan.Stream, in graph: inout PassGraph) throws(RenderingError) -> Pass.Plan {
            let moment = frame.at(step.time)
            let read = try fields.map { field throws(RenderingError) in try graph.picture(of: field, over: self, format: .rgba16Float, in: moment) }
            return try plan(step, step.states(in: shown).after, stream, read) { source throws(RenderingError) in try graph.standing(for: source, in: self, of: moment) }
        }
        let (state, last, share) = try session.evolve(
            owner, for: key, over: [picture.width, picture.height], clock: clock, to: frame.context.time, retakes: true, decidedBy: past, into: &graph,
            make: { allocator throws(RenderingError) in
                let stream = Pass.Plan.Stream()
                let made = try (0..<(role == nil ? 2 : 0)).map { _ throws(RenderingError) in
                    try allocator.texture(width: picture.width, height: picture.height, pixelFormat: .rgba16Float, label: "Effects.Streamed")
                }
                try stream.allocate(plan(.first, made.first ?? picture, stream, []) { _ throws(RenderingError) in picture }, on: allocator.device, reusing: allocator.earlier)
                allocator.track(stream.allocations)
                return (stream: stream, shown: role.map { role in (0..<2).compactMap { step in stream.states(of: role, at: step).current?.texture } } ?? made)
            },
            step: { pictures, step, graph throws(RenderingError) in
                let plan = try stated(step, into: pictures.shown, on: pictures.stream, in: &graph)
                try graph.encode(plan)
            }, waiting: { pictures, step, graph throws(RenderingError) in _ = try stated(step, into: pictures.shown, on: pictures.stream, in: &graph) })
        let (before, after) = last.states(in: state.shown)
        return (share > 0 ? after : before, last)
    }
}
