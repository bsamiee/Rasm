public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PlayedVideo: ComputeEffect {
    private static let driving: [imaging_video_role] = [.first_drive, .second_drive, .third_drive, .fourth_drive]

    public var path: Video_path = .vhs
    public var display: imaging_display = .television27Inch
    public var view: Display_view? = nil
    public var yearsPerPicture: Float = 0
    public var later: (any MTLTexture)? = nil
    public var drives: [any MTLTexture] = []
    public var tile: (any MTLTexture)? = nil
    public var wall: (any MTLTexture)? = nil
    public var clock: SimulationClock? = nil

    public var drivers: EffectDriver { .clock }

    public var withoutFlashes: Self { with { effect in effect.view = seen.steady } }

    private var seen: Display_view { view ?? imaging_display_view(display) }

    private var frames: SimulationClock {
        let raster = path.standard.raster
        return clock ?? SimulationClock(stepsPerSecond: raster.lines > 0 ? 1 / (Double(raster.line) * Double(raster.lines)) : 60_000 / 1001)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try RenderingError.require(drives.count <= Self.driving.count, .capacity(drives.count, limit: Self.driving.count))
        let (light, encoding) = try textures.working(.linear, in: frame, into: &graph)
        let (pictures, last, share) = try textures.session.evolve(
            Self.self, for: light.pixelFormat, over: [light.width, light.height], clock: frames, to: frame.context.time, into: &graph,
            make: { allocator throws(RenderingError) in try StreamedPictures(like: light, by: allocator) { step, pictures in plan(of: step, on: pictures, reading: light) } },
            step: { pictures, step, graph throws(RenderingError) in _ = try graph.encode(plan(of: step, on: pictures, reading: light)) })
        try textures.present(pictures.picture(at: last, share: share), as: encoding, in: frame, into: &graph)
    }

    private func plan(of step: SimulationStep, on pictures: StreamedPictures, reading light: any MTLTexture) -> Pass.Plan {
        var played = imaging_video()
        (played.path, played.display) = (path, imaging_display_fitted(display, Float(light.width), Float(light.height)))
        (played.view, played.seconds, played.interval, played.wear) = (seen, step.time, Float(step.seconds), yearsPerPicture)
        let driven = Dictionary(uniqueKeysWithValues: zip(Self.driving, drives)).mapValues(Optional.some)
        let given: [imaging_video_role: (any MTLTexture)?] = [path.standard.raster.lines > 0 ? .picture : .shown: light, .later: later, .tile: tile, .wall: wall]
        return Pass.Plan(
            imaging_video_plan, played, size: SIMD2(light.width, light.height),
            reading: given.merging(driven) { own, _ in own }.mapValues { image in image.map { image in .texture(image) } },
            writing: [.seen: .texture(step.states(in: pictures.shown).after)], stream: pictures.stream, step: step.index, library: .imaging)
    }
}
