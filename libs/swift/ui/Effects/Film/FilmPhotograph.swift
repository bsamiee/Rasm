internal import Containers
public import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

private final class ReturnedLight: Sendable { let pictures = Mutex<[imaging_film_role: any MTLTexture]>([:]) }

private final class RunningFilm: Sendable {
    let stream = Pass.Plan.Stream()
    let scene: any MTLTexture
    let shown = Mutex<(process: imaging_film_process, seconds: Double, scene: Double)?>(nil)

    init(scene: any MTLTexture) { self.scene = scene }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FilmPhotograph: ComputeEffect {
    public var drivers: EffectDriver { pictures.values.drivers.union(gauge.rate == 0 && stop == nil ? [] : .clock) }

    public var withoutFlashes: Self {
        with { film in
            film.taking.gate?.flicker = 0
            film.showing.gate?.flicker = 0
            film.leaks = leaks.compactMap(\.steady)
        }
    }

    public func sourceTime(at time: Double) -> Double { sceneTime(at: time) }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { refusals(in: ()) }

    private static let returned: Set<imaging_film_role> = [.returned, .print_returned, .heat]

    private func exposed(in frame: EffectFrame, working gamut: shading_color_gamut? = nil) -> Self {
        let part = frame.part
        return with { film in
            film.pictures = [:]
            film.seconds += frame.context.time
            film.process.working = gamut ?? process.working
            film.origin = part.map { part in shading_kernel_origin(x: origin.x + part.origin.x, y: origin.y + part.origin.y) } ?? origin
            film.frame = part.map { part in self.frame == .zero ? SIMD2(part.whole.x, part.whole.y) : self.frame } ?? self.frame
        }.held
    }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        let roles = Set(pictures.keys).union([.scene]).union(frame.held == nil ? [] : Self.returned)
        return try exposed(in: frame).plan(size: frame.pixels, reading: .expected(roles)).reach
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (light, encoding) = try textures.working(.linear, in: frame, into: &graph)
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
        let photograph = exposed(in: frame, working: encoding.encoding.gamut)
        let returned = try frame.survey.map { survey throws(RenderingError) in
            try textures.session.resources(of: ReturnedLight.self, for: .init(survey.size.x, survey.size.y), in: graph) { _ throws(RenderingError) in ReturnedLight() }
        }
        switch (returned, frame.held) {
        case (let returned?, .some):
            let far = returned.pictures.withLock { pictures in pictures.mapValues { texture in Pass.Plan.Resource?.some(.texture(texture)) } }
            let reading = given.merging(far) { _, far in far }.merging([.scene: .texture(light)]) { _, scene in scene }
            try graph.encode(photograph.plan(reading: reading, writing: [.picture: .texture(picture)]))
        case (let returned, _):
            let results = try run(photograph, over: light, reading: given, into: picture, making: returned == nil ? [] : Self.returned, in: textures, at: frame.context.time, into: &graph)
            returned.map { returned in
                graph.onSubmission(of: returned) {
                    returned.pictures.withLock { pictures in pictures = Dictionary(uniqueKeysWithValues: Self.returned.compactMap { role in results[role]?.texture.map { texture in (role, texture) } })
                    }
                }
            }
        }
        try textures.present(picture, as: encoding, in: frame, into: &graph)
    }

    private func run(
        _ photograph: Self, over light: any MTLTexture, reading given: [imaging_film_role: Pass.Plan.Resource?], into picture: any MTLTexture, making made: Set<imaging_film_role>,
        in textures: EffectTextures, at time: Double, into graph: inout PassGraph
    ) throws(RenderingError) -> Pass.Plan.Results {
        let film = try textures.session.resources(of: Self.self, for: .init(light.width, light.height), in: graph) { allocator throws(RenderingError) in
            RunningFilm(scene: try allocator.texture(width: light.width, height: light.height, pixelFormat: .rgba16Float, label: "Effects.Film.Scene"))
        }
        let reading = given.merging([.scene: .texture(film.scene)]) { _, scene in scene }
        let (process, seconds, scene) = (photograph.process, photograph.seconds, sceneTime(at: time))
        let last = graph.isPrepared(film) ? nil : film.shown.withLock(\.self)
        let isHeld = last.map { last in last.scene == scene && last.seconds != seconds } ?? false
        let before = last.flatMap { last in identical(last.process, process) ? last.seconds : nil } ?? .infinity
        try graph.encode(isHeld ? [] : ImagePresentation.copy(light, into: film.scene))
        let results = try graph.encode(photograph.plan(reading: reading, writing: [.picture: .texture(picture)], making: made, stream: film.stream, after: before))
        graph.onSubmission(of: film) { film.shown.withLock { shown in shown = (process, seconds, scene) } }
        return results
    }
}

extension imaging_light_leak {
    var steady: Self? {
        var leak = self
        leak.flicker = 0
        return place == .gate ? leak : nil
    }
}
