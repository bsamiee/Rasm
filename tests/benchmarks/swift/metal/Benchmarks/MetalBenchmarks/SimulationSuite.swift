internal import Effects
internal import EffectsLayout
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import ReconstructionLayout
internal import Rendering
internal import ShadingLayout
internal import Synchronization
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let spatialGrids: [(points: Int, cellSize: Float)] = [(4_096, 16), (32_768, 8)]

extension Atomic<Int> { fileprivate func nextFrame() -> EffectContext { EffectContext(time: Double(wrappingAdd(1, ordering: .relaxed).oldValue) / 60) } }

private let particleCounts: [(particles: UInt32, flocking: Bool)] = [(512, false), (2_048, false), (512, true)]

private enum DepthStorage: String, CaseIterable, Sendable {
    case float
    case native

    func makeTexture(device: any MTLDevice, resolution: Resolution, camera: Camera, frame: UInt32) async throws(RenderingError) -> any MTLTexture {
        switch self {
        case .float: try depthFloatTexture(device: device, width: resolution.width, height: resolution.height, frame: frame)
        case .native: try await camera.depth(of: worldPositionTexture(device: device, width: resolution.width, height: resolution.height, frame: frame))
        }
    }
}

private let cloudModes: [(label: String, steps: Int, history: CloudLayer.History?)] = [("single", 48, nil), ("temporal", 32, .init())]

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

    func prepare(for output: any MTLTexture) throws(RenderingError) -> (flow: ParticleLayers.RibbonFlow, inputs: [any MTLAllocation]) {
        switch self {
        case .curl: return (.curl(scale: 1 / 6), [])
        case .planar:
            let velocity = try velocity2DTexture(device: output.device, width: 256, height: 256, frame: 0)
            return (.planar(normalizedVelocity: velocity), [velocity])
        case .volume:
            let velocity = try velocity3DTexture(device: output.device, size: 32, frame: 0)
            let camera = try defaultViewportCamera(width: output.width, height: output.height)
            return (.volume(normalizedVelocity: velocity, minimum: SIMD3(-2, -2, -6), maximum: SIMD3(2, 2, -1), camera: camera), [velocity])
        }
    }
}

private let morphSpacing: Float = 1.0 / 128

private let pyramidLevels = 5

private let fieldCatalog: KeyValuePairs<String, any ComputeEffect> = [
    "themeBackdrop": ThemeBackdrop(), "starfield": Starfield(), "mist": Mist(), "noiseField": NoiseField(), "plasma": Plasma(), "plasmaBands": PlasmaBands(), "lightning": Lightning(),
    "shapeComposer": ShapeComposer(), "reactionDiffusion": ReactionDiffusion()
]

private let gridPatterns: KeyValuePairs<String, PatternGrid.Pattern> = ["grid": .grid, "dots": .dots, "checker": .checker, "brick": .brick, "hexagon": .hexagon, "triangle": .triangle]

private let strokePositions: KeyValuePairs<String, shader_stroke_position> = ["inside": .inside, "center": .center, "outside": .outside]

private let pyramidReductions: KeyValuePairs<String, PyramidReduction> = ["average": .average, "minimum": .minimum, "maximum": .maximum]

private let weatherKinds: KeyValuePairs<String, WeatherLayer.Kind> = ["rain": .rain, "snow": .snow]

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum SimulationSuite {
    internal static func register() {
        let resolution = Resolution.fullHD
        spatialGrids.forEach { row in
            registerMetalWorkload("SpatialCellIndex.encode", tags: ["points": "\(row.points)", "cellSize": "\(Int(row.cellSize))"]) { () async throws(RenderingError) in
                let device = try Renderer.shared.device
                let points = try (0x5100...0x5101).map { salt throws(RenderingError) in
                    var random = DeterministicLCG(seed: workloadSeed ^ UInt32(salt))
                    return try makeBuffer((0..<row.points).map { _ in SIMD2<Float>(random.nextUnit() * 512, random.nextUnit() * 512) }, device: device)
                }
                let grid = SIMD2(repeating: UInt32(512 / Int(row.cellSize)))
                let session = ComputeEffectSession(device: device)
                return WorkloadDescriptor(label: "Sim.cellSort", trackedAllocations: points) { frame, graph throws(RenderingError) in
                    .buffer(try SpatialCellIndex.encode(points: points[frame], count: row.points, cellSize: row.cellSize, size: grid, into: &graph, session: session).offsets)
                }
            }
        }

        let fieldResolution = Resolution(width: 512, height: 512)
        [FieldSimulation.Fluid().pressureIterations, 80].forEach { pressureIterations in
            registerMetalWorkload("FieldSimulation.fluid", tags: ["iterations": "\(pressureIterations)", "resolution": fieldResolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(fieldResolution)
                let forces = try fieldResolution.textures(on: surfaces.device, velocity2DTexture)
                let session = ComputeEffectSession(device: surfaces.device)
                let fluid = FieldSimulation.Fluid(damping: 0.25, dissipation: 0.35, buoyancy: 0.1, swirl: 0.2, pressureIterations: pressureIterations)
                return WorkloadDescriptor(label: "Sim.fluid", outputTexture: surfaces.output, inputs: surfaces.natural + forces, evolves: true) { frame, graph throws(RenderingError) in
                    try FieldSimulation.fluid(fluid, deltaTime: 1 / 60, force: forces[frame], injection: surfaces.natural[frame], destination: surfaces.output, session: session, into: &graph)
                }
            }
        }

        [160, 640].forEach { pixelsPerSecond in
            registerMetalWorkload("FieldSimulation.wave", tags: ["pixelsPerSecond": "\(pixelsPerSecond)", "resolution": fieldResolution.label]) { () async throws(RenderingError) in
                let output = try fieldResolution.output()
                let elevations = try fieldResolution.textures(on: output.device, scalarR16Texture)
                let session = ComputeEffectSession(device: output.device)
                let side = Float(min(output.width, output.height))
                let wave = FieldSimulation.Wave(speed: Float(pixelsPerSecond) / side, damping: 0.15)
                return WorkloadDescriptor(label: "Sim.wave", outputTexture: output, inputs: elevations, evolves: true) { frame, graph throws(RenderingError) in
                    try FieldSimulation.wave(wave, deltaTime: 1 / 60, initialElevation: elevations[frame], forcing: elevations[1], gradient: output, session: session, into: &graph)
                }
            }
        }

        fieldCatalog.forEach { name, field in registerEffect("FieldEffect.encode", tags: ["variant": name]) { _ in field } }

        gridPatterns.forEach { name, pattern in registerEffect("FieldEffect.encode", tags: ["variant": "patternGrid", "pattern": name]) { _ in PatternGrid(pattern: pattern) } }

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
                return WorkloadDescriptor(label: "Sim.liquify", outputTexture: surfaces.output, inputs: surfaces.natural) { frame, graph throws(RenderingError) in
                    try FieldSimulation.liquify(strokes, source: surfaces.natural[frame], destination: surfaces.output, session: session, into: &graph)
                }
            }
        }

        registerMetalWorkload("FieldImageEffect.signedDistance", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
            let output = try resolution.output()
            let masks = try resolution.textures(on: output.device, DistancePicture.signed.mask)
            let effect = FieldImageEffect.signedDistance()
            let session = ComputeEffectSession(device: output.device)
            return WorkloadDescriptor(label: "Sim.signedDistance", outputTexture: output, inputs: masks) { frame, graph throws(RenderingError) in
                try effect.encode(EffectTextures(source: masks[frame], destination: output, session: session), in: EffectFrame(covering: output), into: &graph)
            }
        }

        registerMetalWorkload("ReactionDiffusion.encode", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
            let output = try resolution.output()
            let session = ComputeEffectSession(device: output.device)
            let pictures = try resolution.sources(on: output.device)
            let pattern = ReactionDiffusion(cells: min(resolution.width, resolution.height))
            let frames = Atomic(0)
            return WorkloadDescriptor(label: "Sim.reactionDiffusion", outputTexture: output, inputs: pictures, evolves: true) { frame, graph throws(RenderingError) in
                try pattern.encode(
                    EffectTextures(source: pictures[frame], destination: output, session: session), in: EffectFrame(covering: output, context: frames.nextFrame()), into: &graph)
            }
        }

        strokePositions.forEach { name, position in
            registerMetalWorkload("AlphaOutline.encode", tags: ["position": name, "resolution": resolution.label]) { () async throws(RenderingError) in
                let output = try resolution.output()
                let masks = try resolution.textures(on: output.device, DistancePicture.signed.mask)
                let session = ComputeEffectSession(device: output.device)
                let outline = AlphaOutline(position: position)
                return WorkloadDescriptor(label: "Sim.alphaOutline", outputTexture: output, inputs: masks) { frame, graph throws(RenderingError) in
                    try outline.encode(EffectTextures(source: masks[frame], destination: output, session: session), in: EffectFrame(covering: output), into: &graph)
                }
            }
        }

        MorphPairing.allCases.forEach { pairing in
            registerMetalWorkload("ParticleLayers.imageMorph", tags: ["correspondence": pairing.rawValue, "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let correspondence = try await pairing.correspondence(from: surfaces.natural[0], to: surfaces.natural[1], spacing: morphSpacing)
                return WorkloadDescriptor(label: "Sim.imageMorph", outputTexture: surfaces.output, inputs: surfaces.natural) { frame, graph throws(RenderingError) in
                    try ParticleLayers.imageMorph(
                        from: surfaces.natural[0], to: surfaces.natural[1], destination: surfaces.output, spacing: morphSpacing, radius: morphSpacing / 3, progress: frame == 0 ? 0.35 : 0.65,
                        turbulence: morphSpacing / 10, into: &graph, correspondence: correspondence)
                }
            }
        }

        pyramidReductions.forEach { name, reduction in
            registerMetalWorkload("PlatformImagePass.imagePyramid", tags: ["levels": "\(pyramidLevels)", "reduction": name, "resolution": resolution.label]) { () async throws(RenderingError) in
                let device = try Renderer.shared.device
                let sources = try resolution.sources(on: device)
                let session = ComputeEffectSession(device: device)
                return WorkloadDescriptor(label: "Sim.imagePyramid", trackedAllocations: sources) { frame, graph throws(RenderingError) in
                    .texture(try PlatformImagePass.imagePyramid(source: sources[frame], levels: pyramidLevels, session: session, into: &graph, reduction: reduction))
                }
            }
        }

        registerMetalWorkload("PlatformImagePass.bounceLight", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let positions = try worldPositionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
            let normals = try worldNormalTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
            let motion = try motionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
            let session = ComputeEffectSession(device: surfaces.device)
            return WorkloadDescriptor(label: "Sim.bounceLight", outputTexture: surfaces.output, inputs: surfaces.natural + [positions, normals, motion], evolves: true) {
                frame, graph throws(RenderingError) in
                try PlatformImagePass.bounceLight(
                    lighting: surfaces.natural[frame], position: positions, normals: normals, motion: motion, destination: surfaces.output, eye: .zero, previousEye: .zero, frame: UInt32(frame + 1),
                    radiusPixels: 24, radiusWorld: 1.2, positionTolerance: 0.15, session: session, into: &graph)
            }
        }

        weatherKinds.forEach { name, kind in
            registerMetalWorkload("WeatherLayer.precipitation", tags: ["kind": name, "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let positions = try worldPositionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let directions = try rayDirections(device: surfaces.device, width: resolution.width, height: resolution.height)
                return WorkloadDescriptor(label: "Sim.weather", outputTexture: surfaces.output, inputs: surfaces.natural + [positions, directions]) { frame, graph throws(RenderingError) in
                    try WeatherLayer.precipitation(
                        kind, source: surfaces.natural[frame], worldPosition: positions, rayDirections: directions, destination: surfaces.output, camera: SIMD3(0, 0, 4), distance: 0.5...20,
                        time: Double(frame) * 0.5 + 0.1, into: &graph, flakeSpacing: 0.6, amount: 0.75, wind: SIMD3(0.4, -1, 0), seed: 11)
                }
            }
        }

        registerMetalWorkload("WeatherLayer.cover", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let positions = try worldPositionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
            let normals = try worldNormalTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
            let exposure = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
            return WorkloadDescriptor(label: "Sim.snowCover", outputTexture: surfaces.output, inputs: surfaces.natural + [positions, normals, exposure]) { frame, graph throws(RenderingError) in
                try WeatherLayer.cover(
                    source: surfaces.natural[frame], worldPosition: positions, normals: normals, skyExposure: exposure, destination: surfaces.output, amount: 0.65, height: 0.2, feather: 0.15,
                    grain: 0.2, into: &graph, seed: 7)
            }
        }

        [4, 6].forEach { levels in
            registerMetalWorkload("FieldImageEffect.radiance", tags: ["levels": "\(levels)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let effect = FieldImageEffect.radiance(baseInterval: 4, probeSpacing: 2, maximumLevels: levels)
                let session = ComputeEffectSession(device: surfaces.device)
                return WorkloadDescriptor(label: "Sim.radiance", outputTexture: surfaces.output, inputs: surfaces.natural) { frame, graph throws(RenderingError) in
                    try effect.encode(EffectTextures(source: surfaces.natural[frame], destination: surfaces.output, session: session), in: EffectFrame(covering: surfaces.output), into: &graph)
                }
            }
        }

        DepthStorage.allCases.forEach { storage in
            registerMetalWorkload("PlatformImagePass.frameInputs", tags: ["depth": storage.rawValue, "resolution": resolution.label]) { () async throws(RenderingError) in
                let device = try Renderer.shared.device
                let current = try defaultViewportCamera(width: resolution.width, height: resolution.height)
                let depths = try await [
                    storage.makeTexture(device: device, resolution: resolution, camera: current, frame: 0), storage.makeTexture(device: device, resolution: resolution, camera: current, frame: 1)
                ]
                let ids = try objectIDTexture(device: device, width: resolution.width, height: resolution.height, frame: 0)
                let motion = try makeTexture(device: device, width: resolution.width, height: resolution.height, pixelFormat: .rg16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
                let reactive = try makeTexture(device: device, width: resolution.width, height: resolution.height, pixelFormat: .r16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private)
                let previous = try defaultViewportCamera(width: resolution.width, height: resolution.height, shift: 0.04)
                return WorkloadDescriptor(label: "Sim.frameInputs", outputTexture: motion, inputs: depths + [ids, reactive]) { frame, graph throws(RenderingError) in
                    try PlatformImagePass.frameInputs(
                        depth: depths[frame], objectIDs: ids, motion: motion, reactive: reactive, camera: current, previous: previous,
                        objects: (UInt32(0)..<10).map { number in Object_motion(number..<number + 1, previousFromCurrent: matrix_identity_float4x4, reactivity: 0.25) }, into: &graph)
                }
            }
        }

        cloudModes.forEach { mode in
            registerMetalWorkload("CloudLayer.encode", tags: ["mode": mode.label, "steps": "\(mode.steps)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let output = try resolution.output()
                let clouds = CloudLayer(sun: simd_normalize(SIMD3(0.4, 0.5, 0.75)), steps: mode.steps, seed: 13)
                let session = ComputeEffectSession(device: output.device)
                return WorkloadDescriptor(label: "Sim.clouds", outputTexture: output) { frame, graph throws(RenderingError) in
                    let time = Double(frame) * 0.5 + 1
                    let history = try mode.history.map { initial throws(RenderingError) in
                        let previous = try clouds.encodeQuarterSize(width: output.width, height: output.height, at: time - 1.0 / 60, session: session, into: &graph, history: initial)
                        return CloudLayer.History(previous: previous.temporal)
                    }
                    try clouds.encode(to: output, at: time, session: session, into: &graph, history: history)
                }
            }
        }

        [96, 1_024].forEach { count in
            registerMetalWorkload("CelebrationBurst.encode", tags: ["particles": "\(count)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let output = try resolution.output()
                let burst = CelebrationBurst(startTime: 0, count: count)
                return WorkloadDescriptor(label: "Sim.celebration", outputTexture: output) { frame, graph throws(RenderingError) in
                    try burst.encode(at: frame == 0 ? 0.35 : 0.7, destination: output, context: .idle, budget: .full, into: &graph)
                }
            }
        }

        RibbonField.allCases.forEach { field in
            [256, 2_048].forEach { count in
                registerMetalWorkload("ParticleLayers.curlRibbons", tags: ["flow": field.rawValue, "ribbons": "\(count)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let output = try resolution.output()
                    let (flow, inputs) = try field.prepare(for: output)
                    let session = ComputeEffectSession(device: output.device)
                    let frames = Atomic(0)
                    return WorkloadDescriptor(label: "Sim.ribbons", outputTexture: output, inputs: inputs, evolves: true) { _, graph throws(RenderingError) in
                        try ParticleLayers.curlRibbons(
                            destination: output, session: session, count: count, halfWidth: .pixels(2.5), root: SIMD4(0.2, 0.7, 1, 0.9), tip: SIMD4(1, 0.4, 0.8, 0.1), flow: flow,
                            in: EffectFrame(covering: output, context: frames.nextFrame()), into: &graph, seed: 3)
                    }
                }
            }
        }

        [128, 256].forEach { gridRes in
            registerMetalWorkload("OceanSurface.encode", tags: ["grid": "\(gridRes)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let output = try resolution.output()
                let sun = simd_normalize(SIMD3<Float>(0.4, 0.35, 0.85))
                let sea = OceanSurface.SeaState(wind: SIMD2(10, 4), fetch: 180_000, depth: 80, resolution: gridRes, seed: 5)
                let ocean = OceanSurface(sea: sea, sun: sun)
                let sky = ClearSky(sun: sun)
                let session = ComputeEffectSession(device: output.device)
                return WorkloadDescriptor(label: "Sim.ocean", outputTexture: output, evolves: true) { frame, graph throws(RenderingError) in
                    try ocean.encode(to: output, at: Double(frame) * 0.5 + 1, session: session, into: &graph, sky: sky)
                }
            }
        }

        particleCounts.forEach { row in
            registerMetalWorkload("ParticleSystem.encode", tags: ["particles": "\(row.particles)", "flocking": row.flocking ? "on" : "off", "resolution": resolution.label]) {
                () async throws(RenderingError) in
                let output = try resolution.output()
                let session = ComputeEffectSession(device: output.device)
                let pixel: Float = 1 / Float(resolution.height)
                let flock = ParticleSystem.Flocking(radius: 48 * pixel, separation: 1.2 * pixel * pixel, alignment: 0.7, cohesion: 0.5)
                let others = Double(row.particles - 1)
                let effect = ParticleSystem.ambient.with { system in
                    system.emission = .flow(rate: others / Double(system.flight.lifetime.upperBound))
                    system.flocking = row.flocking ? flock : nil
                }
                return WorkloadDescriptor(label: "Sim.particles", outputTexture: output, evolves: true) { frame, graph throws(RenderingError) in
                    try effect.encode(EffectTextures(destination: output, session: session), in: EffectFrame(covering: output, context: EffectContext(time: Double(frame) * 0.05 + 0.1)), into: &graph)
                }
            }
        }

        [64, 512].forEach { curveCount in
            registerMetalWorkload("CurveTubeScene.encode", tags: ["curves": "\(curveCount)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let renderer = try Renderer.shared
                let output = try resolution.output()
                var lcg = DeterministicLCG(seed: workloadSeed ^ 0x7700 ^ UInt32(curveCount))
                let curves = (0..<curveCount).map { _ -> CubicTube in
                    let start = SIMD4<Float>(lcg.nextSigned() * 2, lcg.nextSigned() * 1.2, -3.5 - lcg.nextUnit() * 2, 0.04)
                    let end = start + SIMD4(lcg.nextSigned() * 0.8, lcg.nextSigned() * 0.8, lcg.nextSigned() * 0.4, 0)
                    let firstHandle = simd_mix(start, end, SIMD4(repeating: 0.33)) + SIMD4(0, 0.25, 0, 0.01)
                    let secondHandle = simd_mix(start, end, SIMD4(repeating: 0.66)) + SIMD4(0, -0.25, 0, -0.01)
                    return CubicTube(start: start, startHandle: firstHandle, endHandle: secondHandle, end: end, color: SIMD4(0.3 + 0.6 * lcg.nextUnit(), 0.5, 0.8, 1))
                }
                let scene = try await CurveTubeScene.build(curves, using: renderer)
                let origins = try resolution.textures(on: output.device, rayOrigins)
                let directions = try rayDirections(device: output.device, width: resolution.width, height: resolution.height)
                return WorkloadDescriptor(label: "Sim.curveTubes", outputTexture: output, inputs: [directions] + origins) { frame, graph throws(RenderingError) in
                    try scene.encode(origins: origins[frame], directions: directions, destination: output, distances: 0.05...25, light: simd_normalize(SIMD3(0.5, 0.7, 0.5)), into: &graph)
                }
            }
        }

        [UInt32(16), 32].forEach { side in
            registerMetalWorkload("GroundCover.encode", tags: ["patches": "\(side)x\(side)", "resolution": resolution.label]) { () async throws(RenderingError) in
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
                return WorkloadDescriptor(label: "Sim.groundCover", outputTexture: output, inputs: [terrain, density, depth]) { frame, graph throws(RenderingError) in
                    try graph.encode(clear)
                    try graph.encode(
                        cover.passes(terrain: terrain, density: density, clipFromWorld: clipFromScene, camera: SIMD3(0, 1.5, 2), time: Double(frame) * 0.5 + 0.1, into: output, depth: depth))
                }
            }
        }

        [4_096, 32_768].forEach { agents in
            registerMetalWorkload("TrailAgents.encode", tags: ["agents": "\(agents)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let output = try resolution.output()
                let foods = try resolution.textures(on: output.device, scalarR16Texture)
                let session = ComputeEffectSession(device: output.device)
                let trails = TrailAgents(count: agents, seed: 17)
                let frames = Atomic(0)
                return WorkloadDescriptor(label: "Sim.trailAgents", outputTexture: output, inputs: foods, evolves: true) { frame, graph throws(RenderingError) in
                    try trails.encode(
                        food: foods[frame], destination: output, ink: SIMD4(0.95, 0.85, 0.3, 1), session: session, in: EffectFrame(covering: output, context: frames.nextFrame()), into: &graph)
                }
            }
        }
    }
}
