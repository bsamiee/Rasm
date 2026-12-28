internal import Effects
internal import EffectsLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let ground = effect_ground(
    soil: effect_ground_soil(porosity: 0.12, depth: 0.006, seepage: 0, roughness: 0.002, hollows: 0.006, spacing: 2.5, run: 4, seed: 1),
    snow: effect_ground_snow(
        density: 70, repose: SIMD2(0.56, 0.96), drifting: 1, drift: 3, raggedness: 0.2, melt_height: -100_000, feather: 5, color: packed_float3(x: 0.92, y: 0.93, z: 0.95), relief: 0.08, sparkle: 4,
        facets: 60_000), turbidity: 10)

private let light = effect_ground_light(direction: packed_float3(x: 0.48, y: 0.8, z: 0.36), sun: packed_float3(x: 1, y: 0.96, z: 0.9), sky: packed_float3(x: 0.3, y: 0.34, z: 0.4))

private func plant(_ height: ClosedRange<Float>, halfWidth: Float, flexibility: Float, tip: SIMD3<Float>) -> effect_ground_plant {
    var plant = effect_ground_plant()
    let shades = [Float(0.18), 0.45, 0.75, 1].map { share in packed_float3(x: tip.x * share, y: tip.y * share, z: tip.z * share) }
    plant.colors = (shades[0], shades[1], shades[2], shades[3])
    (plant.passed, plant.height, plant.lean) = (packed_float3(x: 0.7, y: 1, z: 0.3), SIMD2(height.lowerBound, height.upperBound), SIMD2(0.1, 0.5))
    (plant.droop, plant.most_droop, plant.half_width) = (0.4, 0.4, halfWidth)
    (plant.flexibility, plant.yielding, plant.gloss, plant.variation, plant.share) = (flexibility, 0.6, 0.03, 0.16, 1)
    return plant
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerGround() {
    Weather.allCases.forEach { weather in
        registerMetalWorkload("GroundWeather.encode", tags: ["kind": weather.rawValue]) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let session = ComputeEffectSession(device: surfaces.device)
            let settled = GroundWeather(ground, after: weather.storm, light: light)
            return Workload(from: surfaces.natural, into: surfaces.output, answer: changes(light: 0.3...3, detail: 0.2...2, touched: 0.1...1)) { source, step, graph throws(RenderingError) in
                try settled.encode(
                    EffectTextures(source: source, destination: surfaces.output, session: session),
                    in: EffectFrame(covering: surfaces.output, context: EffectContext(time: Weather.moment + Double(step) / 60)), into: &graph)
            }
        }
    }

    [Float(100), 400].forEach { density in
        registerMetalWorkload("GroundCover.plan", tags: ["plants": "\(Int(density)) per square meter"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let terrain = try scalarR16Texture(device: output.device, width: 256, height: 256, frame: 0)
            let shares = try scalarR16Texture(device: output.device, width: 256, height: 256, frame: 1)
            let depth = try makeTexture(device: output.device, width: resolution.width, height: resolution.height, pixelFormat: .depth32Float, usage: .renderTarget, storageMode: .private)
            let camera = try defaultViewportCamera(width: resolution.width, height: resolution.height)
            let attachments = MTL4RenderPassDescriptor.color(output, load: .clear)
            attachments.depthAttachment.texture = depth
            attachments.depthAttachment.loadAction = .clear
            attachments.depthAttachment.storeAction = .store
            attachments.depthAttachment.clearDepth = try Double(camera.view(width: output.width, height: output.height).depth.empty)
            let clear = Pass.render(descriptor: attachments, label: "Ground cover clear")
            let plants = [
                plant(0.25...0.65, halfWidth: 0.03, flexibility: 0.6, tip: SIMD3(0.22, 0.52, 0.18)), plant(0.35...0.85, halfWidth: 0.025, flexibility: 0.8, tip: SIMD3(0.32, 0.58, 0.22))
            ]
            let field = effect_ground_cover(
                corner: SIMD2(-4, -8), area: SIMD2(8, 8), density: density, clump: 0.4, clustering: 1, cut: 100, shade: 0.7, distance: 12, thinning: 0.875, widening: 2.2, alignment: 0.55,
                taper: SIMD2(0.76, 0.4), seed: 5)
            let cover = GroundCover(plants, over: field, in: Weather.rain.storm, snow: ground.snow, light: light, terrain: terrain, density: shares)
            return Workload(into: output) { step, graph throws(RenderingError) in
                try graph.encode(clear)
                _ = try graph.encode(cover.plan(over: output, depth: depth, from: camera, at: Weather.moment + Double(step) / 60))
            } answer: { _, picture in
                let color = picture.mean()
                return [picture.drawn(on: 1e-3...1), Claim("green over red in the blades", color.y / color.x, in: 1.2...3.5)]
            }
        }
    }
}
