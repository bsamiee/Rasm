internal import Effects
internal import Fixtures
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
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

private let growth = EffectCase(Reaction(space: SimulationSpace(cells: 1_080)), at: .running, answer: changes(light: 0.1...2, detail: 0.1...1.5, touched: 0.3...1, balance: nil))

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerSimulation() {
    registerEffects(fields + radiances + [growth])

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

    [Float(0.25), 1].forEach { speed in
        registerMetalWorkload("Waves.field", tags: ["speed": "\(speed)"], at: fieldResolution) { resolution async throws(RenderingError) in
            let output = try resolution.output(.r32)
            let mode = try sampledTexture(device: output.device, width: resolution.width, height: resolution.height, texels: .r32) { x, _ in
                0.1 * cos((Float(x) + 0.5) / Float(resolution.width) * .pi)
            }
            let raised = Field.picture(.texture(mode), extent: SIMD3(1, 1, 0), unit: parameter_unit_meter, lanes: 0..<1)
            let waves = Waves(speed: speed, damping: 0, raised: raised)
            let textures = EffectTextures(destination: output, session: ComputeEffectSession(device: output.device))
            let frame = EffectFrame(covering: output)
            return Workload(into: output) { step, graph throws(RenderingError) in
                let height = try waves.field(.height, of: textures, in: frame.at(Double(step) / 60), into: &graph)
                try graph.encode(Pass.fields([FieldTarget(height, into: output)], over: FieldBox(SIMD2(1, 1))).passes)
            } answer: { step, picture in
                let turned = Float(cos(Double.pi * Double(speed) * Double(step) / 60))
                let right = picture.texels.values.indices.count { index in
                    let place = (Float(index % resolution.width) + 0.5) / Float(resolution.width)
                    return abs(picture.texels.values[index].x - 0.1 * cos(place * .pi) * turned) < 0.005
                }
                return [Claim("share of the surface where a standing wave has it", Float(right) / Float(picture.texels.values.count), in: 0.999...1)]
            }
        }
    }

    liquidGrids.forEach { row in
        registerMetalWorkload("LiquidParticles.encode", tags: ["particles": "\(row.particles)", "cellSize": "\(row.cellSize)"]) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let containers = try resolution.textures(on: surfaces.device, DistancePicture.signed.mask)
            let session = ComputeEffectSession(device: surfaces.device)
            let side = Float(min(surfaces.output.width, surfaces.output.height))
            let container = Field.picture(.texture(containers[0]), extent: SIMD3(Float(containers[0].width), Float(containers[0].height), 0), lanes: 0..<1)
            let liquid = LiquidParticles(count: row.particles, spawn: SIMD4(400, 200, 800, 400) / side, container: container, cellSize: Float(row.cellSize) / side, seed: 7)
            let frame = EffectFrame(covering: surfaces.output)
            return Workload(from: surfaces.natural, into: surfaces.output, answer: changes(light: 0.5...1.1, detail: 0.5...1.2, touched: 0.0005...0.6)) { source, step, graph throws(RenderingError) in
                try liquid.encode(EffectTextures(source: source, destination: surfaces.output, session: session), in: frame.at(Double(step) / 60), into: &graph)
            }
        }
    }
}
