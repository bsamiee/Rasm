internal import Benchmark
internal import BenchmarkSupport
internal import CoreGraphics
internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import simd

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum SimulationSuite {
    internal static func register() {
        [(4_096, Float(16)), (32_768, Float(8))].forEach { count, cellSize in
            registerMetalWorkload("SpatialCellIndex.encode", tags: ["points": "\(count)", "cellSize": "\(Int(cellSize))"]) { () async throws(RenderingError) in
                let device = try Renderer.shared.device
                var lcgA = DeterministicLCG(seed: BenchScales.seedBase ^ 0x5100)
                var lcgB = DeterministicLCG(seed: BenchScales.seedBase ^ 0x5101)
                let ptsA = try makeBuffer((0..<count).map { _ in SIMD2<Float>(lcgA.nextUnit() * 512, lcgA.nextUnit() * 512) }, device: device)
                let ptsB = try makeBuffer((0..<count).map { _ in SIMD2<Float>(lcgB.nextUnit() * 512, lcgB.nextUnit() * 512) }, device: device)
                let output = try makeTexture(device: device, width: 64, height: 64, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite])
                let src = try naturalTexture(device: device, width: 64, height: 64, frame: 0)
                let grid = SIMD2<UInt32>(UInt32(512 / Int(cellSize)), UInt32(512 / Int(cellSize)))
                return WorkloadDescriptor(
                    label: "Sim.cellSort", pixels: count, bytesPerFrame: count * 16, resourceBytes: ptsA.allocatedSize + ptsB.allocatedSize + output.allocatedSize,
                    inspectedFunction: "cell_sort_scatter", outputTexture: output, requireDistinctFrames: false, trackedAllocations: [ptsA, ptsB, output, src]
                ) { frame, graph throws(RenderingError) in
                    _ = try SpatialCellIndex.encode(points: frame == 0 ? ptsA : ptsB, count: count, cellSize: cellSize, size: grid, into: &graph)
                    try BlurEffect.gaussian(radius: 0.1).encode(source: src, destination: output, context: .idle, budget: .full, into: &graph)
                }
            }
        }

        [20, 80].forEach { pressureIterations in
            registerMetalWorkload("FieldSimulation.fluid", tags: ["iterations": "\(pressureIterations)", "resolution": "512x512"]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: 512, height: 512)
                let forceA = try velocity2DTexture(device: surfaces.device, width: 512, height: 512, frame: 0)
                let forceB = try velocity2DTexture(device: surfaces.device, width: 512, height: 512, frame: 1)
                let session = ComputeEffectSession(device: surfaces.device)
                let fluid = FieldSimulation.Fluid(damping: 0.25, dissipation: 0.35, buoyancy: 0.1, swirl: 0.2, pressureIterations: pressureIterations)
                return WorkloadDescriptor(
                    label: "Sim.fluid", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 32, resourceBytes: surfaces.resourceBytes + forceA.allocatedSize + forceB.allocatedSize,
                    inspectedFunction: "field_fluid_pressure", outputTexture: surfaces.output, requireDistinctFrames: false, trackedAllocations: surfaces.allocations + [forceA, forceB]
                ) { frame, graph throws(RenderingError) in
                    try FieldSimulation.fluid(
                        fluid, deltaTime: 1 / 60, force: frame == 0 ? forceA : forceB, injection: frame == 0 ? surfaces.naturalA : surfaces.naturalB, destination: surfaces.output, session: session,
                        into: &graph)
                }
            }
        }

        [4, 16].forEach { strokeCount in
            registerMetalWorkload("FieldSimulation.liquify", tags: ["strokes": "\(strokeCount)", "resolution": "1920x1080"]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
                let session = ComputeEffectSession(device: surfaces.device)
                let strokes = (0..<strokeCount).map { index in
                    let t = Float(index + 1) / Float(strokeCount + 1)
                    return LiquifyStroke(center: SIMD2(t * 1_920, (1 - t) * 1_080), radius: 120, translation: SIMD2(18, -12), radialStrength: 0.25, rotation: 0.2)
                }
                return WorkloadDescriptor(
                    label: "Sim.liquify", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 16, resourceBytes: surfaces.resourceBytes, inspectedFunction: "field_liquify_render",
                    outputTexture: surfaces.output, requireDistinctFrames: false, trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in
                    try FieldSimulation.liquify(strokes, source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, destination: surfaces.output, session: session, into: &graph)
                }
            }
        }

        [4, 16].forEach { maxSubsteps in
            registerMetalWorkload("FieldSimulation.wave", tags: ["substeps": "\(maxSubsteps)", "resolution": "512x512"]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: 512, height: 512)
                let elevA = try scalarR16Texture(device: surfaces.device, width: 512, height: 512, frame: 0)
                let elevB = try scalarR16Texture(device: surfaces.device, width: 512, height: 512, frame: 1)
                let forcing = try scalarR16Texture(device: surfaces.device, width: 512, height: 512, frame: 1)
                let session = ComputeEffectSession(device: surfaces.device)
                let wave = FieldSimulation.Wave(speed: Float(maxSubsteps) * 45, damping: 0.15, gradientStrength: 1, maximumSubsteps: maxSubsteps)
                return WorkloadDescriptor(
                    label: "Sim.wave", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 16,
                    resourceBytes: surfaces.resourceBytes + elevA.allocatedSize + elevB.allocatedSize + forcing.allocatedSize, inspectedFunction: "field_wave_equation", outputTexture: surfaces.output,
                    requireDistinctFrames: false, trackedAllocations: surfaces.allocations + [elevA, elevB, forcing]
                ) { frame, graph throws(RenderingError) in
                    try FieldSimulation.wave(wave, deltaTime: 1 / 60, initialElevation: frame == 0 ? elevA : elevB, forcing: forcing, gradient: surfaces.output, session: session, into: &graph)
                }
            }
        }

        BenchScales.mediumResolutions.forEach { width, height in
            let resolution = "\(width)x\(height)"

            registerMetalWorkload("FieldImageEffect.signedDistance", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let maskA = try signedDistanceMaskTexture(device: surfaces.device, width: width, height: height, frame: 0)
                let maskB = try signedDistanceMaskTexture(device: surfaces.device, width: width, height: height, frame: 1)
                let effect = FieldImageEffect.signedDistance(alphaThreshold: 0.5)
                return WorkloadDescriptor(
                    label: "Sim.jumpFlood", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 24, resourceBytes: surfaces.resourceBytes + maskA.allocatedSize + maskB.allocatedSize,
                    inspectedFunction: "field_jump_flood", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [maskA, maskB]
                ) { frame, graph throws(RenderingError) in try effect.encode(source: frame == 0 ? maskA : maskB, destination: surfaces.output, context: .idle, budget: .full, into: &graph) }
            }

            [4, 6].forEach { levels in
                registerMetalWorkload("FieldImageEffect.radiance", tags: ["levels": "\(levels)", "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let effect = FieldImageEffect.radiance(baseInterval: 4, probeSpacing: 2, maximumLevels: levels)
                    return WorkloadDescriptor(
                        label: "Sim.radiance", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 24, resourceBytes: surfaces.resourceBytes, inspectedFunction: "field_radiance_trace",
                        outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                    ) { frame, graph throws(RenderingError) in
                        try effect.encode(source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, destination: surfaces.output, context: .idle, budget: .full, into: &graph)
                    }
                }
            }

            registerMetalWorkload("FieldEffect.plasma", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let effect = FieldEffect.plasma()
                return WorkloadDescriptor(
                    label: "Sim.plasma", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 16, resourceBytes: surfaces.resourceBytes, inspectedFunction: "field_procedural_plasma",
                    outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in
                    try effect.encode(source: surfaces.naturalA, destination: surfaces.output, context: EffectContext(time: Double(frame) * 0.6 + 0.2), budget: .full, into: &graph)
                }
            }

            registerMetalWorkload("FieldEffect.reactionDiffusion", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let session = ComputeEffectSession(device: surfaces.device)
                let effect = FieldEffect.reactionDiffusion()
                return WorkloadDescriptor(
                    label: "Sim.reactionDiffusion", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 16, resourceBytes: surfaces.resourceBytes, inspectedFunction: "field_reaction_diffusion",
                    outputTexture: surfaces.output, requireDistinctFrames: false, trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in
                    let stepped = try effect.encodeStep(session: session, width: width, height: height, context: EffectContext(time: Double(frame) * 0.1), budget: .full, into: &graph)
                    try effect.encode(source: stepped, destination: surfaces.output, context: .idle, budget: .full, into: &graph)
                }
            }
        }

        [128, 256].forEach { gridRes in
            registerMetalWorkload("OceanSurface.encode", tags: ["grid": "\(gridRes)", "resolution": "1920x1080"]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
                let sun = simd_normalize(SIMD3<Float>(0.4, 0.35, 0.85))
                let sea = OceanSurface.SeaState(wind: SIMD2(10, 4), fetch: 180_000, depth: 80, resolution: gridRes, seed: 5)
                let ocean = OceanSurface(sea: sea, sun: sun)
                let sky = ClearSky(sun: sun)
                let workspace = try ocean.makeWorkspace(on: surfaces.device)
                return WorkloadDescriptor(
                    label: "Sim.ocean", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 12, resourceBytes: surfaces.resourceBytes, inspectedFunction: "transform_ocean_columns_\(gridRes)",
                    outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in
                    let spectrum = try ocean.prepare(into: &graph)
                    let skyLookup = try sky.prepare(into: &graph)
                    try ocean.evolve(spectrum, in: workspace, at: Double(frame) * 0.5 + 1, into: &graph)
                    try ocean.encode(workspace, to: surfaces.output, into: &graph, sky: skyLookup)
                }
            }
        }

        [(512, false), (2_048, false), (512, true)].forEach { count, flocking in
            registerMetalWorkload("ParticleEffect.simulation", tags: ["particles": "\(count)", "flocking": flocking ? "on" : "off", "resolution": "1920x1080"]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
                let session = ComputeEffectSession(device: surfaces.device)
                let dynamics = flocking ? ParticleEffect.Dynamics(flocking: .init(radius: 48, separation: 1.2, alignment: 0.7, cohesion: 0.5)) : nil
                let effect = ParticleEffect.simulation(preset: .ambient, particleCount: count, dynamics: dynamics)
                return WorkloadDescriptor(
                    label: "Sim.particles", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 8, resourceBytes: surfaces.resourceBytes, inspectedFunction: "particle_step",
                    outputTexture: surfaces.output, requireDistinctFrames: false, trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in
                    try effect.encode(session: session, destination: surfaces.output, context: EffectContext(time: Double(frame) * 0.05 + 0.1), budget: .full, into: &graph)
                }
            }
        }

        [96, 1_024].forEach { count in
            registerMetalWorkload("CelebrationBurst.encode", tags: ["particles": "\(count)", "resolution": "1920x1080"]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
                let burst = CelebrationBurst(startTime: 0, count: count)
                return WorkloadDescriptor(
                    label: "Sim.celebration", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 8, resourceBytes: surfaces.resourceBytes, inspectedFunction: nil,
                    outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in try burst.encode(at: frame == 0 ? 0.35 : 0.7, destination: surfaces.output, context: .idle, budget: .full, into: &graph) }
            }
        }

        [("aligned", false), ("covered", true)].forEach { mode, covered in
            registerMetalWorkload("ParticleLayers.imageMorph", tags: ["correspondence": mode, "resolution": "512x512"]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: 512, height: 512)
                let correspondence: ParticleLayers.ImageCorrespondence = covered ? .covered(order: .luminance) : .aligned
                return WorkloadDescriptor(
                    label: "Sim.imageMorph", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 24, resourceBytes: surfaces.resourceBytes, inspectedFunction: "image_particles",
                    outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in
                    try ParticleLayers.imageMorph(
                        from: surfaces.naturalA, to: surfaces.naturalB, destination: surfaces.output, spacing: 8, pointRadius: 2.5, progress: frame == 0 ? 0.35 : 0.65, turbulence: 0.4, into: &graph,
                        correspondence: correspondence)
                }
            }
        }

        [("curl", 0), ("planar", 1), ("volume", 2)].forEach { flowKind, mode in
            registerMetalWorkload("ParticleLayers.curlRibbons", tags: ["flow": flowKind, "ribbons": "256", "resolution": "1920x1080"]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
                let vel2D = try velocity2DTexture(device: surfaces.device, width: 256, height: 256, frame: 0)
                let vel3D = try velocity3DTexture(device: surfaces.device, size: 32, frame: 0)
                let camera = try defaultViewportCamera(width: 1_920, height: 1_080)
                let session = ComputeEffectSession(device: surfaces.device)
                let flow: ParticleLayers.RibbonFlow =
                    switch mode {
                    case 1: .planar(normalizedVelocity: vel2D)
                    case 2: .volume(normalizedVelocity: vel3D, minimum: SIMD3(-2, -2, -6), maximum: SIMD3(2, 2, -1), camera: camera)
                    default: .curl(scale: 180)
                    }
                return WorkloadDescriptor(
                    label: "Sim.ribbons", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 8, resourceBytes: surfaces.resourceBytes + vel2D.allocatedSize + vel3D.allocatedSize,
                    inspectedFunction: "curl_ribbons_step", outputTexture: surfaces.output, requireDistinctFrames: false, trackedAllocations: surfaces.allocations + [vel2D, vel3D]
                ) { _, graph throws(RenderingError) in
                    try ParticleLayers.curlRibbons(
                        destination: surfaces.output, session: session, count: 256, halfWidth: .pixels(2.5), step: .authored(seconds: 1 / 60), root: SIMD4(0.2, 0.7, 1, 0.9),
                        tip: SIMD4(1, 0.4, 0.8, 0.1), flow: flow, into: &graph, length: 32, seed: 3)
                }
            }
        }

        registerMetalWorkload("CurveTubeScene.encode", tags: ["curves": "256", "resolution": "1920x1080"]) { () async throws(RenderingError) in
            let renderer = try Renderer.shared
            let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
            var lcg = DeterministicLCG(seed: BenchScales.seedBase ^ 0x7700)
            let curves = (0..<256).map { _ -> CubicTube in
                let p0 = SIMD4<Float>(lcg.nextSigned() * 2, lcg.nextSigned() * 1.2, -3.5 - lcg.nextUnit() * 2, 0.04)
                let p3 = p0 + SIMD4(lcg.nextSigned() * 0.8, lcg.nextSigned() * 0.8, lcg.nextSigned() * 0.4, 0)
                let p1 = simd_mix(p0, p3, SIMD4(repeating: 0.33)) + SIMD4(0, 0.25, 0, 0.01)
                let p2 = simd_mix(p0, p3, SIMD4(repeating: 0.66)) + SIMD4(0, -0.25, 0, -0.01)
                return CubicTube(start: p0, startHandle: p1, endHandle: p2, end: p3, color: SIMD4(0.3 + 0.6 * lcg.nextUnit(), 0.5, 0.8, 1))
            }
            let scene = try await CurveTubeScene.build(curves, using: renderer)
            let raysA = try rayTextures(device: surfaces.device, width: 1_920, height: 1_080, frame: 0)
            let raysB = try rayTextures(device: surfaces.device, width: 1_920, height: 1_080, frame: 1)
            return WorkloadDescriptor(
                label: "Sim.curveTubes", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 40, resourceBytes: surfaces.resourceBytes + raysA.origins.allocatedSize * 4,
                inspectedFunction: "curve_tubes", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [raysA.origins, raysA.directions, raysB.origins, raysB.directions]
            ) { frame, graph throws(RenderingError) in
                let rays = frame == 0 ? raysA : raysB
                try scene.encode(origins: rays.origins, directions: rays.directions, destination: surfaces.output, distances: 0.05...25, light: simd_normalize(SIMD3(0.5, 0.7, 0.5)), into: &graph)
            }
        }

        [(16, 16), (32, 32)].forEach { px, py in
            registerMetalWorkload("GroundCover.encode", tags: ["patches": "\(px)x\(py)", "resolution": "1920x1080"]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
                let terrain = try scalarR16Texture(device: surfaces.device, width: 256, height: 256, frame: 0)
                let density = try scalarR16Texture(device: surfaces.device, width: 256, height: 256, frame: 1)
                let depth = try nativeDepthTexture(device: surfaces.device, width: 1_920, height: 1_080, frame: 0)
                let camera = try defaultViewportCamera(width: 1_920, height: 1_080)
                let cover = try GroundCover(device: surfaces.device, pixelFormat: surfaces.output.pixelFormat)
                let species = [
                    GroundCover.Species(height: 0.25...0.65, halfWidth: 0.03, flexibility: 0.6, color: SIMD3(0.22, 0.52, 0.18)),
                    GroundCover.Species(height: 0.35...0.85, halfWidth: 0.025, flexibility: 0.8, color: SIMD3(0.32, 0.58, 0.22))
                ]
                return WorkloadDescriptor(
                    label: "Sim.groundCover", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 12,
                    resourceBytes: surfaces.resourceBytes + terrain.allocatedSize + density.allocatedSize + depth.allocatedSize, inspectedFunction: nil, outputTexture: surfaces.output,
                    requireDistinctFrames: false, trackedAllocations: surfaces.allocations + [terrain, density, depth]
                ) { frame, graph throws(RenderingError) in
                    try cover.encode(
                        terrain: terrain, density: density, destination: surfaces.output, depth: depth, species: species, patches: SIMD2(UInt32(px), UInt32(py)), worldBoundsXZ: SIMD4(-4, -8, 8, 8),
                        clipFromWorld: camera.clipFromWorld, camera: SIMD3(0, 1.5, 2), lodDistance: 12, wind: SIMD3(0.6, 0, 0.2), time: Float(frame) * 0.5 + 0.1, into: &graph, bladesPerPatch: 32,
                        seed: 5)
                }
            }
        }

        BenchScales.mediumResolutions.forEach { width, height in
            let resolution = "\(width)x\(height)"

            registerMetalWorkload("PlatformImagePass.imagePyramid", tags: ["levels": "5", "resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let session = ComputeEffectSession(device: surfaces.device)
                return WorkloadDescriptor(
                    label: "Sim.imagePyramid", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 16, resourceBytes: surfaces.resourceBytes, inspectedFunction: "image_pyramid",
                    outputTexture: surfaces.output, requireDistinctFrames: false, trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in
                    _ = try PlatformImagePass.imagePyramid(source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, levels: 5, session: session, into: &graph)
                    try BlurEffect.gaussian(radius: 0.1).encode(source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, destination: surfaces.output, context: .idle, budget: .full, into: &graph)
                }
            }

            [("float", false), ("native", true)].forEach { depthKind, useNative in
                registerMetalWorkload("PlatformImagePass.frameInputs", tags: ["depth": depthKind, "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let depthA =
                        useNative
                        ? try nativeDepthTexture(device: surfaces.device, width: width, height: height, frame: 0)
                        : try depthFloatTexture(device: surfaces.device, width: width, height: height, frame: 0)
                    let depthB =
                        useNative
                        ? try nativeDepthTexture(device: surfaces.device, width: width, height: height, frame: 1)
                        : try depthFloatTexture(device: surfaces.device, width: width, height: height, frame: 1)
                    let ids = try objectIDTexture(device: surfaces.device, width: width, height: height, frame: 0)
                    let motion = try motionTexture(device: surfaces.device, width: width, height: height, frame: 0)
                    let reactive = try scalarR16Texture(device: surfaces.device, width: width, height: height, frame: 0)
                    let curr = try defaultViewportCamera(width: width, height: height, shift: 0)
                    let prev = try defaultViewportCamera(width: width, height: height, shift: 0.04)
                    let invCurr = simd_inverse(curr.clipFromWorld)
                    return WorkloadDescriptor(
                        label: "Sim.frameInputs", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 18,
                        resourceBytes: surfaces.resourceBytes + depthA.allocatedSize + depthB.allocatedSize + ids.allocatedSize + motion.allocatedSize + reactive.allocatedSize,
                        inspectedFunction: useNative ? "frame_inputs_depth" : "frame_inputs", outputTexture: motion, trackedAllocations: [depthA, depthB, ids, motion, reactive]
                    ) { frame, graph throws(RenderingError) in
                        try PlatformImagePass.frameInputs(
                            depth: frame == 0 ? depthA : depthB, objectIDs: ids, motion: motion, reactive: reactive, inverseViewProjection: invCurr, previousViewProjection: prev.clipFromWorld,
                            previousFromCurrent: Array(repeating: matrix_identity_float4x4, count: 10), reactivity: Array(repeating: Float(0.25), count: 10), into: &graph)
                    }
                }
            }

            registerMetalWorkload("PlatformImagePass.bounceLight", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let pos = try worldPositionTexture(device: surfaces.device, width: width, height: height, frame: 0)
                let norm = try worldNormalTexture(device: surfaces.device, width: width, height: height, frame: 0)
                let motion = try motionTexture(device: surfaces.device, width: width, height: height, frame: 0)
                let session = ComputeEffectSession(device: surfaces.device)
                return WorkloadDescriptor(
                    label: "Sim.bounceLight", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 44,
                    resourceBytes: surfaces.resourceBytes + pos.allocatedSize + norm.allocatedSize + motion.allocatedSize, inspectedFunction: "bounce_light", outputTexture: surfaces.output,
                    requireDistinctFrames: false, trackedAllocations: surfaces.allocations + [pos, norm, motion]
                ) { frame, graph throws(RenderingError) in
                    try PlatformImagePass.bounceLight(
                        lighting: frame == 0 ? surfaces.naturalA : surfaces.naturalB, position: pos, normals: norm, motion: motion, destination: surfaces.output, frame: UInt32(frame + 1),
                        radiusPixels: 24, radiusWorld: 1.2, positionTolerance: 0.15, session: session, into: &graph)
                }
            }

            [("rain", WeatherLayer.Kind.rain), ("snow", WeatherLayer.Kind.snow)].forEach { kindTag, kind in
                registerMetalWorkload("WeatherLayer.precipitation", tags: ["kind": kindTag, "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let pos = try worldPositionTexture(device: surfaces.device, width: width, height: height, frame: 0)
                    let rays = try rayTextures(device: surfaces.device, width: width, height: height, frame: 0)
                    return WorkloadDescriptor(
                        label: "Sim.weather", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 40, resourceBytes: surfaces.resourceBytes + pos.allocatedSize + rays.directions.allocatedSize,
                        inspectedFunction: "weather_layer", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [pos, rays.directions]
                    ) { frame, graph throws(RenderingError) in
                        try WeatherLayer.precipitation(
                            kind, source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, worldPosition: pos, rayDirections: rays.directions, destination: surfaces.output, camera: SIMD3(0, 0, 4),
                            distance: 0.5...20, time: Float(frame) * 0.5 + 0.1, flakeSpacing: 0.6, amount: 0.75, into: &graph, wind: SIMD3(0.4, -1, 0), seed: 11)
                    }
                }
            }

            registerMetalWorkload("WeatherLayer.cover", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let pos = try worldPositionTexture(device: surfaces.device, width: width, height: height, frame: 0)
                let norm = try worldNormalTexture(device: surfaces.device, width: width, height: height, frame: 0)
                let skyExp = try scalarR16Texture(device: surfaces.device, width: width, height: height, frame: 0)
                return WorkloadDescriptor(
                    label: "Sim.snowCover", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 42,
                    resourceBytes: surfaces.resourceBytes + pos.allocatedSize + norm.allocatedSize + skyExp.allocatedSize, inspectedFunction: "snow_cover", outputTexture: surfaces.output,
                    trackedAllocations: surfaces.allocations + [pos, norm, skyExp]
                ) { frame, graph throws(RenderingError) in
                    try WeatherLayer.cover(
                        source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, worldPosition: pos, normals: norm, skyExposure: skyExp, destination: surfaces.output, amount: 0.65, height: 0.2,
                        feather: 0.15, grain: 0.2, into: &graph, seed: 7)
                }
            }
        }

        registerMetalWorkload("PlatformImagePass.temporalUpscale", tags: ["scale": "960x540_to_1920x1080"]) { () async throws(RenderingError) in
            let device = try Renderer.shared.device
            let colorA = try naturalTexture(device: device, width: 960, height: 540, frame: 0)
            let colorB = try naturalTexture(device: device, width: 960, height: 540, frame: 1)
            let depth = try depthFloatTexture(device: device, width: 960, height: 540, frame: 0)
            let ids = try objectIDTexture(device: device, width: 960, height: 540, frame: 0)
            let motion = try motionTexture(device: device, width: 960, height: 540, frame: 0)
            let reactive = try scalarR16Texture(device: device, width: 960, height: 540, frame: 0)
            let output = try makeTexture(device: device, width: 1_920, height: 1_080, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite, .renderTarget])
            let upscaler = TemporalUpscaler()
            let curr = try defaultViewportCamera(width: 960, height: 540)
            let prev = try defaultViewportCamera(width: 960, height: 540, shift: 0.02)
            let invCurr = simd_inverse(curr.clipFromWorld)
            return WorkloadDescriptor(
                label: "Sim.temporalUpscale", pixels: 1_920 * 1_080, bytesPerFrame: (960 * 540 * 18) + (1_920 * 1_080 * 8),
                resourceBytes: colorA.allocatedSize + colorB.allocatedSize + depth.allocatedSize + ids.allocatedSize + motion.allocatedSize + reactive.allocatedSize + output.allocatedSize,
                inspectedFunction: "frame_inputs", outputTexture: output, requireDistinctFrames: false, trackedAllocations: [colorA, colorB, depth, ids, motion, reactive, output]
            ) { frame, graph throws(RenderingError) in
                let temporalFrame = TemporalUpscaler.Frame(
                    color: frame == 0 ? colorA : colorB, depth: depth, motion: motion, into: output, at: Double(frame + 1) * (1.0 / 60.0),
                    previousTime: frame == 0 ? nil : Double(frame) * (1.0 / 60.0), jitter: ViewportCamera.jitter(sample: UInt32(frame)), reactiveMask: reactive)
                try PlatformImagePass.temporalUpscale(
                    temporalFrame, using: upscaler, objectIDs: ids, unjitteredInverseViewProjection: invCurr, previousUnjitteredViewProjection: prev.clipFromWorld,
                    previousFromCurrent: Array(repeating: matrix_identity_float4x4, count: 10), reactivity: Array(repeating: Float(0.2), count: 10), into: &graph)
            }
        }

        [4_096, 32_768].forEach { agents in
            registerMetalWorkload("TrailAgents.encode", tags: ["agents": "\(agents)", "resolution": "1920x1080"]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
                let foodA = try scalarR16Texture(device: surfaces.device, width: 1_920, height: 1_080, frame: 0)
                let foodB = try scalarR16Texture(device: surfaces.device, width: 1_920, height: 1_080, frame: 1)
                let session = ComputeEffectSession(device: surfaces.device)
                let trails = TrailAgents(count: agents, seed: 17)
                return WorkloadDescriptor(
                    label: "Sim.trailAgents", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 16, resourceBytes: surfaces.resourceBytes + foodA.allocatedSize + foodB.allocatedSize,
                    inspectedFunction: "trail_agents", outputTexture: surfaces.output, requireDistinctFrames: false, trackedAllocations: surfaces.allocations + [foodA, foodB]
                ) { frame, graph throws(RenderingError) in
                    try trails.encode(
                        food: frame == 0 ? foodA : foodB, destination: surfaces.output, ink: SIMD4(0.95, 0.85, 0.3, 1), frame: UInt32(frame + 1), deltaTime: 1 / 60, session: session, into: &graph)
                }
            }
        }
    }
}
