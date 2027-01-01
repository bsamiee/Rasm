internal import Algorithms
internal import Color
internal import Concurrency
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
                try RenderingError.checkCancellation()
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
            let (kept, newest) = try textures.session.recording(
                Self.self, spanning: back.max() ?? 0, at: "echo.age", over: picture.extent, formats: [.rgba16Float], clock: clock, in: frame, into: &graph,
                make: { allocator throws(RenderingError) in try allocator.texture(width: picture.width, height: picture.height, pixelFormat: .rgba16Float, label: "Effects.Echo.Source") },
                step: { slot, _, _ throws(RenderingError) in try ImagePresentation.copy(picture, into: slot) })
            return back.map { age in age > 0 ? kept[max(0, newest - age) % kept.count] : picture }
        }
    }

    private func returned(
        _ placed: imaging_echo, of picture: any MTLTexture, over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> any MTLTexture {
        let run = try textures.session.evolve(
            Self.self, for: .init(clock, placed.delay, placed.halvings, placed.format.rawValue, frame.context.destination), over: [picture.width, picture.height], clock: clock, to: frame.context.time,
            retakes: true, into: &graph,
            make: { allocator throws(RenderingError) in
                func stream(at phase: Int) throws(RenderingError) -> Pass.Plan.Stream {
                    try RenderingError.checkCancellation()
                    return try allocator.stream { stream throws(RenderingError) in try placed.plan(of: picture, into: picture, on: stream, step: phase) }
                }
                let first = try stream(at: 0)
                let bytes = first.allocations.reduce(Int128.zero) { total, plane in total + Int128(plane.allocatedSize) } * Int128(placed.delay)
                let shown = try allocator.pictures(2, over: picture.extent, formats: [.rgba16Float], reserving: bytes) { allocator throws(RenderingError) in
                    try allocator.texture(width: picture.width, height: picture.height, pixelFormat: .rgba16Float, label: "Effects.Echo.Shown")
                }
                return (shown: shown, streams: [first] + (try (1..<Int(placed.delay)).map(stream(at:))))
            },
            step: { state, step, _ throws(RenderingError) in
                [.plan(try placed.plan(of: picture, into: step.states(in: state.shown).after, on: state.streams[step.index % state.streams.count], step: step.index))]
            })
        let shown = run.last.states(in: run.state.shown)
        return run.share > 0 ? shown.after : shown.before
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Pass.Plan.Past { static let longestInterval = Int(UInt32.max) - 1 }

extension ComputeEffectSession.Allocator {
    fileprivate func pictures<Sample>(
        _ count: Int, over extent: SIMD2<Int>, formats: [MTLPixelFormat], reserving bytes: Int128 = 0, make: (ComputeEffectSession.Allocator) throws(RenderingError) -> Sample
    ) throws(RenderingError) -> [Sample] {
        let limit = Int128(device.recommendedMaxWorkingSetSize)
        let footprint = formats.reduce(Int128.zero) { held, format in held + Int128(device.heapTextureSizeAndAlign(descriptor: .plane(format, over: extent)).size) }
        let total = bytes + footprint * Int128(count)
        try RenderingError.require(total <= limit, .workingSet(bytes: Int(clamping: total), limit: Int(clamping: limit)))
        return try (0..<count).map { _ throws(RenderingError) in
            try RenderingError.checkCancellation()
            return try make(self)
        }
    }
}

extension ComputeEffectSession {
    func recording<Sample: Sendable>(
        _ owner: Any.Type, spanning intervals: Int, at place: String, over extent: SIMD2<Int>, formats: [MTLPixelFormat], clock: SimulationClock, in frame: EffectFrame, lead: Double = 0,
        into graph: inout PassGraph, make: (Allocator) throws(RenderingError) -> Sample, step: (Sample, SimulationStep, inout PassGraph) throws(RenderingError) -> [Pass]
    ) throws(RenderingError) -> (samples: [Sample], newest: Int) {
        try RenderingError.require(count: intervals, within: 0...Pass.Plan.Past.longestInterval, at: place, of: "frame intervals")
        let room = intervals + 2
        let session = lead == 0 ? self : staged { stage in stage.shift -= lead }
        let run = try session.evolve(
            owner, for: .init(room, clock, formats, frame.context.destination.displayEncoding.primaries.rawValue), over: [extent.x, extent.y], clock: clock, to: frame.context.time + lead,
            retakes: true, decidedBy: { _ in Pass.Plan.Past(pictures: room - 1) }, into: &graph,
            make: { allocator throws(RenderingError) in try allocator.pictures(room, over: extent, formats: formats, make: make) },
            step: { kept, moment, graph throws(RenderingError) in try step(kept[moment.index % room], moment, &graph) })
        return (run.state, run.last.index - (run.share > 0 ? 0 : 1))
    }
}
