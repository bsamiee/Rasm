public import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

private final class RunningFilm: Sendable {
    let stream = Pass.Plan.Stream()
    let scene: any MTLTexture
    let shown = Mutex<(process: Film_process, seconds: Double, scene: Double)?>(nil)

    init(scene: any MTLTexture) { self.scene = scene }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FilmPhotograph: ComputeEffect {
    public var drivers: EffectDriver { pictures.values.drivers.union(gauge.rate == 0 && burn == nil ? [] : .clock) }

    public var withoutFlashes: Self {
        with { film in
            film.taking.gate?.flicker = 0
            film.showing.gate?.flicker = 0
            film.leaks = leaks.compactMap(\.steady)
        }
    }

    public func sourceTime(at time: Double) -> Double { sceneTime(at: time) }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { refusals(in: ()) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (light, encoding) = try textures.working(.linear, in: frame, into: &graph)
        let film = try textures.session.resources(of: Self.self, for: (light.width, light.height), in: graph) { allocator throws(RenderingError) in
            RunningFilm(scene: try allocator.texture(width: light.width, height: light.height, pixelFormat: .rgba16Float, label: "Effects.Film.Scene"))
        }
        let picture = try graph.effectTexture(like: light, format: .rgba16Float, label: "Effects.Film")
        let held = try graph.textures(of: pictures, over: textures, in: frame) { role in
            switch role {
            case .exposed: .picture(encoding)
            case .guide, .dodging: .map()
            case .drawings, .spectrum: .swatch(encoding)
            default: .table
            }
        }
        let given = try held.mapKeyedValues { role, picture throws(RenderingError) -> Pass.Plan.Resource? in
            switch role {
            case .drawings, .spectrum: .texture(try textures.leveled(picture, into: &graph)?.planes() ?? picture)
            default: .texture(picture)
            }
        }
        let reading = given.merging([.scene: .texture(film.scene)]) { _, scene in scene }
        let photograph = with { film in
            film.pictures = [:]
            film.seconds += frame.context.time
            film.process.working = encoding.encoding.gamut
        }
        let (process, seconds, scene) = (photograph.process, photograph.seconds, sceneTime(at: frame.context.time))
        let last = graph.isPrepared(film) ? nil : film.shown.withLock(\.self)
        let isHeld = last.map { last in last.scene == scene && last.seconds != seconds } ?? false
        let before = last.flatMap { last in identical(last.process, process) ? last.seconds : nil } ?? .infinity
        try graph.encode(isHeld ? [] : ImagePresentation.copy(light, into: film.scene))
        try graph.encode(photograph.held.plan(reading: reading, writing: [.picture: .texture(picture)], stream: film.stream, after: before))
        graph.onSubmission(of: film) { film.shown.withLock { shown in shown = (process, seconds, scene) } }
        try textures.present(picture, as: encoding, in: frame, into: &graph)
    }
}

extension Light_leak {
    internal var steady: Self? {
        var leak = self
        leak.flicker = 0
        return place == .gate ? leak : nil
    }
}
