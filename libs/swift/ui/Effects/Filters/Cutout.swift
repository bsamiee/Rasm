internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Cutout: ComputeEffect, LayerEffect {
    @Init(label: "_") public var matte: Following
    public var look: imaging_foreground = .hair
    public var scene: FieldPicture? = nil
    public var motion: PictureMotion? = nil

    public var drivers: EffectDriver { [matte.field.drivers, scene?.drivers ?? [], motion?.drivers ?? [], look.half_life > 0 ? .clock : []] }
    public var authoredColors: [EffectColor] { matte.authoredColors + (scene?.authoredColors ?? []) + (motion?.authoredColors ?? []) }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { look.refusals }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (picture, encoding) = try textures.working(.linear, in: frame, into: &graph)
        let mask = try graph.picture(of: matte, over: textures, in: frame)
        let scene = try graph.texture(laying: scene, as: encoding, over: textures, in: frame)
        let output = try graph.effectTexture(like: picture, format: .rgba16Float, label: "Effects.Cutout")
        switch frame.held {
        case let survey?:
            let windows = try parts(textures, in: survey, into: graph)
            try windows.draw(look.held, of: picture, matte: mask, before: scene, from: frame.part?.origin ?? .init(), at: frame.context.time, to: output, into: &graph)
        case nil:
            let stream = try textures.session.resources(of: Self.self, for: .init(picture.width, picture.height), in: graph) { _ in TimedStream() }.proposed(at: frame.context.time, in: &graph)
            let moved = try graph.motion(of: motion, over: textures, in: frame)
            let role: imaging_foreground_role = scene == nil ? .cutout : .composed
            try graph.encode(look.held.plan(of: picture, matte: mask, before: scene, moved: moved, interval: Float(stream.interval), into: [role: output], on: stream.stream))
        }
        try textures.present(output, as: encoding, in: frame, into: &graph)
    }

    private func parts(_ textures: EffectTextures, in survey: EffectSurvey, into graph: borrowing PassGraph) throws(RenderingError) -> ForegroundWindows {
        let keeps = look.half_life > 0
        return try textures.session.resources(of: ForegroundWindows.self, for: .init(survey.size, survey.halvings, keeps), in: graph) { allocator throws(RenderingError) in
            try ForegroundWindows(size: survey.size, halved: survey.halvings, keepingCoverage: keeps) { size, format throws(RenderingError) in
                try allocator.texture(width: size.x, height: size.y, pixelFormat: format, label: "Effects.Cutout")
            }
        }
    }
}

extension Cutout: SweptEffect {
    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        try look.held.reach(size: frame.pixels, halved: frame.held?.halvings ?? 0, gathering: false, beforeScene: scene != nil, keepingCoverage: look.half_life > 0)
    }

    func sweeps(in frame: EffectFrame) throws(RenderingError) -> [EffectSweep] {
        try frame.held.map { survey throws(RenderingError) in
            let reach = try look.held.reach(size: survey.size, halved: survey.halvings, gathering: true, beforeScene: scene != nil, keepingCoverage: look.half_life > 0)
            return [
                EffectSweep(reach: reach) { textures, frame, window, graph throws(RenderingError) in
                    let windows = try parts(textures, in: survey, into: graph)
                    let picture = try textures.working(.linear, in: frame, into: &graph).picture
                    let mask = try graph.picture(of: matte, over: textures, in: frame)
                    let moved = try graph.motion(of: motion, over: textures, in: frame)
                    try windows.gather(look.held, of: picture, matte: mask, over: window, at: frame.context.time, moved: moved, into: &graph)
                }
            ]
        } ?? []
    }
}
