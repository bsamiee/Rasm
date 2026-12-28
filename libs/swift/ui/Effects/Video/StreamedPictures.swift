internal import Encoding
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@TaggedCodable(tag: "kind") public enum PictureMotion: Sendable {
    case picture(_ picture: FieldPicture, field: shading_motion_field? = nil)
    case field(_ field: Field)

    internal var drivers: EffectDriver {
        switch self {
        case .picture(let picture, _): picture.drivers
        case .field(let field): field.drivers
        }
    }

    internal func reading(over picture: any MTLTexture) -> shading_motion_field? {
        switch self {
        case .picture(_, let field): return field
        case .field:
            let side = Float(min(picture.width, picture.height))
            return shading_motion_field(across: SIMD2(side, 0), down: SIMD2(0, side), span: 1, moment: 0, confident: 0, fit: .stretched)
        }
    }
}

public struct EffectChanges<Changed: Sendable>: Codable, Sendable {
    private let change: @Sendable (inout Changed, Double) -> Void

    public init(_ change: @escaping @Sendable (inout Changed, Double) -> Void) { self.change = change }

    public init(from _: any Decoder) throws(any Error) { throw Self.refusal }

    public func encode(to _: any Encoder) throws(any Error) { throw Self.refusal }

    public func callAsFunction(_ changed: inout Changed, at time: Double) { change(&changed, time) }

    private static var refusal: RenderingError { .refused(.init(.unfit, at: String(describing: Changed.self), stating: "What code changes from moment to moment has no written form")) }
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

extension shading_motion_field { internal func stated(over seconds: Float) -> Self { span == 0 ? shading_motion_field_displacement(seconds) : self } }

extension PassGraph {
    internal mutating func texture(of motion: PictureMotion?, over textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) -> (any MTLTexture)? {
        switch motion {
        case .picture(let picture, _)?: try texture(laying: picture.holding(.data), atAnySize: true, over: textures, in: frame)
        case .field(let field)?: try picture(of: field, over: textures, format: .rgba16Float, in: frame)
        case nil: nil
        }
    }
}

extension SimulationStep { internal static let first = Self(index: 0, time: 0, seconds: 0) }

extension EffectTextures {
    internal func working(_ transfer: shading_color_transfer, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> (picture: any MTLTexture, encoding: shading_color_pixel) {
        let input = try frame.context.destination.stored(in: content().pixelFormat).displayEncoding
        return try working(in: shading_color_encoding(primaries: input.primaries, transfer: transfer), of: frame, into: &graph)
    }

    internal func working(in wanted: shading_color_encoding, of frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> (picture: any MTLTexture, encoding: shading_color_pixel) {
        let source = try content()
        try destination.requireExtent(of: [source])
        let isWorking = frame.context.destination.stored(in: source.pixelFormat).displayEncoding == wanted
        let encoding = shading_color_pixel(encoding: wanted, alpha: .premultiplied)
        let picture = try isWorking ? source : graph.effectTexture(like: source, format: .rgba16Float, label: "Effects.Working")
        let authored = shading_color_pixel(space: frame.context.destination)
        try graph.encode(isWorking ? [] : ImagePresentation.copy(source, into: picture, color: .init(from: authored, to: encoding)))
        return (picture, encoding)
    }

    internal func present(_ picture: any MTLTexture, as encoding: shading_color_pixel, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try graph.encode(ImagePresentation.copy(picture, into: destination, color: .init(from: encoding, to: shading_color_pixel(space: frame.context.destination))))
    }

    internal func streamed<each Key: Hashable & Sendable, Read>(
        _ owner: Any.Type, for key: (repeat each Key), like picture: any MTLTexture, by clock: SimulationClock, showing role: imaging_codec_role? = nil,
        reading read: (EffectFrame, inout PassGraph) throws(RenderingError) -> Read, decidedBy past: (@Sendable (SimulationStep) -> Pass.Plan.Past?)? = nil, in frame: EffectFrame,
        into graph: inout PassGraph, _ plan: (SimulationStep, any MTLTexture, Pass.Plan.Stream, Read?, (any PictureSource) throws(RenderingError) -> any MTLTexture) throws(RenderingError) -> Pass.Plan
    ) throws(RenderingError) -> (picture: any MTLTexture, last: SimulationStep) {
        let run = try session.evolve(
            owner, for: key, over: [picture.width, picture.height], clock: clock, to: frame.context.time, retakes: true, decidedBy: past, into: &graph,
            make: { allocator throws(RenderingError) in
                let shown = try (role == nil ? 0..<2 : 0..<0).map { _ throws(RenderingError) in
                    try allocator.texture(width: picture.width, height: picture.height, pixelFormat: .rgba16Float, label: "Effects.Streamed")
                }
                return (shown: shown, stream: try allocator.stream { stream throws(RenderingError) in try plan(.first, shown.first ?? picture, stream, nil) { _ throws(RenderingError) in picture } })
            },
            step: { state, step, graph throws(RenderingError) in
                let moment = frame.at(step.time)
                let shown = role == nil ? step.states(in: state.shown).after : picture
                return [.plan(try plan(step, shown, state.stream, read(moment, &graph)) { source throws(RenderingError) in try graph.standing(for: source, in: self, of: moment) })]
            })
        let shown = try role.map { role throws(RenderingError) in try run.state.stream.textures(of: role, at: run.last) } ?? run.last.states(in: run.state.shown)
        return (run.share > 0 ? shown.after : shown.before, run.last)
    }
}
