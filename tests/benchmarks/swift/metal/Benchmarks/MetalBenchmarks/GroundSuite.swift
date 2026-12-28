internal import Effects
internal import EffectsLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let light = effect_ground_light(direction: packed_float3(x: 0.48, y: 0.8, z: 0.36), sun: packed_float3(x: 1, y: 0.96, z: 0.9), sky: packed_float3(x: 0.3, y: 0.34, z: 0.4))

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerGround() {
    Weather.allCases.forEach { weather in
        registerMetalWorkload("GroundWeather.encode", tags: ["kind": weather.rawValue]) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let session = ComputeEffectSession(device: surfaces.device)
            let settled = GroundWeather(after: weather.storm, light: light)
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
            var field = effect_ground_cover.meadow
            (field.corner, field.area, field.density, field.distance) = (SIMD2(-4, -8), SIMD2(8, 8), density, 12)
            let cover = GroundCover([.meadow, .reed], over: field, in: Weather.rain.storm, light: light, terrain: terrain, density: shares)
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
