internal import Effects
internal import EffectsLayout
internal import Fixtures
internal import Foundation
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import ReconstructionLayout
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import ViewportLayout
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let terrainLights: [(toward: SIMD3<Float>, weight: Float)] = [(SIMD3(0.6, 0.5, 0.9), 0.6), (SIMD3(-0.5, 0.4, 0.8), 0.25), (SIMD3(0.1, -0.7, 0.7), 0.15)]

private let worldMaps: KeyValuePairs<String, WorldTexture.Map> = ["color": .color, "tangentNormal": .tangentNormal]

private let pyramidLevels = 5

private let pyramidReductions: KeyValuePairs<String, PyramidReduction> = ["average": .average, "minimum": .minimum, "maximum": .maximum]

private enum DepthStorage: String, CaseIterable, Sendable {
    case float
    case native

    func makeTexture(device: any MTLDevice, resolution: Resolution, camera: Camera, frame: UInt32) async throws(RenderingError) -> any MTLTexture {
        switch self {
        case .float: try depthFloatTexture(device: device, width: resolution.width, height: resolution.height, frame: frame)
        case .native: try await camera.depth(of: worldPositionTexture(device: device, width: resolution.width, height: resolution.height, frame: frame))
        }
    }

    func distanceAtCenter(frame: Int) -> Float {
        switch self {
        case .float: 10 / (100 - 99.9 * (frame == 0 ? 0.425 : 0.555))
        case .native: 3 + 1.5 * sin(frame == 0 ? 0 : 0.35)
        }
    }
}

private enum MeshDraw: String, CaseIterable, Sendable {
    case xray
    case layeredTransparency

    func pass(_ mesh: ViewportGeometryBuffer<ViewportMeshVertex>, camera: Camera, behind depth: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        switch self {
        case .xray: try mesh.xray(density: 0.45, rimExponent: 2.2, minimumDensity: 0.1, depthBias: 0.02, behind: depth, camera: camera, into: target, load: .clear)
        case .layeredTransparency: try mesh.layeredTransparency(tint: SIMD4(0.75, 0.88, 1, 0.5), depthBias: 0.02, behind: depth, camera: camera, into: target, load: .clear)
        }
    }
}

private let splatCounts: [(count: Int, degree: ViewportGaussian.Harmonics.Degree)] = [(4_096, .linear), (16_384, .cubic)]

extension Resolution {
    fileprivate func geometry(on device: any MTLDevice, shift: Float = 0.08) async throws(RenderingError) -> (cameras: [Camera], positions: any MTLTexture, depth: any MTLTexture) {
        let cameras = try [0, shift].map { offset throws(RenderingError) in try defaultViewportCamera(width: width, height: height, shift: offset) }
        let positions = try worldPositionTexture(device: device, width: width, height: height, frame: 0)
        return try await (cameras, positions, cameras[0].depth(of: positions))
    }
}

private struct VisibilityFrame {
    let surface: ViewportSurfaces
    let depth: any MTLTexture
    let selected: any MTLTexture
    let color: any MTLTexture
    let camera: Camera
    let ground: ViewportPlane
    let depthPyramid: any MTLTexture
    let colorPyramid: any MTLTexture
    let intermediate: any MTLTexture
    let sequence: UInt32
}

private struct NamedPass<Frame>: Sendable {
    let name: String
    var tags: [String: String] = [:]
    let answer: @Sendable (_ shade: Picture, _ output: Picture) -> [Claim]
    let passes: @Sendable (Frame, any MTLTexture) throws(RenderingError) -> [Pass]
}

private func holding(red: ClosedRange<Float>) -> @Sendable (_ shade: Picture, _ output: Picture) -> [Claim] {
    { _, output in [Claim("mean of the first channel", output.mean().x, in: red), Claim("detail", output.detail, in: 1e-7...1)] }
}

private func drawing(on share: ClosedRange<Float>) -> @Sendable (_ shade: Picture, _ output: Picture) -> [Claim] {
    { _, output in [Claim("share of texels drawn on", output.share { texel in texel.w > 0.004 }, in: share), Claim("light", output.light, in: 1e-5...4)] }
}

private let visibilityPasses: [NamedPass<VisibilityFrame>] = {
    let occlusion = viewport_occlusion.standard.with { record in
        record.occlusion.slices = 3
        record.occlusion.steps = 4
    }
    let shadow = viewport_shadow.contact.with { $0.contact.steps = 8 }
    return [
        NamedPass(name: "ambientOcclusion", tags: ["steps": "\(occlusion.occlusion.steps)"], answer: holding(red: 0.05...0.9999)) { view, target throws(RenderingError) in
            try occlusion.with { $0.occlusion.frame = view.sequence }.passes(view.surface, camera: view.camera, through: view.intermediate, into: target)
        },
        NamedPass(name: "relief", tags: ["reading": "depth"], answer: changes(light: 0.1...0.9999, detail: 0.1...1.2, touched: 0.05...1)) { view, target throws(RenderingError) in
            [try viewport_relief.edged.pass(ViewportSurfaces(depth: view.depth), color: view.color, camera: view.camera, into: target)]
        },
        NamedPass(name: "contactShadow", tags: ["steps": "\(shadow.contact.steps)"], answer: holding(red: 0.05...0.9999)) { view, target throws(RenderingError) in
            [try shadow.with { $0.seed = view.sequence }.pass(view.surface, camera: view.camera, into: target)]
        },
        NamedPass(name: "hiddenPart", answer: drawing(on: 1e-4...1)) { view, target throws(RenderingError) in
            let part = ViewportSurfaces(worldPosition: view.selected, worldNormal: view.surface.worldNormal)
            let measure = viewport_measure.standard.with { $0.reading = .hidden }
            let ink = SIMD4<Float>(0.2, 0.75, 1, 0.85)
            let marks = viewport_marks.hidden.with { marks in
                marks.outline = ink
                marks.outline_width = 3
            }
            return [
                try measure.pass(part, behind: view.surface.worldPosition, camera: view.camera, into: view.intermediate),
                try marks.pass(viewport_mark.dots(diameter: 0.7, ink: ink), over: part, tone: view.intermediate, camera: view.camera, into: target)
            ]
        }
    ]
        + [8, 32].map { steps in
            NamedPass(name: "groundReflection", tags: ["steps": "\(steps)"], answer: drawing(on: 1e-4...1)) { view, target throws(RenderingError) in
                let reflection = viewport_reflection.ground.with { record in
                    record.steps = Float(steps)
                    record.reflectance = 0.75
                    record.tolerance = 0.35
                }
                return [try reflection.pass(view.surface, on: view.ground, depth: view.depthPyramid, color: view.colorPyramid, camera: view.camera, into: target)]
            }
        }
}()

private struct StyleFrame {
    let surface: ViewportSurfaces
    let shade: any MTLTexture
    let angles: any MTLTexture
    let scalar: any MTLTexture
    let labels: any MTLTexture
    let sphere: any MTLTexture
    let ramp: any MTLTexture
    let colors: VisualizationRamp
    let contours: ColorScale
    let camera: Camera
    let plane: ViewportPlane
    let rotation: Float
}

private func angleMap(_ name: String, _ measure: AngleMap.Measure) -> NamedPass<StyleFrame> {
    NamedPass(name: "surfaceAngleMap", tags: ["measurement": name], answer: drawing(on: 0.5...1)) { view, target throws(RenderingError) in
        try AngleMap(measure: measure, axis: SIMD3(0, 1, 0), range: 0...(.pi), opacity: 0.9).passes(view.surface, ramp: view.colors, camera: view.camera, through: view.angles, into: target)
    }
}

private let stylePasses: [NamedPass<StyleFrame>] = [
    NamedPass(name: "marks", tags: ["style": "hatch"], answer: drawing(on: 0.01...1)) { view, target throws(RenderingError) in
        let rows = viewport_mark.hatch(angle: 0.5, wander: 0.2, width: 0.86, crossingFrom: 0.45, over: 0.2, ink: SIMD4(0.1, 0.1, 0.12, 1))
        return [try viewport_marks.drawn.pass(rows, over: view.surface, tone: view.shade, camera: view.camera, into: target)]
    },
    NamedPass(name: "marks", tags: ["style": "dots"], answer: drawing(on: 0.01...1)) { view, target throws(RenderingError) in
        [try viewport_marks.drawn.pass(viewport_mark.dots(angle: 0.5, diameter: 1, ink: SIMD4(0.1, 0.1, 0.12, 1)), over: view.surface, tone: view.shade, camera: view.camera, into: target)]
    },
    NamedPass(name: "planeGrid", answer: drawing(on: 1e-4...1)) { view, target throws(RenderingError) in
        let rows = viewport_mark.grid(
            every: 10, minor: SIMD4(0.4, 0.4, 0.45, 0.4), heavy: SIMD4(0.6, 0.6, 0.7, 0.7), horizontal: SIMD4(0.9, 0.2, 0.2, 1), vertical: SIMD4(0.2, 0.85, 0.3, 1), width: 1, heavyWidth: 1.4)
        return [try viewport_marks.grid.with { $0.reach = 30 }.pass(rows, on: view.plane, behind: view.surface.worldPosition, camera: view.camera, into: target)]
    },
    NamedPass(name: "isolineBands", tags: ["labels": "off"], answer: drawing(on: 0.01...1)) { view, target throws(RenderingError) in
        [try view.contours.pass(view.scalar, into: target)]
    },
    NamedPass(name: "isolineBands", tags: ["labels": "on"], answer: drawing(on: 0.01...1)) { view, target throws(RenderingError) in
        [try view.contours.pass(view.scalar, around: view.labels, into: target)]
    },
    NamedPass(name: "capturedTones", answer: drawing(on: 0.9...1)) { view, target throws(RenderingError) in
        [try viewport_tone_table.captured.with { $0.turn = view.rotation }.pass(view.surface, table: view.sphere, object: view.shade, camera: view.camera, into: target)]
    }, angleMap("slope", .slope), angleMap("aspect", .aspect(north: SIMD3(0, 0, -1))), angleMap("draft", .draft),
    NamedPass(name: "litTones", answer: drawing(on: 0.9...1)) { view, target throws(RenderingError) in
        [try viewport_tone_table.lit.pass(view.surface, table: view.ramp, object: view.shade, camera: view.camera, into: target)]
    },
    NamedPass(name: "reflectionLines", answer: drawing(on: 0.01...1)) { view, target throws(RenderingError) in
        try ReflectionLines(axis: SIMD3(0, 1, 0)).passes(view.surface, camera: view.camera, through: view.angles, into: target)
    }
]

private let reflectionLevels = 5

private let sunHours: Float = 6

private let measure = Texels<SIMD2<Float>>(.rg32Float)

private func daylightScene(_ resolution: Resolution) async throws(RenderingError) -> ViewportDaylight {
    let renderer = try Renderer.shared
    let scene = try await makeViewportAcceleration(renderer: renderer)
    let surface = try ViewportSurfaces(
        worldPosition: worldPositionTexture(device: renderer.device, width: resolution.width, height: resolution.height, frame: 0),
        worldNormal: worldNormalTexture(device: renderer.device, width: resolution.width, height: resolution.height, frame: 0))
    return ViewportDaylight(surface: surface, scene: scene, up: SIMD3(0, 1, 0), rays: viewport_exposure.standard.with { $0.reach = 50 })
}

private func sunPath(from start: SIMD3<Float>, samples: Int) -> [(direction: SIMD3<Float>, hours: Float, directIrradiance: Float)] {
    (0..<samples).map { index in
        let along = Float(index) / Float(max(1, samples - 1))
        return (direction: simd_normalize(simd_mix(start, SIMD3(0.1, 0.8, 0.5), SIMD3(repeating: along))), hours: sunHours / Float(samples), directIrradiance: 1)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerViewport() {
    registerDaylight()
    registerSurfaces()
    registerGeometry()
    registerRelief()
    registerPictures()
}

private func registerDaylight() {
    registerMetalWorkload("ViewportDaylight.sunShadow") { resolution async throws(RenderingError) in
        let daylight = try await daylightScene(resolution)
        let (output, total) = (try resolution.output(measure), try resolution.output(measure))
        return Workload(into: output) { step, graph throws(RenderingError) in
            var sampled = daylight
            sampled.rays.sequence = UInt32(step % 2)
            try graph.encode(sampled.sunShadow(from: step.isMultiple(of: 2) ? SIMD3(0.4, 0.6, 0.7) : SIMD3(-0.4, 0.7, 0.6), angularRadius: 0.02, into: output, total: total))
        } answer: { _, picture in
            [Claim("mean sunlight", picture.mean().x, in: 0.01...0.9999), Claim("share between none and all of the sun", picture.share { texel in 0...1 ~= texel.x }, in: 1...1)]
        }
    }

    [4, 16].forEach { samples in
        registerMetalWorkload("ViewportDaylight.sunlightAndMap", tags: ["samples": "\(samples)"]) { resolution async throws(RenderingError) in
            let daylight = try await daylightScene(resolution)
            let (light, total, output) = (try resolution.output(measure), try resolution.output(measure), try resolution.output())
            let ramp = try defaultVisualizationRamp()
            let paths = [sunPath(from: SIMD3(0.5, 0.4, 0.7), samples: samples), sunPath(from: SIMD3(-0.5, 0.4, 0.7), samples: samples)]
            return Workload { step, _, graph throws(RenderingError) in
                try graph.encode([
                    daylight.sunlight(along: paths[cycling: step], measure: .energy, into: light, total: total),
                    ViewportDaylight.map(light, range: 0...sunHours, ramp: ramp, into: output)
                ])
            } answer: { _, _, read in
                let (energy, map) = (try await read(light), try await read(output))
                return [
                    Claim("mean energy", energy.mean().x, in: 0.001...sunHours),
                    Claim("share of texels within the energy of the whole path", energy.share { texel in -1e-3...(sunHours * 1.001) ~= texel.x }, in: 1...1),
                    Claim("light of the map", map.light, in: 0.05...1)
                ]
            }
        }
    }

    let rays = 8
    registerMetalWorkload("ViewportDaylight.skyExposure", tags: ["rays": "\(rays)"]) { resolution async throws(RenderingError) in
        let daylight = try await daylightScene(resolution)
        let (output, total) = (try resolution.output(measure), try resolution.output(measure))
        return Workload(into: output) { step, graph throws(RenderingError) in
            var sampled = daylight
            sampled.rays.sequence = UInt32(step % 2 * rays)
            try graph.encode(sampled.skyExposure(rays: rays, measure: .luminanceGradient(contrast: 0.6), into: output, total: total))
        } answer: { _, picture in
            [Claim("mean of the first channel", picture.mean().x, in: 0.001...Float(2 * rays)), Claim("mean of the second channel", picture.mean().y, in: 0.001...Float(2 * rays))]
        }
    }
}

private func registerSurfaces() {
    visibilityPasses.forEach { pass in
        registerMetalWorkload("Viewport.\(pass.name)", tags: pass.tags) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let positions = try resolution.textures(on: surfaces.device, worldPositionTexture)
            let normals = try resolution.textures(on: surfaces.device, worldNormalTexture)
            let intermediate = try resolution.output()
            let camera = try defaultViewportCamera(width: resolution.width, height: resolution.height)
            let depth = try await camera.depth(of: positions[0])
            let ground = try defaultViewportPlane()
            let session = ComputeEffectSession(device: surfaces.device)
            let (depthPyramids, colorPyramid) = try await prepareOnGPU(on: surfaces.device, label: "VisibilityPyramids") { graph throws(RenderingError) in
                let pyramids = try positions.enumerated().map { frame, position throws(RenderingError) in try camera.depthPyramid(of: ViewportSurfaces(worldPosition: position), session: session.instance(frame), in: &graph) }
                return try (pyramids, PlatformImagePass.imagePyramid(source: surfaces.natural[0], levels: reflectionLevels, session: session, into: &graph))
            }
            return Workload(from: surfaces.natural, into: surfaces.output, answer: pass.answer) { source, step, graph throws(RenderingError) in
                let view = VisibilityFrame(
                    surface: ViewportSurfaces(worldPosition: positions[cycling: step], worldNormal: normals[cycling: step]), depth: depth, selected: positions[cycling: step + 1], color: source,
                    camera: camera, ground: ground, depthPyramid: depthPyramids[cycling: step], colorPyramid: colorPyramid, intermediate: intermediate, sequence: UInt32(step % 2))
                try graph.encode(pass.passes(view, surfaces.output))
            }
        }
    }

    stylePasses.forEach { pass in
        registerMetalWorkload("Viewport.\(pass.name)", tags: pass.tags) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let positions = try resolution.textures(on: surfaces.device, worldPositionTexture)
            let normals = try resolution.textures(on: surfaces.device, worldNormalTexture)
            let scalars = try resolution.textures(on: surfaces.device, scalarR16Texture)
            let angles = try resolution.output(.r32)
            let labels = try DistancePicture.signed.mask(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
            let sphere = try naturalTexture(device: surfaces.device, width: 256, height: 256, frame: 0)
            let ramp = try makeRampTexture(device: surfaces.device)
            let colors = try defaultVisualizationRamp()
            let contours = ColorScale(0...1, colors: colors.stops).contoured(every: 0.08)
            let camera = try defaultViewportCamera(width: resolution.width, height: resolution.height)
            let plane = try defaultViewportPlane()
            return Workload(from: surfaces.natural, into: surfaces.output, answer: pass.answer) { source, step, graph throws(RenderingError) in
                let view = StyleFrame(
                    surface: ViewportSurfaces(worldPosition: positions[cycling: step], worldNormal: normals[cycling: step]), shade: source, angles: angles, scalar: scalars[cycling: step],
                    labels: labels, sphere: sphere, ramp: ramp, colors: colors, contours: contours, camera: camera, plane: plane, rotation: Float(step % 2) * 0.4)
                try graph.encode(pass.passes(view, surfaces.output))
            }
        }
    }
}

private func registerGeometry() {
    [512, 4_096].forEach { segmentCount in
        registerMetalWorkload("Viewport.draftingLines", tags: ["segments": "\(segmentCount)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let segments = try makeLineSegments(count: segmentCount, device: output.device)
            let (cameras, _, depth) = try await resolution.geometry(on: output.device)
            let stroke = ViewportLineSegment.Stroke(width: 2, color: SIMD4(0.95, 0.95, 0.98, 1))
            let hidden = ViewportLineSegment.HiddenStroke(
                depth: depth, stroke: ViewportLineSegment.Stroke(width: 1, color: SIMD4(0.5, 0.5, 0.6, 0.5), dash: [6, 4]), depthBias: 0.02, fade: 0.5, fadeDepth: 4)
            return Workload(into: output) { step, graph throws(RenderingError) in
                try graph.encode(segments.drafted(with: stroke, hidden: hidden, pencil: .init(), camera: cameras[cycling: step], into: output, load: .clear))
            } answer: { _, picture in
                drawing(on: 0.002...0.95)(picture, picture)
            }
        }
    }

    splatCounts.forEach { row in
        registerMetalWorkload("Viewport.splats", tags: ["splats": "\(row.count)", "harmonics": "sh\(row.degree.rawValue)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let (splats, harmonics) = try makeGaussians(count: row.count, degree: row.degree, device: output.device)
            let (cameras, _, depth) = try await resolution.geometry(on: output.device)
            return Workload(into: output) { step, graph throws(RenderingError) in
                let passes = try splats.splats(colored: .init(harmonics, degree: row.degree), behind: depth, camera: cameras[cycling: step], into: output, load: .clear, in: &graph)
                try graph.encode(passes)
            } answer: { _, picture in
                drawing(on: 0.02...1)(picture, picture)
            }
        }
    }

    MeshDraw.allCases.forEach { mode in
        [512, 4_096].forEach { triangles in
            registerMetalWorkload("Viewport.\(mode.rawValue)", tags: ["triangles": "\(triangles)"]) { resolution async throws(RenderingError) in
                let output = try resolution.output()
                let mesh = try makeMeshVertices(triangles: triangles, device: output.device)
                let (cameras, _, depth) = try await resolution.geometry(on: output.device, shift: 0.1)
                return Workload(into: output) { step, graph throws(RenderingError) in
                    try graph.encode(mode.pass(mesh, camera: cameras[cycling: step], behind: depth, into: output))
                } answer: { _, picture in
                    drawing(on: 1e-4...1)(picture, picture)
                }
            }
        }
    }
}

private func registerRelief() {
    registerMetalWorkload("RasterVisualization.hillshade", tags: ["lights": "\(terrainLights.count)"]) { resolution async throws(RenderingError) in
        let output = try resolution.output()
        let ramp = try defaultVisualizationRamp()
        let lights = try terrainLights.map { light throws(RenderingError) in try RasterVisualization.TerrainLight(toward: light.toward, weight: light.weight) }
        let terrains = try resolution.textures(on: output.device, scalarR16Texture)
        return Workload(into: output) { step, graph throws(RenderingError) in
            try graph.encode(RasterVisualization.hillshade(terrains[cycling: step], into: output, cellSize: SIMD2(1, 1), exaggeration: 2.5, lights: lights, ramp: ramp))
        } answer: { _, picture in
            [Claim("light", picture.light, in: 0.01...1), Claim("detail", picture.detail, in: 1e-6...0.5)]
        }
    }

    worldMaps.forEach { name, map in
        registerMetalWorkload("WorldTexture.encode", tags: ["map": name]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let positions = try resolution.textures(on: output.device, worldPositionTexture)
            let normals = try resolution.textures(on: output.device, worldNormalTexture)
            let ids = try objectIDTexture(device: output.device, width: resolution.width, height: resolution.height, frame: 0)
            let tile = try naturalTexture(device: output.device, width: 256, height: 256, frame: 0)
            let texture = WorldTexture(tileSize: 0.5, rotation: .degrees(15), variation: 0.8)
            return Workload(into: output) { step, graph throws(RenderingError) in
                try texture.encode(image: tile, as: map, positions: positions[cycling: step], normals: normals[cycling: step], objectIDs: ids, to: output, into: &graph)
            } answer: { _, picture in
                let tileLight = try Picture(tile).light
                let length = { (texel: SIMD4<Float>) in simd_length(SIMD3(texel.x, texel.y, texel.z)) }
                return switch map {
                case .tangentNormal: [Claim("share of texels holding a vector no longer than its range", picture.share { texel in 0.1...1.74 ~= length(texel) }, in: 0.99...1)]
                default: [Claim("light against the tile's", picture.light / tileLight, in: 0.75...1.25)]
                }
            }
        }
    }

    [64, 512].forEach { curveCount in
        registerMetalWorkload("CurveTubeScene.encode", tags: ["curves": "\(curveCount)"]) { resolution async throws(RenderingError) in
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
            return Workload(into: output) { step, graph throws(RenderingError) in
                try scene.encode(origins: origins[cycling: step], directions: directions, destination: output, distances: 0.05...25, light: simd_normalize(SIMD3(0.5, 0.7, 0.5)), into: &graph)
            } answer: { _, picture in
                [picture.drawn(on: 2e-3...0.9)]
            }
        }
    }
}

private func registerPictures() {
    pyramidReductions.forEach { name, reduction in
        registerMetalWorkload("PlatformImagePass.imagePyramid", tags: ["levels": "\(pyramidLevels)", "reduction": name]) { resolution async throws(RenderingError) in
            let device = try Renderer.shared.device
            let sources = try resolution.sources(on: device)
            let session = ComputeEffectSession(device: device)
            return Workload { step, _, graph throws(RenderingError) in
                try PlatformImagePass.imagePyramid(source: sources[cycling: step], levels: pyramidLevels, session: session, into: &graph, reduction: reduction)
            } answer: { step, pyramid, read in
                let reduced = { (picture: Picture) -> Float in
                    let reds = picture.texels.values.lazy.map(\.x)
                    return switch reduction {
                    case .minimum: reds.min() ?? .nan
                    case .maximum: reds.max() ?? .nan
                    default: picture.mean().x
                    }
                }
                let whole = reduced(try Picture(sources[cycling: step]))
                return try await read.levels(of: pyramid).enumerated().map { level, picture in
                    Claim("\(name) red of level \(level) against the whole picture's", reduced(picture) / whole, in: 0.985...1.015)
                }
            }
        }
    }

    registerMetalWorkload("PlatformImagePass.bounceLight") { resolution async throws(RenderingError) in
        let surfaces = try sharedSurfaces(resolution)
        let positions = try worldPositionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
        let normals = try worldNormalTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
        let motion = try motionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
        let session = ComputeEffectSession(device: surfaces.device)
        return Workload(into: surfaces.output) { step, graph throws(RenderingError) in
            try PlatformImagePass.bounceLight(
                lighting: surfaces.natural[cycling: step], position: positions, normals: normals, motion: motion, destination: surfaces.output, eye: .zero, previousEye: .zero, frame: UInt32(step),
                radiusPixels: 24, radiusWorld: 1.2, positionTolerance: 0.15, session: session, into: &graph)
        } answer: { step, picture in
            let lighting = try Picture(surfaces.natural[cycling: step])
            return [Claim("light against the lighting's", picture.light / lighting.light, in: 1e-7...1)]
        }
    }

    DepthStorage.allCases.forEach { storage in
        registerMetalWorkload("PlatformImagePass.frameInputs", tags: ["depth": storage.rawValue]) { resolution async throws(RenderingError) in
            let device = try Renderer.shared.device
            let current = try defaultViewportCamera(width: resolution.width, height: resolution.height)
            let depths = try await [
                storage.makeTexture(device: device, resolution: resolution, camera: current, frame: 0), storage.makeTexture(device: device, resolution: resolution, camera: current, frame: 1)
            ]
            let ids = try objectIDTexture(device: device, width: resolution.width, height: resolution.height, frame: 0)
            let shift: Float = 0.04
            let previous = try defaultViewportCamera(width: resolution.width, height: resolution.height, shift: shift)
            let (motion, reactive) = (try resolution.output(.rg16), try resolution.output(.r16))
            return Workload { step, _, graph throws(RenderingError) in
                try PlatformImagePass.frameInputs(
                    depth: depths[cycling: step], objectIDs: ids, motion: motion, reactive: reactive, camera: current, previous: previous,
                    objects: (UInt32(0)..<10).map { number in Object_motion(number..<number + 1, previousFromCurrent: matrix_identity_float4x4, reactivity: 0.25) }, into: &graph)
            } answer: { step, _, read in
                let (motion, reactive) = (try await read(motion), try await read(reactive))
                let center = motion[resolution.width / 2, resolution.height / 2]
                let expected = 0.5 * Float(resolution.width) * shift / storage.distanceAtCenter(frame: step % depths.count)
                return [
                    Claim("pixels the center moved across against the camera's shift", center.x / expected, in: 0.98...1.02), Claim("pixels the center moved down", center.y, in: -0.1...0.1),
                    Claim("reactivity at the center", reactive[resolution.width / 2, resolution.height / 2].x, in: 0.249...0.251),
                    Claim("reactivity over the picture", reactive.mean().x, in: 0.249...0.9)
                ]
            }
        }
    }
}
