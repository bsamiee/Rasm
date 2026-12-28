internal import Effects
internal import Fixtures
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let fieldResolution = Resolution(width: 512, height: 512)

private let liquidGrids = [(particles: 1_024, cellSize: 8), (particles: 4_096, cellSize: 8), (particles: 4_096, cellSize: 16)]

private let fields = [
    EffectCase(FieldImageEffect.signedDistance(), ["field": "distance"], over: .cutout) { source, output in
        let extent = SIMD2(source.texels.width, source.texels.height)
        let radius = (source.mean().w * Float(extent.x * extent.y) / .pi).squareRoot()
        let corner = hypot(Float(extent.x), Float(extent.y)) / 2 - radius
        return [
            Claim("distance at the center of the disk", output[extent.x / 2, extent.y / 2].x, in: (-radius - 1.5)...(1.5 - radius)),
            Claim("distance at the corner", output[0, 0].x, in: (corner - 1.5)...(corner + 1.5))
        ]
    }
]

private let radiances = [4, 6].map { levels in
    EffectCase(
        FieldImageEffect.radiance(baseInterval: 4, probeSpacing: 2, maximumLevels: levels), ["field": "radiance", "levels": "\(levels)"],
        answer: changes(light: 0.05...8, detail: 0...1.5, balance: 0.02...8))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerSimulation() {
    registerEffects(fields + radiances)

    [FieldSimulation.Fluid().pressureIterations, 80].forEach { pressureIterations in
        registerMetalWorkload("FieldSimulation.fluid", tags: ["iterations": "\(pressureIterations)"], at: fieldResolution) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let forces = try resolution.textures(on: surfaces.device, velocity2DTexture)
            let session = ComputeEffectSession(device: surfaces.device)
            let fluid = FieldSimulation.Fluid(damping: 0.25, dissipation: 0.35, buoyancy: 0.1, swirl: 0.2, pressureIterations: pressureIterations)
            return Workload(into: surfaces.output) { step, graph throws(RenderingError) in
                try FieldSimulation.fluid(
                    fluid, deltaTime: 1 / 60, force: forces[cycling: step], injection: surfaces.natural[cycling: step], destination: surfaces.output, session: session, into: &graph)
            } answer: { step, picture in
                let added = 1 - exp(-fluid.injectionRate / 60)
                let kept = (1 - added) * exp(-fluid.dissipation / 60)
                let filled = added * (1 - pow(kept, Float(step + 1))) / (1 - kept)
                return [Claim("dye against what \(step + 1) steps leave", picture.mean().w / filled, in: 0.9...1.1)]
            }
        }
    }

    [160, 640].forEach { pixelsPerSecond in
        registerMetalWorkload("Waves.field", tags: ["pixelsPerSecond": "\(pixelsPerSecond)"], at: fieldResolution) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let elevations = try resolution.textures(on: output.device, scalarR16Texture)
            let session = ComputeEffectSession(device: output.device)
            let waves = Waves(
                speed: Float(pixelsPerSecond) / Float(resolution.height), damping: 0.15, raised: .picture(.texture(elevations[0])), pushed: .picture(.texture(elevations[1])),
                space: SimulationSpace(cells: resolution.width))
            return Workload(into: output) { step, graph throws(RenderingError) in
                let frame = EffectFrame(covering: output, context: EffectContext(time: Double(step) / 60))
                let slope = try waves.field(.slope, of: EffectTextures(destination: output, session: session), in: frame, into: &graph)
                try graph.encode(Pass.fields([FieldTarget(slope, into: output)], over: FieldBox(SIMD2(Float(output.width), Float(output.height)))).passes)
            } answer: { _, picture in
                let steepness = picture.mean { texel in simd_abs(texel) } / Float(resolution.height)
                return [Claim("mean slope across, in heights a cell", steepness.x, in: 1e-5...0.02), Claim("mean slope down, in heights a cell", steepness.y, in: 1e-5...0.02)]
            }
        }
    }

    registerMetalWorkload("ReactionDiffusion.encode") { resolution async throws(RenderingError) in
        let output = try resolution.output()
        let pictures = try resolution.sources(on: output.device)
        let session = ComputeEffectSession(device: output.device)
        let pattern = ReactionDiffusion(cells: min(resolution.width, resolution.height))
        return Workload(into: output) { step, graph throws(RenderingError) in
            try pattern.encode(
                EffectTextures(source: pictures[cycling: step], destination: output, session: session), in: EffectFrame(covering: output, context: EffectContext(time: Double(step) / 60)), into: &graph)
        } answer: { _, picture in
            [Claim("light", picture.light, in: 0.001...2), Claim("detail", picture.detail, in: 1e-5...0.5)]
        }
    }

    liquidGrids.forEach { row in
        registerMetalWorkload("LiquidParticles.encode", tags: ["particles": "\(row.particles)", "cellSize": "\(row.cellSize)"]) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let containers = try resolution.textures(on: surfaces.device, DistancePicture.signed.mask)
            let session = ComputeEffectSession(device: surfaces.device)
            let side = Float(min(surfaces.output.width, surfaces.output.height))
            let liquid = LiquidParticles(count: row.particles, spawn: SIMD4(400, 200, 800, 400) / side, cellSize: Float(row.cellSize) / side, seed: 7)
            return Workload(from: surfaces.natural, into: surfaces.output, answer: changes(light: 0.5...1.1, detail: 0.5...1.2, touched: 0.0005...0.6)) { source, _, graph throws(RenderingError) in
                try liquid.encode(
                    source: source, container: containers[0], destination: surfaces.output, deltaTime: 1 / 60, tint: SIMD4(0.25, 0.72, 0.95, 0.85), refraction: 12 / side, session: session,
                    into: &graph)
            }
        }
    }
}
