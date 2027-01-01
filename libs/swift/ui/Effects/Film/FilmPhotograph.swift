internal import Containers
internal import Encoding
public import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FilmPhotograph: ComputeEffect {
    private static let returned: Set<imaging_film_role> = [.returned, .print_returned, .heat]

    public var drivers: EffectDriver { pictures.values.drivers.union(gauge.rate == 0 && stop == nil ? [] : .clock) }
    public var authoredColors: [EffectColor] { pictures.values.authoredColors }

    public var withoutFlashes: Self {
        with { film in
            film.taking.gate?.flicker = 0
            film.showing.gate?.flicker = 0
            film.leaks = leaks.compactMap(\.steady)
        }
    }

    public func sourceTime(at time: Double) -> Double { sceneTime(at: time) }
    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { refusals(in: ()) }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        let roles = Set(pictures.keys).union([.scene]).union(frame.held == nil ? [] : Self.returned)
        return try exposed(in: frame).plan(size: frame.pixels, reading: .expected(roles)).reach
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (light, encoding) = try textures.working(.linear, in: frame, into: &graph)
        let picture = try graph.effectTexture(like: light, format: .rgba16Float, label: "Effects.Film")
        let inputs = try graph.textures(of: pictures, over: textures, in: frame) { role in
            switch role {
            case .exposed: .picture(encoding)
            case .guide, .dodging: .map()
            case .drawings, .spectrum: .swatch(encoding)
            default: .table
            }
        }
        var reading = try inputs.mapKeyedValues { role, picture throws(RenderingError) -> Pass.Plan.Resource? in
            switch role {
            case .drawings, .spectrum: .texture(try graph.leveled(picture)?.planes() ?? picture)
            default: .texture(picture)
            }
        }
        let photograph = try exposed(in: frame, working: encoding.encoding.gamut)
        let writing: [imaging_film_role: Pass.Plan.Resource] = [.picture: .texture(picture)]
        let primaries = encoding.encoding.primaries.rawValue
        let returned: SubmittedValue<[imaging_film_role: any MTLTexture]>? = try frame.survey.map { survey throws(RenderingError) in
            try textures.session.resources(of: imaging_film_role.self, for: .init(survey.size, primaries), in: graph) { _ throws(RenderingError) in SubmittedValue([:]) }
        }
        switch (returned, frame.held) {
        case (let returned?, .some):
            reading.merge(.pictures(returned.value(in: graph))) { _, far in far }
            reading[.scene] = .texture(light)
            try graph.encode(photograph.plan(reading: reading, writing: writing))
        case (let returned, _):
            let (stream, held, shown) = try textures.session.resources(of: Self.self, for: .init(light.extent, primaries), in: graph) { allocator throws(RenderingError) in
                let scene = try allocator.texture(width: light.width, height: light.height, pixelFormat: .rgba16Float, label: "Effects.Film.Scene")
                return (Pass.Plan.Stream(), scene, SubmittedValue<(process: imaging_film_process, seconds: Double, scene: Double)?>(nil))
            }
            let (process, seconds, scene) = (photograph.process, photograph.seconds, sceneTime(at: frame.context.time))
            let last = shown.value(in: graph)
            let isHeld = last?.scene == scene && last?.seconds != seconds
            let before = last.flatMap { last in last.process == process ? last.seconds : nil } ?? .infinity
            try graph.encode(isHeld ? [] : ImagePresentation.copy(light, into: held))
            reading[.scene] = .texture(held)
            let results = try graph.encode(photograph.plan(reading: reading, writing: writing, making: returned == nil ? [] : Self.returned, stream: stream, after: before))
            shown.keep((process, seconds, scene), in: &graph)
            try returned?.keep(
                Dictionary(uniqueKeysWithValues: Self.returned.map { role throws(RenderingError) in (role, try RenderingError.require(results[role]?.texture, or: .unavailable(.plan))) }), in: &graph)
        }
        try textures.present(picture, as: encoding, in: frame, into: &graph)
    }

    private func exposed(in frame: EffectFrame, working gamut: shading_color_gamut? = nil) throws(RenderingError) -> Self {
        let part = frame.part
        let x = origin.x.addingReportingOverflow(part?.origin.x ?? 0)
        let y = origin.y.addingReportingOverflow(part?.origin.y ?? 0)
        try RenderingError.require(!x.overflow && !y.overflow, .unfit, at: "origin", stating: "This part of the frame lies past the pixels a picture counts")
        return with { film in
            film.pictures = [:]
            film.seconds += frame.context.time
            film.process.working = gamut ?? process.working
            film.origin = .init(x: x.partialValue, y: y.partialValue)
            film.frame = self.frame == .zero ? part.map { part in SIMD2(part.whole.x, part.whole.y) } ?? .zero : self.frame
        }.held
    }
}

extension imaging_light_leak { var steady: Self? { place == .gate ? with { leak in leak.flicker = 0 } : nil } }
