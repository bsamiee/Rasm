internal import Effects
internal import EffectsLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout

// --- [FIXTURES] ------------------------------------------------------------------------

internal enum Weather: String, CaseIterable, Sendable {
    case rain
    case snow

    internal static let moment: Double = 600

    private var frozen: Float { self == .snow ? 1 : 0 }

    internal var storm: Storm {
        let wind = shading_weather_wind(velocity: packed_float3(x: 3, y: 0, z: 1), roughness: 0.03, gustiness: 0.15, gust_length: 25, gust_life: 12, seed: 1)
        let fall = shading_weather_precipitation(rate: 8 - 5 * frozen, frozen: frozen, temperature: 268, mist: 2e-4, seed: 11)
        return Storm([shading_weather_spell(wind: wind, fall: fall, seconds: 3_600, onset: 60, drying: 0.05, air: 286 - 18 * frozen, sunshine: 0)])
    }

    fileprivate var look: effect_precipitation {
        let streak = effect_precipitation_streak(longest: 10_000, tail_width: 1, tail_opacity: 1, head_opacity: 1, falloff: 1, softness: 0.35 * frozen)
        return effect_precipitation(
            streak: streak, count: 1, width: 1, pace: 1, sway: 0.035 * frozen, rimed: 0, curtains: 0.25, ringing: 0.35 * (1 - frozen), tint: packed_float3(x: 1, y: 1, z: 1), light: 0, nearest: 1,
            farthest: 60, shutter: 1.0 / 60, aperture: 0, focus: 10, sheets: 3)
    }
}

private let pane = effect_drops(
    facing: packed_float3(x: 0, y: 0, z: 1), size: SIMD2(0.8, 0.45), contact: SIMD2(0.6, 1.3), retention: 1, tension: 0.073, viscosity: 0.001, width: 1, start: 0.2, condensing: 0, angle: 0.9,
    capacity: 4_096, seed: 1)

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
        let drops = PaneDrops(pane, in: Weather.rain.storm)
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
