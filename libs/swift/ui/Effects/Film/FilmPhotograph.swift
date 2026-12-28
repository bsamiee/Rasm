public import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

private final class BurningFilm: Sendable {
    let stream = Pass.Plan.Stream()
    let shown = Mutex<(process: Film_tables, seconds: Double)?>(nil)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FilmPhotograph: ComputeEffect {
    public var drivers: EffectDriver { gauge.rate == 0 && burn == nil ? [] : .clock }

    public var withoutFlashes: Self {
        with { film in
            film.taking.gate?.flicker = 0
            film.showing.gate?.flicker = 0
            film.leaks = leaks.compactMap(\.steady)
        }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (scene, encoding) = try textures.working(.linear, in: frame, into: &graph)
        let burning = try textures.session.resources(of: Self.self, for: scene.pixelFormat, in: graph) { _ in BurningFilm() }
        let picture = try graph.effectTexture(like: scene, format: .rgba16Float, label: "Effects.Film")
        let photograph = with { film in
            film.seconds += frame.context.time
            film.process.working = encoding.encoding.gamut
        }
        let (process, seconds) = (photograph.process, photograph.seconds)
        let last = graph.isPrepared(burning) ? nil : burning.shown.withLock(\.self)
        let before = last.flatMap { last in identical(last.process, process) ? last.seconds : nil } ?? .infinity
        try graph.encode(photograph.plan(reading: [.scene: .texture(scene)], writing: [.picture: .texture(picture)], stream: burning.stream, after: before))
        graph.onSubmission(of: burning) { burning.shown.withLock { shown in shown = (process, seconds) } }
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

extension shading_color_encoding {
    fileprivate var gamut: metal_working_gamut {
        switch primaries {
        case .rec709: rec709_gamut
        case .display_p3: display_p3_gamut
        case .rec2020: rec2020_gamut
        case .acescg: acescg_gamut
        }
    }
}
