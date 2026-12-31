internal import Algorithms
internal import Color
internal import Containers
internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Echo: ComputeEffect, Simulated {
    public var echo: imaging_echo = .beads
    public var color: EffectColor? = nil
    public var source: ClipSource? = nil
    public var clock: SimulationClock = SimulationClock(stepsPerSecond: 24, loopOverlap: 0)

    public var drivers: EffectDriver { echo.count > 1 && echo.decay > 0 ? .clock : [] }
    public var authoredColors: [EffectColor] { echo.key == .color ? [key] : [] }

    private var key: EffectColor { color ?? .light(echo.color, opacity: 1) }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { echo.refusals }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try drivers.isEmpty ? graph.transferEffect(textures.content(), into: textures.destination, context: frame.context) : laid(over: textures, in: frame, into: &graph)
    }

    private func laid(over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (picture, encoding) = try textures.working(.linear, in: frame, into: &graph)
        let space = frame.context.working(for: picture)
        let tint = frame.context.straight(key, in: space)
        let placed = echo.held.with { placed in
            placed.light = .init(space.gamut.luminanceWeights)
            placed.color = .init(x: tint.x, y: tint.y, z: tint.z)
        }
        let shown: any MTLTexture
        switch placed.delay {
        case 0:
            let earlier = try copies(placed.ages, of: picture, as: encoding, over: textures, in: frame, into: &graph)
            shown = try graph.effectTexture(like: picture, format: .rgba16Float, label: "Effects.Echo")
            try graph.encode(try placed.plan(of: picture, earlier: earlier, into: shown))
        default: shown = try returned(placed, of: picture, over: textures, in: frame, into: &graph)
        }
        try textures.present(shown, as: encoding, in: frame, into: &graph)
    }

    private func copies(
        _ ages: [Double], of picture: any MTLTexture, as encoding: shading_color_pixel, over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> [any MTLTexture] {
        switch source {
        case let source?:
            let decoded = shading_color_pixel(space: .extendedLinearSRGB, alpha: .straight)
            let times = ages.map { age in max(0, frame.context.time - age) }
            let read = try times.uniqued().map { time throws(RenderingError) in
                let moment = frame.at(time)
                let image = try graph.picture(of: source.field(.picture, of: textures, in: moment, into: &graph), over: textures, format: .rgba16Float, in: moment)
                let earlier = try graph.effectTexture(like: picture, format: .rgba16Float, label: "Effects.Echo.Copy")
                try graph.encode(ImagePresentation.copy(image, into: earlier, color: .init(from: decoded, to: encoding)))
                return (time, earlier)
            }
            let held = Dictionary(uniqueKeysWithValues: read)
            return times.compactMap { time in held[time] }
        case nil:
            let back = try ages.map { age throws(RenderingError) in
                try RenderingError.require(Int(exactly: (age * clock.stepsPerSecond).rounded()).flatMap { ticks in ticks >= 0 ? ticks : nil }, or: .unmet(.parameters))
            }
            let (room, limit) = (Int(try Int32(whole: back.max() ?? 0, at: "echo.age")) + 2, picture.device.recommendedMaxWorkingSetSize)
            let bytes = Double(room) * Double(picture.width) * Double(picture.height) * Double(MemoryLayout<SIMD4<Float16>>.stride)
            try RenderingError.require(bytes <= Double(limit), .workingSet(bytes: Int(min(bytes, 0x1p62)), limit: Int(clamping: limit)))
            let run = try textures.session.evolve(
                Self.self, for: .init(room, clock, encoding.encoding.primaries.rawValue), over: [picture.width, picture.height], clock: clock, to: frame.context.time, retakes: true,
                decidedBy: { _ in Pass.Plan.Past(pictures: room - 1) }, into: &graph,
                make: { allocator throws(RenderingError) in
                    try (0..<room).map { _ throws(RenderingError) in try allocator.texture(width: picture.width, height: picture.height, pixelFormat: .rgba16Float, label: "Effects.Echo.Source") }
                }, step: { kept, step, _ throws(RenderingError) in try ImagePresentation.copy(picture, into: kept[step.index % room]) })
            let newest = run.last.index - (run.share > 0 ? 0 : 1)
            return back.map { age in age > 0 ? run.state[max(0, newest - age) % room] : picture }
        }
    }

    private func returned(
        _ placed: imaging_echo, of picture: any MTLTexture, over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> any MTLTexture {
        let run = try textures.session.evolve(
            Self.self, for: .init(clock, placed.delay, placed.halvings, placed.format.rawValue, frame.context.destination), over: [picture.width, picture.height], clock: clock, to: frame.context.time,
            retakes: true, into: &graph,
            make: { allocator throws(RenderingError) in
                let streams = try (0..<Int(placed.delay)).map { _ throws(RenderingError) in
                    try allocator.stream { stream throws(RenderingError) in try placed.plan(of: picture, into: picture, on: stream) }
                }
                let shown = try (0..<2).map { _ throws(RenderingError) in try allocator.texture(width: picture.width, height: picture.height, pixelFormat: .rgba16Float, label: "Effects.Echo.Shown") }
                return (shown: shown, streams: streams)
            },
            step: { state, step, _ throws(RenderingError) in
                [.plan(try placed.plan(of: picture, into: step.states(in: state.shown).after, on: state.streams[step.index % state.streams.count], step: step.index))]
            })
        let shown = run.last.states(in: run.state.shown)
        return run.share > 0 ? shown.after : shown.before
    }
}
