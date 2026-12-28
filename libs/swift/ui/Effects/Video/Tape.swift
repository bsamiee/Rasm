public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Tape: ComputeEffect {
    private static let driving: [Video_role] = [.video_role_first_drive, .video_role_second_drive, .video_role_third_drive, .video_role_fourth_drive]

    public var path: Video_path = .vhs
    public var later: (any MTLTexture)? = nil
    public var drives: [any MTLTexture] = []
    public var clock: SimulationClock? = nil

    public var drivers: EffectDriver { .clock }

    private var frames: SimulationClock { clock ?? SimulationClock(stepsPerSecond: 1 / (Double(path.standard.raster.line) * Double(path.standard.raster.lines))) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try RenderingError.require(drives.count <= Self.driving.count, .capacity(drives.count, limit: Self.driving.count))
        let (light, encoding) = try textures.working(.linear, in: frame, into: &graph)
        let (pictures, last, share) = try textures.session.evolve(
            Self.self, for: light.pixelFormat, over: [light.width, light.height], clock: frames, to: frame.context.time, into: &graph,
            make: { allocator throws(RenderingError) in try StreamedPictures(like: light, by: allocator) { step, pictures in plan(of: step, on: pictures.stream, reading: light) } },
            step: { pictures, step, graph throws(RenderingError) in
                let drawn = try graph.encode(plan(of: step, on: pictures.stream, reading: light))[Video_role.video_role_shown]?.texture
                let target = step.states(in: pictures.shown).after
                try graph.encode([Pass("imaging_cubic_upsample", bindings: Pass.bindings([target, drawn]), library: .rendering)])
            })
        try textures.present(pictures.picture(at: last, share: share), as: encoding, in: frame, into: &graph)
    }

    private func plan(of step: SimulationStep, on stream: Pass.Plan.Stream, reading light: any MTLTexture) -> Pass.Plan {
        var played = path
        played.seconds = path.seconds + step.time
        let driven = Dictionary(uniqueKeysWithValues: zip(Self.driving, drives)).mapValues(Optional.some)
        let fields = driven.merging([.video_role_picture: light, .video_role_later: later]) { _, picture in picture }
        return Pass.Plan(
            imaging_video_plan, played, size: SIMD2(light.width, light.height), reading: fields.mapValues { image in image.map { image in .texture(image) } }, making: [.video_role_shown],
            stream: stream, step: step.index, library: .rendering)
    }
}
