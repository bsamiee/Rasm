internal import Effects
internal import EffectsLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

internal enum Weather: String, CaseIterable, Sendable {
    case rain
    case snow

    internal static let moment: Double = 1_000

    internal var storm: Storm {
        switch self {
        case .rain: Storm(.shower)
        case .snow: Storm(.snowfall)
        }
    }

    fileprivate var look: effect_precipitation {
        switch self {
        case .rain: .rain
        case .snow: .snow
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerWater() {
    Weather.allCases.forEach { weather in
        registerMetalWorkload("Precipitation.encode", tags: ["kind": weather.rawValue]) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let session = ComputeEffectSession(device: surfaces.device)
            let falling = Precipitation(weather.look, of: weather.storm)
            return Workload(from: surfaces.natural, into: surfaces.output, answer: changes(light: 0.7...2, detail: 0.3...1.5, touched: 0.001...1)) { source, step, graph throws(RenderingError) in
                try falling.encode(
                    EffectTextures(source: source, destination: surfaces.output, session: session),
                    in: EffectFrame(covering: surfaces.output, context: EffectContext(time: Weather.moment + Double(step) / 60)), into: &graph)
            }
        }
    }

    registerMetalWorkload("PaneDrops.encode") { resolution async throws(RenderingError) in
        let surfaces = try sharedSurfaces(resolution)
        let session = ComputeEffectSession(device: surfaces.device)
        let drops = PaneDrops(in: Weather.rain.storm)
        return Workload(from: surfaces.natural, into: surfaces.output, answer: changes(light: 0.7...1.3, detail: 0.5...2, touched: 0.02...1)) { source, step, graph throws(RenderingError) in
            try drops.encode(
                EffectTextures(source: source, destination: surfaces.output, session: session), in: EffectFrame(covering: surfaces.output, context: EffectContext(time: Double(step) / 60)),
                into: &graph)
        }
    }

    [128, 256].forEach { cells in
        registerMetalWorkload("OceanSurface.encode", tags: ["grid": "\(cells)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let session = ComputeEffectSession(device: output.device)
            var sun = metal_light()
            (sun.shape, sun.angular_radius) = (metal_light_shape_distant, 0.00465)
            (sun.center, sun.radiance) = (packed_float3(x: 0.4, y: 0.35, z: 0.85), packed_float3(x: 44_000, y: 42_000, z: 39_000))
            let ocean = OceanSurface(lamps: [sun], resolution: cells)
            return Workload(into: output) { step, graph throws(RenderingError) in
                try ocean.encode(
                    EffectTextures(destination: output, session: session), in: EffectFrame(covering: output, context: EffectContext(time: Double(step) / 60)), into: &graph)
            } answer: { _, picture in
                [Claim("light", picture.light, in: 1e-4...20), Claim("detail against light", picture.detail / picture.light, in: 1e-4...1)]
            }
        }
    }
}
