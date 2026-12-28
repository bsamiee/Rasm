internal import Color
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

    private var key: EffectColor { color ?? .light(echo.color, opacity: 1) }

    public var authoredColors: [EffectColor] { echo.key == .color ? [key] : [] }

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
            try graph.encode(placed.plan(of: picture, earlier: earlier, into: shown))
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
            return try ages.map { age throws(RenderingError) in
                let moment = frame.at(max(0, frame.context.time - age))
                let field = try source.field(.picture, of: textures, in: moment, into: &graph)
                let image = try graph.picture(of: field, over: textures, format: .rgba16Float, in: moment)
                let earlier = try graph.effectTexture(like: picture, format: .rgba16Float, label: "Effects.Echo.Copy")
                try graph.encode(ImagePresentation.copy(image, into: earlier, color: .init(from: decoded, to: encoding)))
                return earlier
            }
        case nil:
            let back = ages.map { age in (age * clock.stepsPerSecond).rounded() }
            let reach = back.last ?? 0
            let fits = picture.device.recommendedMaxWorkingSetSize / UInt64(picture.width * picture.height * 8)
            try RenderingError.require(clock.isValid && reach + 2 <= Double(fits), .unfit, at: "spacing", stating: "The live source fits \(fits) pictures. Supply a clip to read earlier pictures on demand")
            let room = Int(reach) + 2
            let run = try textures.session.evolve(
                Self.self, for: (room, clock, encoding.encoding.primaries.rawValue), over: [picture.width, picture.height], clock: clock, to: frame.context.time, retakes: true,
                decidedBy: { _ in Pass.Plan.Past(pictures: room - 1) }, into: &graph,
                make: { allocator throws(RenderingError) in
                    try (0..<room).map { _ throws(RenderingError) in
                        try allocator.texture(width: picture.width, height: picture.height, pixelFormat: .rgba16Float, label: "Effects.Echo.Source")
                    }
                },
                step: { kept, step, _ throws(RenderingError) in try ImagePresentation.copy(picture, into: kept[step.index % room]) })
            let newest = run.last.index - (run.share > 0 ? 0 : 1)
            return back.map { age in age > 0 ? run.state[max(0, newest - Int(age)) % room] : picture }
        }
    }

    private func returned(
        _ placed: imaging_echo, of picture: any MTLTexture, over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> any MTLTexture {
        let run = try textures.session.evolve(
            Self.self, for: (clock, placed.delay, placed.halvings, placed.format.rawValue, frame.context.destination), over: [picture.width, picture.height], clock: clock,
            to: frame.context.time, retakes: true, into: &graph,
            make: { allocator throws(RenderingError) in
                let stream = Pass.Plan.Stream()
                _ = try (0..<Int(placed.delay)).map { index throws(RenderingError) in
                    try stream.allocate(placed.plan(of: picture, into: picture, on: stream, step: index), on: allocator.device)
                }
                allocator.track(stream.allocations)
                let shown = try (0..<2).map { _ throws(RenderingError) in
                    try allocator.texture(width: picture.width, height: picture.height, pixelFormat: .rgba16Float, label: "Effects.Echo.Shown")
                }
                return (shown: shown, stream: stream)
            },
            step: { state, step, _ in
                [.plan(placed.plan(of: picture, into: step.states(in: state.shown).after, on: state.stream, step: step.index))]
            })
        let shown = run.last.states(in: run.state.shown)
        return run.share > 0 ? shown.after : shown.before
    }
}
