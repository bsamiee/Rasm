internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout

// --- [FIXTURES] ------------------------------------------------------------------------

private let weatherKinds: KeyValuePairs<String, WeatherLayer.Kind> = ["rain": .rain, "snow": .snow]

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerWater() {
    weatherKinds.forEach { name, kind in
        registerMetalWorkload("WeatherLayer.precipitation", tags: ["kind": name]) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let positions = try worldPositionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
            let directions = try rayDirections(device: surfaces.device, width: resolution.width, height: resolution.height)
            return Workload(from: surfaces.natural, into: surfaces.output, answer: changes(light: 0.7...2, detail: 0.3...1.5, touched: 0.001...1)) { source, step, graph throws(RenderingError) in
                try WeatherLayer.precipitation(
                    kind, source: source, worldPosition: positions, rayDirections: directions, destination: surfaces.output, camera: SIMD3(0, 0, 4), distance: 0.5...20,
                    time: Double(step % 2) * 0.5 + 0.1, into: &graph, flakeSpacing: 0.6, amount: 0.75, wind: SIMD3(0.4, -1, 0), seed: 11)
            }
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
