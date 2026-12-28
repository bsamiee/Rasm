public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PictureTube: ComputeEffect {
    public var tube: Display_tube = .pvm20m4u
    public var view: Display_view = .front
    public var yearsPerPicture: Float = 0
    public var tile: (any MTLTexture)? = nil
    public var clock: SimulationClock = SimulationClock(stepsPerSecond: 60_000 / 1001)

    public var drivers: EffectDriver { .clock }

    public var withoutFlashes: Self { with { effect in effect.view.shutter = 0 } }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (light, encoding) = try textures.working(.linear, in: frame, into: &graph)
        let (pictures, last, share) = try textures.session.evolve(
            Self.self, for: light.pixelFormat, over: [light.width, light.height], clock: clock, to: frame.context.time, into: &graph,
            make: { allocator throws(RenderingError) in try StreamedPictures(like: light, by: allocator) { step, pictures in plan(of: step, on: pictures, reading: light) } },
            step: { pictures, step, graph throws(RenderingError) in _ = try graph.encode(plan(of: step, on: pictures, reading: light)) })
        try textures.present(pictures.picture(at: last, share: share), as: encoding, in: frame, into: &graph)
    }

    private func plan(of step: SimulationStep, on pictures: StreamedPictures, reading light: any MTLTexture) -> Pass.Plan {
        var shown = Display_tube_showing()
        shown.display = tube
        shown.display.screen.face = display_face_fitted(tube.screen.face, UInt32(light.width), UInt32(light.height))
        (shown.frame.seconds, shown.frame.view, shown.frame.interval, shown.frame.wear) = (step.time, view, Float(step.seconds), yearsPerPicture)
        let fields: [Display_role: (any MTLTexture)?] = [.display_role_picture: light, .display_role_tile: tile]
        return Pass.Plan(
            imaging_tube_plan, shown, size: SIMD2(light.width, light.height), reading: fields.mapValues { image in image.map { image in .texture(image) } },
            writing: [.display_role_seen: .texture(step.states(in: pictures.shown).after)], stream: pictures.stream, step: step.index, library: .rendering)
    }
}
