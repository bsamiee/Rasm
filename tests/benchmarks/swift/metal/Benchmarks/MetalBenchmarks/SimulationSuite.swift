internal import Effects
internal import EffectsLayout
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let morphSpacing: Float = 1.0 / 128

private let pyramidLevels = 5

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum SimulationSuite {
    internal static func register() {
        registerMetalWorkload("SpatialCellIndex.encode", tags: ["points": "32768", "cellSize": "8"]) { () async throws(RenderingError) in
            let device = try Renderer.shared.device
            var lcgA = DeterministicLCG(seed: workloadSeed ^ 0x5100)
            var lcgB = DeterministicLCG(seed: workloadSeed ^ 0x5101)
            let pointsA = try makeBuffer((0..<32_768).map { _ in SIMD2<Float>(lcgA.nextUnit() * 512, lcgA.nextUnit() * 512) }, device: device)
            let pointsB = try makeBuffer((0..<32_768).map { _ in SIMD2<Float>(lcgB.nextUnit() * 512, lcgB.nextUnit() * 512) }, device: device)
            let grid = SIMD2<UInt32>(repeating: 64)
            let session = ComputeEffectSession(device: device)
            return WorkloadDescriptor(label: "Sim.cellSort", trackedAllocations: [pointsA, pointsB]) { frame, graph throws(RenderingError) in
                .buffer(try SpatialCellIndex.encode(points: frame == 0 ? pointsA : pointsB, count: 32_768, cellSize: 8, size: grid, into: &graph, session: session).offsets)
            }
        }

        let fieldResolution = Resolution(width: 512, height: 512)
        registerMetalWorkload("FieldSimulation.fluid", tags: ["iterations": "\(FieldSimulation.Fluid().pressureIterations)", "resolution": fieldResolution.label]) { () async throws(RenderingError) in
            let surfaces = try sharedSurfaces(fieldResolution)
            let forceA = try velocity2DTexture(device: surfaces.device, width: fieldResolution.width, height: fieldResolution.height, frame: 0)
            let forceB = try velocity2DTexture(device: surfaces.device, width: fieldResolution.width, height: fieldResolution.height, frame: 1)
            let session = ComputeEffectSession(device: surfaces.device)
            let fluid = FieldSimulation.Fluid(damping: 0.25, dissipation: 0.35, buoyancy: 0.1, swirl: 0.2, pressureIterations: FieldSimulation.Fluid().pressureIterations)
            return WorkloadDescriptor(label: "Sim.fluid", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [forceA, forceB], evolves: true) {
                frame, graph throws(RenderingError) in
                try FieldSimulation.fluid(
                    fluid, deltaTime: 1 / 60, force: frame == 0 ? forceA : forceB, injection: frame == 0 ? surfaces.naturalA : surfaces.naturalB, destination: surfaces.output, session: session,
                    into: &graph)
            }
        }

        registerMetalWorkload("FieldSimulation.wave", tags: ["substeps": "16", "resolution": fieldResolution.label]) { () async throws(RenderingError) in
            let surfaces = try sharedSurfaces(fieldResolution)
            let elevA = try scalarR16Texture(device: surfaces.device, width: fieldResolution.width, height: fieldResolution.height, frame: 0)
            let elevB = try scalarR16Texture(device: surfaces.device, width: fieldResolution.width, height: fieldResolution.height, frame: 1)
            let forcing = try scalarR16Texture(device: surfaces.device, width: fieldResolution.width, height: fieldResolution.height, frame: 1)
            let session = ComputeEffectSession(device: surfaces.device)
            let side = Float(min(surfaces.output.width, surfaces.output.height))
            let wave = FieldSimulation.Wave(speed: Float(16) * 45 / side, damping: 0.15, gradientStrength: 1, maximumSubsteps: 16)
            return WorkloadDescriptor(label: "Sim.wave", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [elevA, elevB, forcing], evolves: true) {
                frame, graph throws(RenderingError) in
                try FieldSimulation.wave(wave, deltaTime: 1 / 60, initialElevation: frame == 0 ? elevA : elevB, forcing: forcing, gradient: surfaces.output, session: session, into: &graph)
            }
        }

        registerEffect("FieldEffect.encode", tags: ["variant": "noiseField"]) { _ in FieldEffect.noiseField() }

        Resolution.hdOnly.forEach { resolution in
            registerMetalWorkload("FieldSimulation.liquify", tags: ["strokes": "16", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let session = ComputeEffectSession(device: surfaces.device)
                let side = Float(min(resolution.width, resolution.height))
                let strokes = (0..<16).map { index in
                    let along = Float(index + 1) / Float(16 + 1)
                    return LiquifyStroke(
                        center: SIMD2(along * Float(resolution.width), (1 - along) * Float(resolution.height)), radius: side / 9, translation: SIMD2(0.017, -0.011) * side, radialStrength: 0.25,
                        rotation: 0.2)
                }
                return WorkloadDescriptor(label: "Sim.liquify", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                    try FieldSimulation.liquify(strokes, source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, destination: surfaces.output, session: session, into: &graph)
                }
            }

            registerMetalWorkload("FieldImageEffect.signedDistance", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let maskA = try signedDistanceMaskTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let maskB = try signedDistanceMaskTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                let effect = FieldImageEffect.signedDistance()
                let session = ComputeEffectSession(device: surfaces.device)
                return WorkloadDescriptor(label: "Sim.jumpFlood", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [maskA, maskB]) { frame, graph throws(RenderingError) in
                    try effect.encode(source: frame == 0 ? maskA : maskB, destination: surfaces.output, context: .idle, budget: .full, session: session, into: &graph)
                }
            }

            registerMetalWorkload("FieldEffect.encodeStep", tags: ["variant": "reactionDiffusion", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let session = ComputeEffectSession(device: surfaces.device)
                return WorkloadDescriptor(label: "Sim.fieldStep", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations, evolves: true) { frame, graph throws(RenderingError) in
                    let stepped = try FieldEffect.reactionDiffusion().encodeStep(
                        session: session, width: resolution.width, height: resolution.height, context: EffectContext(time: Double(frame) * 0.1), budget: .full, into: &graph)
                    try FieldEffect.reactionDiffusion().encode(source: stepped, destination: surfaces.output, context: .idle, budget: .full, session: session, into: &graph)
                }
            }

            registerMetalWorkload("AlphaOutline.encode", tags: ["position": "outside", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let maskA = try signedDistanceMaskTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let maskB = try signedDistanceMaskTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                let session = ComputeEffectSession(device: surfaces.device)
                let outline = AlphaOutline(position: StrokePosition.outside)
                return WorkloadDescriptor(label: "Sim.alphaOutline", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [maskA, maskB]) { frame, graph throws(RenderingError) in
                    try outline.encode(source: frame == 0 ? maskA : maskB, destination: surfaces.output, context: .idle, budget: .full, session: session, into: &graph)
                }
            }

            registerMetalWorkload("ParticleLayers.imageMorph", tags: ["correspondence": "preparedCoverage", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let paired = try await ParticleLayers.prepareCoveredImageCorrespondence(
                    from: surfaces.naturalA, sourceRevision: 1, to: surfaces.naturalB, targetRevision: 1, extent: SIMD2(surfaces.width, surfaces.height), spacing: morphSpacing, order: .luminance,
                    on: FrameRing(device: surfaces.device, label: "MetalBench.MorphPairing"))
                return WorkloadDescriptor(label: "Sim.imageMorph", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                    try ParticleLayers.imageMorph(
                        from: surfaces.naturalA, to: surfaces.naturalB, destination: surfaces.output, spacing: morphSpacing, radius: morphSpacing / 3, progress: frame == 0 ? 0.35 : 0.65,
                        turbulence: morphSpacing / 10, into: &graph, correspondence: .preparedCoverage(paired, sourceRevision: 1, targetRevision: 1))
                }
            }

            registerMetalWorkload("PlatformImagePass.imagePyramid", tags: ["levels": "\(pyramidLevels)", "reduction": "average", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let session = ComputeEffectSession(device: surfaces.device)
                return WorkloadDescriptor(label: "Sim.imagePyramid", trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                    .texture(
                        try PlatformImagePass.imagePyramid(
                            source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, levels: pyramidLevels, session: session, into: &graph, reduction: PyramidReduction.average))
                }
            }

            registerMetalWorkload("PlatformImagePass.bounceLight", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let positions = try worldPositionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let normals = try worldNormalTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let motion = try motionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let session = ComputeEffectSession(device: surfaces.device)
                return WorkloadDescriptor(label: "Sim.bounceLight", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [positions, normals, motion], evolves: true) {
                    frame, graph throws(RenderingError) in
                    try PlatformImagePass.bounceLight(
                        lighting: frame == 0 ? surfaces.naturalA : surfaces.naturalB, position: positions, normals: normals, motion: motion, destination: surfaces.output, eye: .zero,
                        frame: UInt32(frame + 1), radiusPixels: 24, radiusWorld: 1.2, positionTolerance: 0.15, session: session, into: &graph)
                }
            }

            registerMetalWorkload("WeatherLayer.precipitation", tags: ["kind": "snow", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let positions = try worldPositionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let rays = try rayTextures(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                return WorkloadDescriptor(label: "Sim.weather", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [positions, rays.directions]) {
                    frame, graph throws(RenderingError) in
                    try WeatherLayer.precipitation(
                        WeatherLayer.Kind.snow, source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, worldPosition: positions, rayDirections: rays.directions, destination: surfaces.output,
                        camera: SIMD3(0, 0, 4), distance: 0.5...20, time: Float(frame) * 0.5 + 0.1, into: &graph, flakeSpacing: 0.6, amount: 0.75, wind: SIMD3(0.4, -1, 0), seed: 11)
                }
            }

            registerMetalWorkload("WeatherLayer.cover", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let positions = try worldPositionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let normals = try worldNormalTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let exposure = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                return WorkloadDescriptor(label: "Sim.snowCover", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [positions, normals, exposure]) {
                    frame, graph throws(RenderingError) in
                    try WeatherLayer.cover(
                        source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, worldPosition: positions, normals: normals, skyExposure: exposure, destination: surfaces.output, amount: 0.65,
                        height: 0.2, feather: 0.15, grain: 0.2, into: &graph, seed: 7)
                }
            }

            registerMetalWorkload("FieldImageEffect.radiance", tags: ["levels": "6", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let effect = FieldImageEffect.radiance(baseInterval: 4, probeSpacing: 2, maximumLevels: 6)
                let session = ComputeEffectSession(device: surfaces.device)
                return WorkloadDescriptor(label: "Sim.radiance", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                    try effect.encode(source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, destination: surfaces.output, context: .idle, budget: .full, session: session, into: &graph)
                }
            }

            registerMetalWorkload("PlatformImagePass.frameInputs", tags: ["depth": "native", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let depthA = try nativeDepthTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let depthB = try nativeDepthTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                let ids = try objectIDTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let motion = try motionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let reactive = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let current = try defaultViewportCamera(width: resolution.width, height: resolution.height, shift: 0)
                let previous = try defaultViewportCamera(width: resolution.width, height: resolution.height, shift: 0.04)
                let inverseCurrent = simd_inverse(current.clipFromWorld)
                return WorkloadDescriptor(label: "Sim.frameInputs", outputTexture: motion, trackedAllocations: [depthA, depthB, ids, motion, reactive]) { frame, graph throws(RenderingError) in
                    try PlatformImagePass.frameInputs(
                        depth: frame == 0 ? depthA : depthB, objectIDs: ids, motion: motion, reactive: reactive, inverseViewProjection: inverseCurrent, previousViewProjection: previous.clipFromWorld,
                        previousFromCurrent: Array(repeating: matrix_identity_float4x4, count: 10), reactivity: Array(repeating: Float(0.25), count: 10), into: &graph)
                }
            }

            registerMetalWorkload("CloudLayer.encode", tags: ["steps": "48", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let clouds = CloudLayer(sun: simd_normalize(SIMD3(0.4, 0.5, 0.75)), steps: 48, seed: 13)
                return WorkloadDescriptor(label: "Sim.clouds", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                    try clouds.encode(to: surfaces.output, at: Double(frame) * 0.5 + 1, into: &graph)
                }
            }
        }

        Resolution.hdOnly.forEach { resolution in
            registerMetalWorkload("CelebrationBurst.encode", tags: ["particles": "1024", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let burst = CelebrationBurst(startTime: 0, count: 1_024)
                return WorkloadDescriptor(label: "Sim.celebration", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                    try burst.encode(at: frame == 0 ? 0.35 : 0.7, destination: surfaces.output, context: .idle, budget: .full, into: &graph)
                }
            }

            registerMetalWorkload("ParticleLayers.curlRibbons", tags: ["flow": "planar", "ribbons": "2048", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let planar = try velocity2DTexture(device: surfaces.device, width: 256, height: 256, frame: 0)
                let session = ComputeEffectSession(device: surfaces.device)
                return WorkloadDescriptor(label: "Sim.ribbons", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [planar], evolves: true) {
                    frame, graph throws(RenderingError) in
                    try ParticleLayers.curlRibbons(
                        destination: surfaces.output, session: session, count: 2_048, halfWidth: .pixels(2.5), step: .authored(seconds: 1 / 60), root: SIMD4(0.2, 0.7, 1, 0.9),
                        tip: SIMD4(1, 0.4, 0.8, 0.1), flow: .planar(normalizedVelocity: planar), into: &graph, context: EffectContext(time: Double(frame) / 60), seed: 3)
                }
            }

            registerMetalWorkload("OceanSurface.encode", tags: ["grid": "256", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let sun = simd_normalize(SIMD3<Float>(0.4, 0.35, 0.85))
                let sea = OceanSurface.SeaState(wind: SIMD2(10, 4), fetch: 180_000, depth: 80, resolution: 256, seed: 5)
                let ocean = OceanSurface(sea: sea, sun: sun)
                let sky = ClearSky(sun: sun)
                let workspace = try ocean.makeWorkspace(on: surfaces.device)
                let (spectrum, skyLookup) = try await prepareOnGPU(on: surfaces.device, label: "OceanSetup") { graph throws(RenderingError) in
                    try (ocean.prepare(into: &graph), sky.prepare(into: &graph))
                }
                return WorkloadDescriptor(label: "Sim.ocean", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [workspace.waveMaps]) { frame, graph throws(RenderingError) in
                    try ocean.evolve(spectrum, in: workspace, at: Double(frame) * 0.5 + 1, into: &graph)
                    try ocean.encode(workspace, of: spectrum, to: surfaces.output, into: &graph, sky: skyLookup)
                }
            }

            registerMetalWorkload("ParticleEffect.simulation", tags: ["particles": "512", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let session = ComputeEffectSession(device: surfaces.device)
                let dynamics = ParticleEffect.Dynamics(flocking: .init(radius: 48.0 / 1_080, separation: 1.2 / (1_080 * 1_080), alignment: 0.7, cohesion: 0.5))
                let effect = ParticleEffect.simulation(preset: .ambient, particleCount: 512, dynamics: dynamics)
                return WorkloadDescriptor(label: "Sim.particles", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations, evolves: true) { frame, graph throws(RenderingError) in
                    try effect.encode(session: session, destination: surfaces.output, context: EffectContext(time: Double(frame) * 0.05 + 0.1), budget: .full, into: &graph)
                }
            }

            registerMetalWorkload("CurveTubeScene.encode", tags: ["curves": "512", "resolution": resolution.label]) { () async throws(RenderingError) in
                let renderer = try Renderer.shared
                let surfaces = try sharedSurfaces(resolution)
                var lcg = DeterministicLCG(seed: workloadSeed ^ 0x7700 ^ UInt32(512))
                let curves = (0..<512).map { _ -> CubicTube in
                    let start = SIMD4<Float>(lcg.nextSigned() * 2, lcg.nextSigned() * 1.2, -3.5 - lcg.nextUnit() * 2, 0.04)
                    let end = start + SIMD4(lcg.nextSigned() * 0.8, lcg.nextSigned() * 0.8, lcg.nextSigned() * 0.4, 0)
                    let firstHandle = simd_mix(start, end, SIMD4(repeating: 0.33)) + SIMD4(0, 0.25, 0, 0.01)
                    let secondHandle = simd_mix(start, end, SIMD4(repeating: 0.66)) + SIMD4(0, -0.25, 0, -0.01)
                    return CubicTube(start: start, startHandle: firstHandle, endHandle: secondHandle, end: end, color: SIMD4(0.3 + 0.6 * lcg.nextUnit(), 0.5, 0.8, 1))
                }
                let scene = try await CurveTubeScene.build(curves, using: renderer)
                let raysA = try rayTextures(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let raysB = try rayTextures(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                return WorkloadDescriptor(
                    label: "Sim.curveTubes", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [raysA.origins, raysA.directions, raysB.origins, raysB.directions]
                ) { frame, graph throws(RenderingError) in
                    let rays = frame == 0 ? raysA : raysB
                    try scene.encode(origins: rays.origins, directions: rays.directions, destination: surfaces.output, distances: 0.05...25, light: simd_normalize(SIMD3(0.5, 0.7, 0.5)), into: &graph)
                }
            }

            registerMetalWorkload("GroundCover.encode", tags: ["patches": "32x32", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let terrain = try scalarR16Texture(device: surfaces.device, width: 256, height: 256, frame: 0)
                let density = try scalarR16Texture(device: surfaces.device, width: 256, height: 256, frame: 1)
                let depth = try nativeDepthTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let camera = try defaultViewportCamera(width: resolution.width, height: resolution.height)
                let cover = try GroundCover(device: surfaces.device, pixelFormat: surfaces.output.pixelFormat)
                let species = [
                    GroundCover.Species(height: 0.25...0.65, halfWidth: 0.03, flexibility: 0.6, color: SIMD3(0.22, 0.52, 0.18)),
                    GroundCover.Species(height: 0.35...0.85, halfWidth: 0.025, flexibility: 0.8, color: SIMD3(0.32, 0.58, 0.22))
                ]
                return WorkloadDescriptor(label: "Sim.groundCover", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [terrain, density, depth]) {
                    frame, graph throws(RenderingError) in
                    try cover.encode(
                        terrain: terrain, density: density, destination: surfaces.output, depth: depth, species: species, patches: SIMD2(32, 32), worldBoundsXZ: SIMD4(-4, -8, 8, 8),
                        clipFromWorld: camera.clipFromWorld, camera: SIMD3(0, 1.5, 2), lodDistance: 12, wind: SIMD3(0.6, 0, 0.2), time: Float(frame) * 0.5 + 0.1, into: &graph, bladesPerPatch: 32,
                        seed: 5, gusts: .init(wavelength: 1.6, advection: SIMD2(1.2, 0.4), evolution: 0.2), terrainAlignment: 0.55)
                }
            }

            registerMetalWorkload("TrailAgents.encode", tags: ["agents": "32768", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let foodA = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let foodB = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                let session = ComputeEffectSession(device: surfaces.device)
                let trails = TrailAgents(count: 32_768, seed: 17)
                return WorkloadDescriptor(label: "Sim.trailAgents", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [foodA, foodB], evolves: true) {
                    frame, graph throws(RenderingError) in
                    try trails.encode(
                        food: frame == 0 ? foodA : foodB, destination: surfaces.output, ink: SIMD4(0.95, 0.85, 0.3, 1), frame: UInt32(frame + 1), deltaTime: 1 / 60, session: session, into: &graph)
                }
            }
        }
    }
}
