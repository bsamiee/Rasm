internal import Effects
internal import EffectsLayout
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import simd

// --- [CONSTANTS] -----------------------------------------------------------------------

private let morphSpacing: Float = 1.0 / 128

private let pyramidLevels = 5

private let fieldCatalog: KeyValuePairs<String, FieldEffect> = [
    "themeBackdrop": .themeBackdrop(), "starfield": .starfield(), "mist": .mist(), "noiseField": .noiseField(), "plasma": .plasma(), "plasmaBands": .plasmaBands(), "lightning": .lightning(),
    "sdfComposer": .sdfComposer(), "reactionDiffusion": .reactionDiffusion()
]

private let gridPatterns: KeyValuePairs<String, FieldEffect.GridPattern> = ["grid": .grid, "dots": .dots, "checker": .checker, "brick": .brick, "hexagon": .hexagon, "triangle": .triangle]

private let steppedFields: KeyValuePairs<String, FieldEffect> = ["plasma": .plasma(), "reactionDiffusion": .reactionDiffusion()]

private let strokePositions: KeyValuePairs<String, StrokePosition> = ["inside": .inside, "center": .center, "outside": .outside]

private let pyramidReductions: KeyValuePairs<String, PlatformImagePass.PyramidReduction> = ["average": .average, "minimum": .minimum, "maximum": .maximum]

private let weatherKinds: KeyValuePairs<String, WeatherLayer.Kind> = ["rain": .rain, "snow": .snow]

// --- [MODELS] --------------------------------------------------------------------------

private struct SpatialCellRow: Sendable {
    let points: Int
    let cellSize: Float

    static let all: [Self] = [Self(points: 4_096, cellSize: 16), Self(points: 32_768, cellSize: 8)]
}

private struct ParticleRow: Sendable {
    let particles: UInt32
    let flocking: Bool

    static let all: [Self] = [Self(particles: 512, flocking: false), Self(particles: 2_048, flocking: false), Self(particles: 512, flocking: true)]
}

private struct PatchGrid: Sendable {
    let columns: UInt32
    let rows: UInt32

    static let all: [Self] = [Self(columns: 16, rows: 16), Self(columns: 32, rows: 32)]
}

private enum DepthStorage: String, CaseIterable, Sendable {
    case float
    case native

    func makeTexture(device: any MTLDevice, resolution: Resolution, frame: UInt32) throws(RenderingError) -> any MTLTexture {
        switch self {
        case .float: try depthFloatTexture(device: device, width: resolution.width, height: resolution.height, frame: frame)
        case .native: try nativeDepthTexture(device: device, width: resolution.width, height: resolution.height, frame: frame)
        }
    }
}

private struct CloudMode: Sendable {
    let label: String
    let steps: Int
    let temporal: Bool

    static let all: [Self] = [Self(label: "single", steps: 48, temporal: false), Self(label: "temporal", steps: 32, temporal: true)]
}

private enum MorphPairing: String, CaseIterable, Sendable {
    case aligned
    case covered
    case preparedCoverage
    case authored

    func correspondence(from source: any MTLTexture, to target: any MTLTexture, spacing: Float) async throws(RenderingError) -> ParticleLayers.ImageCorrespondence {
        switch self {
        case .aligned: .aligned
        case .covered: .covered(order: .luminance)
        case .preparedCoverage:
            .preparedCoverage(
                try await ParticleLayers.prepareCoveredImageCorrespondence(
                    from: source, sourceRevision: 1, to: target, targetRevision: 1, extent: SIMD2(target.width, target.height), spacing: spacing, order: .luminance,
                    on: FrameRing(device: source.device, label: "MetalBench.MorphPairing")), sourceRevision: 1, targetRevision: 1)
        case .authored:
            .authored(
                (0..<Int((1 / spacing).rounded())).flatMap { row in
                    (0..<Int((1 / spacing).rounded())).map { column in
                        let point = SIMD2(Float(column), Float(row)) * spacing
                        return ParticleLayers.ImagePointPair(sourceUV: point, targetUV: SIMD2(1 - point.y, point.x))
                    }
                })
        }
    }
}

private enum RibbonField: String, CaseIterable, Sendable {
    case curl
    case planar
    case volume

    func flow(planar velocity: any MTLTexture, volume field: any MTLTexture, camera: ViewportCamera) -> ParticleLayers.RibbonFlow {
        switch self {
        case .curl: .curl(scale: 1 / 6)
        case .planar: .planar(normalizedVelocity: velocity)
        case .volume: .volume(normalizedVelocity: field, minimum: SIMD3(-2, -2, -6), maximum: SIMD3(2, 2, -1), camera: camera)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum SimulationSuite {
    internal static func register() {
        SpatialCellRow.all.forEach { row in
            registerMetalWorkload("SpatialCellIndex.encode", tags: ["points": "\(row.points)", "cellSize": "\(Int(row.cellSize))"]) { () async throws(RenderingError) in
                let device = try Renderer.shared.device
                var lcgA = DeterministicLCG(seed: workloadSeed ^ 0x5100)
                var lcgB = DeterministicLCG(seed: workloadSeed ^ 0x5101)
                let pointsA = try makeBuffer((0..<row.points).map { _ in SIMD2<Float>(lcgA.nextUnit() * 512, lcgA.nextUnit() * 512) }, device: device)
                let pointsB = try makeBuffer((0..<row.points).map { _ in SIMD2<Float>(lcgB.nextUnit() * 512, lcgB.nextUnit() * 512) }, device: device)
                let grid = SIMD2<UInt32>(UInt32(512 / Int(row.cellSize)), UInt32(512 / Int(row.cellSize)))
                let session = ComputeEffectSession(device: device)
                return WorkloadDescriptor(label: "Sim.cellSort", trackedAllocations: [pointsA, pointsB]) { frame, graph throws(RenderingError) in
                    .buffer(try SpatialCellIndex.encode(points: frame == 0 ? pointsA : pointsB, count: row.points, cellSize: row.cellSize, size: grid, into: &graph, session: session).offsets)
                }
            }
        }

        let fieldResolution = Resolution(width: 512, height: 512)
        [FieldSimulation.Fluid().pressureIterations, 80].forEach { pressureIterations in
            registerMetalWorkload("FieldSimulation.fluid", tags: ["iterations": "\(pressureIterations)", "resolution": fieldResolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(fieldResolution)
                let forceA = try velocity2DTexture(device: surfaces.device, width: fieldResolution.width, height: fieldResolution.height, frame: 0)
                let forceB = try velocity2DTexture(device: surfaces.device, width: fieldResolution.width, height: fieldResolution.height, frame: 1)
                let session = ComputeEffectSession(device: surfaces.device)
                let fluid = FieldSimulation.Fluid(damping: 0.25, dissipation: 0.35, buoyancy: 0.1, swirl: 0.2, pressureIterations: pressureIterations)
                return WorkloadDescriptor(label: "Sim.fluid", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [forceA, forceB], evolves: true) {
                    frame, graph throws(RenderingError) in
                    try FieldSimulation.fluid(
                        fluid, deltaTime: 1 / 60, force: frame == 0 ? forceA : forceB, injection: frame == 0 ? surfaces.naturalA : surfaces.naturalB, destination: surfaces.output, session: session,
                        into: &graph)
                }
            }
        }

        [4, 16].forEach { maxSubsteps in
            registerMetalWorkload("FieldSimulation.wave", tags: ["substeps": "\(maxSubsteps)", "resolution": fieldResolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(fieldResolution)
                let elevA = try scalarR16Texture(device: surfaces.device, width: fieldResolution.width, height: fieldResolution.height, frame: 0)
                let elevB = try scalarR16Texture(device: surfaces.device, width: fieldResolution.width, height: fieldResolution.height, frame: 1)
                let forcing = try scalarR16Texture(device: surfaces.device, width: fieldResolution.width, height: fieldResolution.height, frame: 1)
                let session = ComputeEffectSession(device: surfaces.device)
                let side = Float(min(surfaces.output.width, surfaces.output.height))
                let wave = FieldSimulation.Wave(speed: Float(maxSubsteps) * 45 / side, damping: 0.15, gradientStrength: 1, maximumSubsteps: maxSubsteps)
                return WorkloadDescriptor(label: "Sim.wave", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [elevA, elevB, forcing], evolves: true) {
                    frame, graph throws(RenderingError) in
                    try FieldSimulation.wave(wave, deltaTime: 1 / 60, initialElevation: frame == 0 ? elevA : elevB, forcing: forcing, gradient: surfaces.output, session: session, into: &graph)
                }
            }
        }

        fieldCatalog.forEach { name, field in registerEffect("FieldEffect.encode", tags: ["variant": name]) { _ in field } }

        gridPatterns.forEach { name, pattern in registerEffect("FieldEffect.encode", tags: ["variant": "patternGrid", "pattern": name]) { _ in FieldEffect.patternGrid(pattern: pattern) } }

        Resolution.sweep.forEach { resolution in
            [4, 16].forEach { strokeCount in
                registerMetalWorkload("FieldSimulation.liquify", tags: ["strokes": "\(strokeCount)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let session = ComputeEffectSession(device: surfaces.device)
                    let side = Float(min(resolution.width, resolution.height))
                    let strokes = (0..<strokeCount).map { index in
                        let along = Float(index + 1) / Float(strokeCount + 1)
                        return LiquifyStroke(
                            center: SIMD2(along * Float(resolution.width), (1 - along) * Float(resolution.height)), radius: side / 9, translation: SIMD2(0.017, -0.011) * side, radialStrength: 0.25,
                            rotation: 0.2)
                    }
                    return WorkloadDescriptor(label: "Sim.liquify", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                        try FieldSimulation.liquify(strokes, source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, destination: surfaces.output, session: session, into: &graph)
                    }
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

            steppedFields.forEach { name, field in
                registerMetalWorkload("FieldEffect.encodeStep", tags: ["variant": name, "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let session = ComputeEffectSession(device: surfaces.device)
                    return WorkloadDescriptor(label: "Sim.fieldStep", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations, evolves: true) { frame, graph throws(RenderingError) in
                        let stepped = try field.encodeStep(
                            session: session, width: resolution.width, height: resolution.height, context: EffectContext(time: Double(frame) * 0.1), budget: .full, into: &graph)
                        try field.encode(source: stepped, destination: surfaces.output, context: .idle, budget: .full, session: session, into: &graph)
                    }
                }
            }

            strokePositions.forEach { name, position in
                registerMetalWorkload("AlphaOutline.encode", tags: ["position": name, "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let maskA = try signedDistanceMaskTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                    let maskB = try signedDistanceMaskTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                    let session = ComputeEffectSession(device: surfaces.device)
                    let outline = AlphaOutline(position: position)
                    return WorkloadDescriptor(label: "Sim.alphaOutline", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [maskA, maskB]) {
                        frame, graph throws(RenderingError) in
                        try outline.encode(source: frame == 0 ? maskA : maskB, destination: surfaces.output, context: .idle, budget: .full, session: session, into: &graph)
                    }
                }
            }

            MorphPairing.allCases.forEach { pairing in
                registerMetalWorkload("ParticleLayers.imageMorph", tags: ["correspondence": pairing.rawValue, "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let correspondence = try await pairing.correspondence(from: surfaces.naturalA, to: surfaces.naturalB, spacing: morphSpacing)
                    return WorkloadDescriptor(label: "Sim.imageMorph", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                        try ParticleLayers.imageMorph(
                            from: surfaces.naturalA, to: surfaces.naturalB, destination: surfaces.output, spacing: morphSpacing, radius: morphSpacing / 3, progress: frame == 0 ? 0.35 : 0.65,
                            turbulence: morphSpacing / 10, into: &graph, correspondence: correspondence)
                    }
                }
            }

            pyramidReductions.forEach { name, reduction in
                registerMetalWorkload("PlatformImagePass.imagePyramid", tags: ["levels": "\(pyramidLevels)", "reduction": name, "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let session = ComputeEffectSession(device: surfaces.device)
                    return WorkloadDescriptor(label: "Sim.imagePyramid", trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                        .texture(
                            try PlatformImagePass.imagePyramid(source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, levels: pyramidLevels, session: session, into: &graph, reduction: reduction))
                    }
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
                        lighting: frame == 0 ? surfaces.naturalA : surfaces.naturalB, position: positions, normals: normals, motion: motion, destination: surfaces.output, frame: UInt32(frame + 1),
                        radiusPixels: 24, radiusWorld: 1.2, positionTolerance: 0.15, session: session, into: &graph)
                }
            }

            weatherKinds.forEach { name, kind in
                registerMetalWorkload("WeatherLayer.precipitation", tags: ["kind": name, "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let positions = try worldPositionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                    let rays = try rayTextures(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                    return WorkloadDescriptor(label: "Sim.weather", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [positions, rays.directions]) {
                        frame, graph throws(RenderingError) in
                        try WeatherLayer.precipitation(
                            kind, source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, worldPosition: positions, rayDirections: rays.directions, destination: surfaces.output,
                            camera: SIMD3(0, 0, 4), distance: 0.5...20, time: Float(frame) * 0.5 + 0.1, into: &graph, flakeSpacing: 0.6, amount: 0.75, wind: SIMD3(0.4, -1, 0), seed: 11)
                    }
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

            [4, 6].forEach { levels in
                registerMetalWorkload("FieldImageEffect.radiance", tags: ["levels": "\(levels)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let effect = FieldImageEffect.radiance(baseInterval: 4, probeSpacing: 2, maximumLevels: levels)
                    let session = ComputeEffectSession(device: surfaces.device)
                    return WorkloadDescriptor(label: "Sim.radiance", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                        try effect.encode(source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, destination: surfaces.output, context: .idle, budget: .full, session: session, into: &graph)
                    }
                }
            }

            DepthStorage.allCases.forEach { storage in
                registerMetalWorkload("PlatformImagePass.frameInputs", tags: ["depth": storage.rawValue, "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let depthA = try storage.makeTexture(device: surfaces.device, resolution: resolution, frame: 0)
                    let depthB = try storage.makeTexture(device: surfaces.device, resolution: resolution, frame: 1)
                    let ids = try objectIDTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                    let motion = try motionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                    let reactive = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                    let current = try defaultViewportCamera(width: resolution.width, height: resolution.height, shift: 0)
                    let previous = try defaultViewportCamera(width: resolution.width, height: resolution.height, shift: 0.04)
                    let inverseCurrent = simd_inverse(current.clipFromWorld)
                    return WorkloadDescriptor(label: "Sim.frameInputs", outputTexture: motion, trackedAllocations: [depthA, depthB, ids, motion, reactive]) { frame, graph throws(RenderingError) in
                        try PlatformImagePass.frameInputs(
                            depth: frame == 0 ? depthA : depthB, objectIDs: ids, motion: motion, reactive: reactive, inverseViewProjection: inverseCurrent,
                            previousViewProjection: previous.clipFromWorld, previousFromCurrent: Array(repeating: matrix_identity_float4x4, count: 10),
                            reactivity: Array(repeating: Float(0.25), count: 10), into: &graph)
                    }
                }
            }

            CloudMode.all.forEach { mode in
                registerMetalWorkload("CloudLayer.encode", tags: ["mode": mode.label, "steps": "\(mode.steps)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let clouds = CloudLayer(sun: simd_normalize(SIMD3(0.4, 0.5, 0.75)), steps: mode.steps, seed: 13)
                    return WorkloadDescriptor(label: "Sim.clouds", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                        try clouds.encode(to: surfaces.output, at: Double(frame) * 0.5 + 1, into: &graph, history: mode.temporal ? surfaces.naturalA : nil)
                    }
                }
            }
        }

        Resolution.hdOnly.forEach { resolution in
            [96, 1_024].forEach { count in
                registerMetalWorkload("CelebrationBurst.encode", tags: ["particles": "\(count)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let burst = CelebrationBurst(startTime: 0, count: count)
                    return WorkloadDescriptor(label: "Sim.celebration", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                        try burst.encode(at: frame == 0 ? 0.35 : 0.7, destination: surfaces.output, context: .idle, budget: .full, into: &graph)
                    }
                }
            }

            RibbonField.allCases.forEach { field in
                [256, 2_048].forEach { count in
                    registerMetalWorkload("ParticleLayers.curlRibbons", tags: ["flow": field.rawValue, "ribbons": "\(count)", "resolution": resolution.label]) { () async throws(RenderingError) in
                        let surfaces = try sharedSurfaces(resolution)
                        let planar = try velocity2DTexture(device: surfaces.device, width: 256, height: 256, frame: 0)
                        let volume = try velocity3DTexture(device: surfaces.device, size: 32, frame: 0)
                        let flow = try field.flow(planar: planar, volume: volume, camera: defaultViewportCamera(width: resolution.width, height: resolution.height))
                        let session = ComputeEffectSession(device: surfaces.device)
                        return WorkloadDescriptor(label: "Sim.ribbons", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [planar, volume], evolves: true) {
                            frame, graph throws(RenderingError) in
                            try ParticleLayers.curlRibbons(
                                destination: surfaces.output, session: session, count: count, halfWidth: .pixels(2.5), step: .authored(seconds: 1 / 60), root: SIMD4(0.2, 0.7, 1, 0.9),
                                tip: SIMD4(1, 0.4, 0.8, 0.1), flow: flow, into: &graph, context: EffectContext(time: Double(frame) / 60), seed: 3)
                        }
                    }
                }
            }

            [128, 256].forEach { gridRes in
                registerMetalWorkload("OceanSurface.encode", tags: ["grid": "\(gridRes)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let sun = simd_normalize(SIMD3<Float>(0.4, 0.35, 0.85))
                    let sea = OceanSurface.SeaState(wind: SIMD2(10, 4), fetch: 180_000, depth: 80, resolution: gridRes, seed: 5)
                    let ocean = OceanSurface(sea: sea, sun: sun)
                    let sky = ClearSky(sun: sun)
                    let workspace = try ocean.makeWorkspace(on: surfaces.device)
                    let (spectrum, skyLookup) = try await prepareOnGPU(on: surfaces.device, label: "OceanSetup") { graph throws(RenderingError) in
                        try (ocean.prepare(into: &graph), sky.prepare(into: &graph))
                    }
                    return WorkloadDescriptor(label: "Sim.ocean", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [workspace.waveMaps]) {
                        frame, graph throws(RenderingError) in
                        try ocean.evolve(spectrum, in: workspace, at: Double(frame) * 0.5 + 1, into: &graph)
                        try ocean.encode(workspace, to: surfaces.output, into: &graph, sky: skyLookup)
                    }
                }
            }

            ParticleRow.all.forEach { row in
                registerMetalWorkload("ParticleEffect.simulation", tags: ["particles": "\(row.particles)", "flocking": row.flocking ? "on" : "off", "resolution": resolution.label]) {
                    () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let session = ComputeEffectSession(device: surfaces.device)
                    let dynamics = row.flocking ? ParticleEffect.Dynamics(flocking: .init(radius: 48.0 / 1_080, separation: 1.2 / (1_080 * 1_080), alignment: 0.7, cohesion: 0.5)) : nil
                    let effect = ParticleEffect.simulation(preset: .ambient, particleCount: row.particles, dynamics: dynamics)
                    return WorkloadDescriptor(label: "Sim.particles", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations, evolves: true) { frame, graph throws(RenderingError) in
                        try effect.encode(session: session, destination: surfaces.output, context: EffectContext(time: Double(frame) * 0.05 + 0.1), budget: .full, into: &graph)
                    }
                }
            }

            [64, 512].forEach { curveCount in
                registerMetalWorkload("CurveTubeScene.encode", tags: ["curves": "\(curveCount)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let renderer = try Renderer.shared
                    let surfaces = try sharedSurfaces(resolution)
                    var lcg = DeterministicLCG(seed: workloadSeed ^ 0x7700 ^ UInt32(curveCount))
                    let curves = (0..<curveCount).map { _ -> CubicTube in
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
                        try scene.encode(
                            origins: rays.origins, directions: rays.directions, destination: surfaces.output, distances: 0.05...25, light: simd_normalize(SIMD3(0.5, 0.7, 0.5)), into: &graph)
                    }
                }
            }

            PatchGrid.all.forEach { grid in
                registerMetalWorkload("GroundCover.encode", tags: ["patches": "\(grid.columns)x\(grid.rows)", "resolution": resolution.label]) { () async throws(RenderingError) in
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
                            terrain: terrain, density: density, destination: surfaces.output, depth: depth, species: species, patches: SIMD2(grid.columns, grid.rows),
                            worldBoundsXZ: SIMD4(-4, -8, 8, 8), clipFromWorld: camera.clipFromWorld, camera: SIMD3(0, 1.5, 2), lodDistance: 12, wind: SIMD3(0.6, 0, 0.2),
                            time: Float(frame) * 0.5 + 0.1, into: &graph, bladesPerPatch: 32, seed: 5,
                            gusts: .init(wavelength: 1.6, advection: SIMD2(1.2, 0.4), evolution: 0.2), terrainAlignment: 0.55)
                    }
                }
            }

            [4_096, 32_768].forEach { agents in
                registerMetalWorkload("TrailAgents.encode", tags: ["agents": "\(agents)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let foodA = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                    let foodB = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                    let session = ComputeEffectSession(device: surfaces.device)
                    let trails = TrailAgents(count: agents, seed: 17)
                    return WorkloadDescriptor(label: "Sim.trailAgents", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [foodA, foodB], evolves: true) {
                        frame, graph throws(RenderingError) in
                        try trails.encode(
                            food: frame == 0 ? foodA : foodB, destination: surfaces.output, ink: SIMD4(0.95, 0.85, 0.3, 1), frame: UInt32(frame + 1), deltaTime: 1 / 60, session: session, into: &graph)
                    }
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
            let current = try defaultViewportCamera(width: 960, height: 540)
            let previous = try defaultViewportCamera(width: 960, height: 540, shift: 0.02)
            let inverseCurrent = simd_inverse(current.clipFromWorld)
            return WorkloadDescriptor(label: "Sim.temporalUpscale", outputTexture: output, trackedAllocations: [colorA, colorB, depth, ids, motion, reactive, output], evolves: true) {
                frame, graph throws(RenderingError) in
                let temporalFrame = TemporalUpscaler.Frame(
                    color: frame == 0 ? colorA : colorB, depth: depth, motion: motion, into: output, at: Double(frame + 1) * (1.0 / 60.0),
                    previousTime: frame == 0 ? nil : Double(frame) * (1.0 / 60.0), jitter: ViewportCamera.jitter(sample: UInt32(frame)), reactiveMask: reactive)
                try PlatformImagePass.temporalUpscale(
                    temporalFrame, using: upscaler, objectIDs: ids, unjitteredInverseViewProjection: inverseCurrent, previousUnjitteredViewProjection: previous.clipFromWorld,
                    previousFromCurrent: Array(repeating: matrix_identity_float4x4, count: 10), reactivity: Array(repeating: Float(0.2), count: 10), into: &graph)
            }
        }
    }
}
