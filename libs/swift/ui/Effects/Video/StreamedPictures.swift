internal import Containers
internal import Encoding
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@TaggedCodable(tag: "kind") public enum PictureMotion: Sendable, EffectInput {
    case picture(_ picture: FieldPicture, field: shading_motion_field? = nil)
    case field(_ field: Field)

    var authoredColors: [EffectColor] {
        switch self {
        case .picture(let picture, _): picture.authoredColors
        case .field(let field): field.authoredColors
        }
    }

    var drivers: EffectDriver {
        switch self {
        case .picture(let picture, _): picture.drivers
        case .field(let field): field.drivers
        }
    }

    func reading(over picture: any MTLTexture) -> shading_motion_field? {
        switch self {
        case .picture(_, let field): field
        case .field: Self.velocity(over: picture.extent)
        }
    }

    fileprivate static func velocity(over size: SIMD2<Int>) -> shading_motion_field {
        let side = Float(size.min())
        return shading_motion_field(across: SIMD2(side, 0), down: SIMD2(0, side), span: 1, moment: 0, confident: 0, fit: .stretched)
    }
}

public struct EffectChanges<Changed: Sendable>: Sendable {
    private let change: @Sendable (inout Changed, Double) -> Void

    public init(_ change: @escaping @Sendable (inout Changed, Double) -> Void) { self.change = change }

    public func callAsFunction(_ changed: inout Changed, at time: Double) { change(&changed, time) }

    func recording(_ original: Changed, in context: EffectContext, by clock: SimulationClock) -> @Sendable (Double) -> Changed where Changed: Editable {
        let samples = Mutex(BoundedCache<Double, Changed>(capacity: Int(exactly: clock.reach + 1) ?? clock.mostSteps))
        return { time in
            let moment = context.looped(time)
            return samples.value(forKey: moment) { original.with { value in change(&value, moment) } }
        }
    }
}

final class TimedStream: Sendable {
    private let shown = SubmittedValue<(stream: Pass.Plan.Stream, time: Double?)>((Pass.Plan.Stream(), nil))

    func proposed(at time: Double, in graph: inout PassGraph) -> (stream: Pass.Plan.Stream, interval: Double) {
        let held = shown.value(in: graph)
        let passed = held.time.map { shown in time - shown } ?? 0
        let next = (stream: passed < 0 ? Pass.Plan.Stream() : held.stream, interval: max(0, passed))
        shown.keep((next.stream, time), in: &graph)
        return next
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension shading_motion_field { func stated(over seconds: Float) -> Self { span == 0 ? shading_motion_field_displacement(seconds) : self } }

extension PassGraph {
    mutating func texture(of motion: PictureMotion?, over textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) -> (any MTLTexture)? {
        switch motion {
        case .picture(let picture, _)?: try texture(laying: picture.holding(.data), atAnySize: true, over: textures, in: frame)
        case .field(let field)?: try picture(of: field, over: textures, format: .rgba16Float, in: frame)
        case nil: nil
        }
    }

    mutating func motion(of motion: PictureMotion?, over textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) -> (picture: any MTLTexture, field: shading_motion_field)? {
        switch motion {
        case .picture(let picture, let field)?: try self.motion(laying: picture, by: field ?? shading_motion_field_displacement(-1), over: textures, in: frame)
        case .field(let field)?: (picture: try picture(of: field, over: textures, format: .rgba16Float, in: frame), field: PictureMotion.velocity(over: frame.pixels))
        case nil: nil
        }
    }
}

extension SimulationStep { static let first = Self(index: 0, time: 0, seconds: 0) }

extension EffectTextures {
    func streamed<Read>(
        _ owner: Any.Type, for key: ComputeEffectSession.Identity, like picture: any MTLTexture, by clock: SimulationClock, showing role: imaging_codec_role? = nil,
        reading read: (EffectFrame, inout PassGraph) throws(RenderingError) -> Read, decidedBy past: (@Sendable (SimulationStep) throws(RenderingError) -> Pass.Plan.Past)? = nil,
        in frame: EffectFrame, into graph: inout PassGraph,
        _ plan: (SimulationStep, any MTLTexture, Pass.Plan.Stream, Read?, (any PictureSource) throws(RenderingError) -> any MTLTexture) throws(RenderingError) -> Pass.Plan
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
        let shown = try role.map { role throws(RenderingError) in try run.state.stream.recorded(in: graph).textures(of: role, at: run.last) } ?? run.last.states(in: run.state.shown)
        return (run.share > 0 ? shown.after : shown.before, run.last)
    }

    func passes<Read>(
        _ owner: Any.Type, for key: ComputeEffectSession.Identity, of input: any MTLTexture, into output: any MTLTexture, by clock: SimulationClock?,
        reading read: (EffectFrame, inout PassGraph) throws(RenderingError) -> Read, in frame: EffectFrame, into graph: inout PassGraph,
        _ plan: (SimulationStep, Read?, _ picture: any MTLTexture, Pass.Plan.Stream?) throws(RenderingError) -> Pass.Plan
    ) throws(RenderingError) -> [Pass] {
        switch clock {
        case let clock?:
            let drawn = try streamed(owner, for: key, like: input, by: clock, reading: read, in: frame, into: &graph) { step, picture, stream, given, _ throws(RenderingError) in
                try plan(step, given, picture, stream)
            }
            return try ImagePresentation.copy(drawn.picture, into: output)
        case nil: return [.plan(try plan(.first, read(frame, &graph), output, nil))]
        }
    }
}
