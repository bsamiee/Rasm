internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import simd

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerGround() {
    registerMetalWorkload("WeatherLayer.cover") { resolution async throws(RenderingError) in
        let surfaces = try sharedSurfaces(resolution)
        let positions = try worldPositionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
        let upward = try normalTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0) { normal in SIMD3(normal.x, normal.z, normal.y) }
        let exposure = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
        return Workload(from: surfaces.natural, into: surfaces.output, answer: changes(light: 1.001...2, detail: 0.4...1.2, touched: 0.1...0.8, balance: 0.3...1.2)) {
            source, _, graph throws(RenderingError) in
            try WeatherLayer.cover(
                source: source, worldPosition: positions, normals: upward, skyExposure: exposure, destination: surfaces.output, amount: 0.65, height: 0.2, feather: 0.15, grain: 0.2, into: &graph,
                seed: 7)
        }
    }

    [UInt32(16), 32].forEach { side in
        registerMetalWorkload("GroundCover.encode", tags: ["patches": "\(side)x\(side)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let terrain = try scalarR16Texture(device: output.device, width: 256, height: 256, frame: 0)
            let density = try scalarR16Texture(device: output.device, width: 256, height: 256, frame: 1)
            let depth = try makeTexture(device: output.device, width: resolution.width, height: resolution.height, pixelFormat: .depth32Float, usage: .renderTarget, storageMode: .private)
            let camera = try defaultViewportCamera(width: resolution.width, height: resolution.height)
            let clipFromScene =
                switch camera.clipFromScene {
                case let clipFromScene?: clipFromScene
                case nil: throw RenderingError.unmet(.parameters)
                }
            let attachments = MTL4RenderPassDescriptor.color(output, load: .clear)
            attachments.depthAttachment.texture = depth
            attachments.depthAttachment.loadAction = .clear
            attachments.depthAttachment.storeAction = .store
            attachments.depthAttachment.clearDepth = try Double(camera.view(width: output.width, height: output.height).depth.empty)
            let clear = Pass.render(descriptor: attachments, label: "Ground cover clear")
            let species = [
                GroundCover.Species(height: 0.25...0.65, halfWidth: 0.03, flexibility: 0.6, color: SIMD3(0.22, 0.52, 0.18)),
                GroundCover.Species(height: 0.35...0.85, halfWidth: 0.025, flexibility: 0.8, color: SIMD3(0.32, 0.58, 0.22))
            ]
            let cover = GroundCover(
                species: species, patches: SIMD2(repeating: side), worldBoundsXZ: SIMD4(-4, -8, 8, 8), lodDistance: 12, wind: SIMD3(0.6, 0, 0.2),
                gusts: .init(wavelength: 1.6, advection: SIMD2(1.2, 0.4), evolution: 0.2), seed: 5, terrainAlignment: 0.55)
            return Workload(into: output) { step, graph throws(RenderingError) in
                try graph.encode(clear)
                try graph.encode(cover.passes(terrain: terrain, density: density, clipFromWorld: clipFromScene, camera: SIMD3(0, 1.5, 2), time: Double(step) / 60, into: output, depth: depth))
            } answer: { _, picture in
                let color = picture.mean()
                return [picture.drawn(on: 1e-3...1), Claim("green over red in the blades", color.y / color.x, in: 1.2...3.5)]
            }
        }
    }
}
