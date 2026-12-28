internal import Effects
internal import EffectsLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import ViewportLayout
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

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

    fileprivate func measure(on device: any MTLDevice) throws(RenderingError) -> any MTLTexture {
        try makeTexture(device: device, width: width, height: height, pixelFormat: .rg32Float, usage: [.shaderRead, .shaderWrite])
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
    let passes: @Sendable (Frame, any MTLTexture) throws(RenderingError) -> [Pass]
}

private let visibilityPasses: [NamedPass<VisibilityFrame>] = {
    let occlusion = viewport_occlusion.standard.with { record in
        record.occlusion.slices = 3
        record.occlusion.steps = 4
    }
    let shadow = viewport_shadow.contact.with { $0.contact.steps = 8 }
    return [
        NamedPass(name: "ambientOcclusion", tags: ["steps": "\(occlusion.occlusion.steps)"]) { view, target throws(RenderingError) in
            try occlusion.with { $0.occlusion.frame = view.sequence }.passes(view.surface, camera: view.camera, through: view.intermediate, into: target)
        },
        NamedPass(name: "relief", tags: ["reading": "depth"]) { view, target throws(RenderingError) in
            [try viewport_relief.edged.pass(ViewportSurfaces(depth: view.depth), color: view.color, camera: view.camera, into: target)]
        },
        NamedPass(name: "contactShadow", tags: ["steps": "\(shadow.contact.steps)"]) { view, target throws(RenderingError) in
            [try shadow.with { $0.seed = view.sequence }.pass(view.surface, camera: view.camera, into: target)]
        },
        NamedPass(name: "hiddenPart") { view, target throws(RenderingError) in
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
            NamedPass(name: "groundReflection", tags: ["steps": "\(steps)"]) { view, target throws(RenderingError) in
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
    NamedPass(name: "surfaceAngleMap", tags: ["measurement": name]) { view, target throws(RenderingError) in
        try AngleMap(measure: measure, axis: SIMD3(0, 1, 0), range: 0...(.pi), opacity: 0.9).passes(view.surface, ramp: view.colors, camera: view.camera, through: view.angles, into: target)
    }
}

private let stylePasses: [NamedPass<StyleFrame>] = [
    NamedPass(name: "marks", tags: ["style": "hatch"]) { view, target throws(RenderingError) in
        let rows = viewport_mark.hatch(angle: 0.5, wander: 0.2, width: 0.86, crossingFrom: 0.45, over: 0.2, ink: SIMD4(0.1, 0.1, 0.12, 1))
        return [try viewport_marks.drawn.pass(rows, over: view.surface, tone: view.shade, camera: view.camera, into: target)]
    },
    NamedPass(name: "marks", tags: ["style": "dots"]) { view, target throws(RenderingError) in
        [try viewport_marks.drawn.pass(viewport_mark.dots(angle: 0.5, diameter: 1, ink: SIMD4(0.1, 0.1, 0.12, 1)), over: view.surface, tone: view.shade, camera: view.camera, into: target)]
    },
    NamedPass(name: "planeGrid") { view, target throws(RenderingError) in
        let rows = viewport_mark.grid(
            every: 10, minor: SIMD4(0.4, 0.4, 0.45, 0.4), heavy: SIMD4(0.6, 0.6, 0.7, 0.7), horizontal: SIMD4(0.9, 0.2, 0.2, 1), vertical: SIMD4(0.2, 0.85, 0.3, 1), width: 1, heavyWidth: 1.4)
        return [try viewport_marks.grid.with { $0.reach = 30 }.pass(rows, on: view.plane, behind: view.surface.worldPosition, camera: view.camera, into: target)]
    }, NamedPass(name: "isolineBands", tags: ["labels": "off"]) { view, target throws(RenderingError) in [try view.contours.pass(view.scalar, into: target)] },
    NamedPass(name: "isolineBands", tags: ["labels": "on"]) { view, target throws(RenderingError) in [try view.contours.pass(view.scalar, around: view.labels, into: target)] },
    NamedPass(name: "capturedTones") { view, target throws(RenderingError) in
        [try viewport_tone_table.captured.with { $0.turn = view.rotation }.pass(view.surface, table: view.sphere, object: view.shade, camera: view.camera, into: target)]
    }, angleMap("slope", .slope), angleMap("aspect", .aspect(north: SIMD3(0, 0, -1))), angleMap("draft", .draft),
    NamedPass(name: "litTones") { view, target throws(RenderingError) in [try viewport_tone_table.lit.pass(view.surface, table: view.ramp, object: view.shade, camera: view.camera, into: target)] },
    NamedPass(name: "reflectionLines") { view, target throws(RenderingError) in try ReflectionLines(axis: SIMD3(0, 1, 0)).passes(view.surface, camera: view.camera, through: view.angles, into: target)
    }
]

private let reflectionLevels = 5

private let sunHours: Float = 6

private func daylightScene(_ resolution: Resolution) async throws(RenderingError) -> ViewportDaylight {
    let renderer = try Renderer.shared
    let scene = try await makeViewportAcceleration(renderer: renderer)
    let surface = try ViewportSurfaces(
        worldPosition: worldPositionTexture(device: renderer.device, width: resolution.width, height: resolution.height, frame: 0),
        worldNormal: worldNormalTexture(device: renderer.device, width: resolution.width, height: resolution.height, frame: 0))
    return ViewportDaylight(surface: surface, scene: scene, up: SIMD3(0, 1, 0), rays: viewport_exposure.standard.with { $0.reach = 50 })
}

extension ViewportDaylight {
    fileprivate func tracking(_ targets: any MTLTexture...) -> [any MTLAllocation] {
        [surface.worldPosition, scene.structure] + [surface.worldNormal].compactMap(\.self) + targets + scene.dependencies
    }
}

private func sunPath(from start: SIMD3<Float>, samples: Int) -> [(direction: SIMD3<Float>, hours: Float, directIrradiance: Float)] {
    (0..<samples).map { index in
        let along = Float(index) / Float(max(1, samples - 1))
        return (direction: simd_normalize(simd_mix(start, SIMD3(0.1, 0.8, 0.5), SIMD3(repeating: along))), hours: sunHours / Float(samples), directIrradiance: 1)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum ViewportSuite {
    internal static func register() {
        let resolution = Resolution.fullHD
        registerMetalWorkload("ViewportDaylight.sunShadow", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
            let daylight = try await daylightScene(resolution)
            let (output, total) = try (resolution.measure(on: daylight.surface.worldPosition.device), resolution.measure(on: daylight.surface.worldPosition.device))
            return WorkloadDescriptor(label: "Viewport.sunShadow", outputTexture: output, inputs: daylight.tracking(total)) { frame, graph throws(RenderingError) in
                var sampled = daylight
                sampled.rays.sequence = UInt32(frame)
                try graph.encode(sampled.sunShadow(from: frame == 0 ? SIMD3(0.4, 0.6, 0.7) : SIMD3(-0.4, 0.7, 0.6), angularRadius: 0.02, into: output, total: total))
            }
        }

        [4, 16].forEach { samples in
            registerMetalWorkload("ViewportDaylight.sunlightAndMap", tags: ["samples": "\(samples)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let daylight = try await daylightScene(resolution)
                let device = daylight.surface.worldPosition.device
                let (light, total) = try (resolution.measure(on: device), resolution.measure(on: device))
                let ramp = try defaultVisualizationRamp()
                let output = try makeTexture(device: device, width: resolution.width, height: resolution.height, usage: [.shaderRead, .shaderWrite])
                let paths = [sunPath(from: SIMD3(0.5, 0.4, 0.7), samples: samples), sunPath(from: SIMD3(-0.5, 0.4, 0.7), samples: samples)]
                return WorkloadDescriptor(label: "Viewport.sunlight", outputTexture: output, inputs: daylight.tracking(light, total)) { frame, graph throws(RenderingError) in
                    try graph.encode([daylight.sunlight(along: paths[frame], measure: .energy, into: light, total: total), ViewportDaylight.map(light, range: 0...sunHours, ramp: ramp, into: output)])
                }
            }
        }

        let rays = 8
        registerMetalWorkload("ViewportDaylight.skyExposure", tags: ["rays": "\(rays)", "resolution": resolution.label]) { () async throws(RenderingError) in
            let daylight = try await daylightScene(resolution)
            let (output, total) = try (resolution.measure(on: daylight.surface.worldPosition.device), resolution.measure(on: daylight.surface.worldPosition.device))
            return WorkloadDescriptor(label: "Viewport.skyExposure", outputTexture: output, inputs: daylight.tracking(total)) { frame, graph throws(RenderingError) in
                var sampled = daylight
                sampled.rays.sequence = UInt32(frame * rays)
                try graph.encode(sampled.skyExposure(rays: rays, measure: .luminanceGradient(contrast: 0.6), into: output, total: total))
            }
        }

        [512, 4_096].forEach { segmentCount in
            registerMetalWorkload("Viewport.draftingLines", tags: ["segments": "\(segmentCount)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let output = try resolution.output()
                let segments = try makeLineSegments(count: segmentCount, device: output.device)
                let (cameras, _, depth) = try await resolution.geometry(on: output.device)
                let stroke = ViewportLineSegment.Stroke(width: 2, color: SIMD4(0.95, 0.95, 0.98, 1))
                let hidden = ViewportLineSegment.HiddenStroke(
                    depth: depth, stroke: ViewportLineSegment.Stroke(width: 1, color: SIMD4(0.5, 0.5, 0.6, 0.5), dash: [6, 4]), depthBias: 0.02, fade: 0.5, fadeDepth: 4)
                return WorkloadDescriptor(label: "Viewport.draftingLines", outputTexture: output, inputs: [depth, segments.buffer]) { frame, graph throws(RenderingError) in
                    try graph.encode(segments.drafted(with: stroke, hidden: hidden, pencil: .init(), camera: cameras[frame], into: output, load: .clear))
                }
            }
        }

        splatCounts.forEach { row in
            registerMetalWorkload("Viewport.splats", tags: ["splats": "\(row.count)", "harmonics": "sh\(row.degree.rawValue)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let output = try resolution.output()
                let (splats, harmonics) = try makeGaussians(count: row.count, degree: row.degree, device: output.device)
                let (cameras, _, depth) = try await resolution.geometry(on: output.device)
                return WorkloadDescriptor(label: "Viewport.splats", outputTexture: output, inputs: [depth, splats.buffer, harmonics.buffer]) { frame, graph throws(RenderingError) in
                    let passes = try splats.splats(colored: .init(harmonics, degree: row.degree), behind: depth, camera: cameras[frame], into: output, load: .clear, in: &graph)
                    try graph.encode(passes)
                }
            }
        }

        visibilityPasses.forEach { pass in
            registerMetalWorkload("Viewport.\(pass.name)", tags: pass.tags.merging(["resolution": resolution.label]) { _, newest in newest }) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let positions = try resolution.textures(on: surfaces.device, worldPositionTexture)
                let normals = try resolution.textures(on: surfaces.device, worldNormalTexture)
                let intermediate = try makeTexture(device: surfaces.device, width: resolution.width, height: resolution.height, usage: [.shaderRead, .shaderWrite])
                let camera = try defaultViewportCamera(width: resolution.width, height: resolution.height)
                let depth = try await camera.depth(of: positions[0])
                let ground = try defaultViewportPlane()
                let session = ComputeEffectSession(device: surfaces.device)
                let (depthPyramids, colorPyramid) = try await prepareOnGPU(on: surfaces.device, label: "VisibilityPyramids") { graph throws(RenderingError) in
                    let pyramids = try positions.enumerated().map { frame, position throws(RenderingError) in
                        try camera.depthPyramid(of: ViewportSurfaces(worldPosition: position), session: session.instance(frame), in: &graph)
                    }
                    return try (pyramids, PlatformImagePass.imagePyramid(source: surfaces.natural[0], levels: reflectionLevels, session: session, into: &graph))
                }
                let inputs = positions + normals + [depth, intermediate] + depthPyramids + [colorPyramid]
                return WorkloadDescriptor(label: "Viewport.\(pass.name)", outputTexture: surfaces.output, inputs: surfaces.natural + inputs) { frame, graph throws(RenderingError) in
                    let view = VisibilityFrame(
                        surface: ViewportSurfaces(worldPosition: positions[frame], worldNormal: normals[frame]), depth: depth, selected: positions[1 - frame], color: surfaces.natural[frame],
                        camera: camera, ground: ground, depthPyramid: depthPyramids[frame], colorPyramid: colorPyramid, intermediate: intermediate, sequence: UInt32(frame))
                    try graph.encode(pass.passes(view, surfaces.output))
                }
            }
        }

        stylePasses.forEach { pass in
            registerMetalWorkload("Viewport.\(pass.name)", tags: pass.tags.merging(["resolution": resolution.label]) { _, newest in newest }) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let positions = try resolution.textures(on: surfaces.device, worldPositionTexture)
                let normals = try resolution.textures(on: surfaces.device, worldNormalTexture)
                let scalars = try resolution.textures(on: surfaces.device, scalarR16Texture)
                let angles = try makeTexture(device: surfaces.device, width: resolution.width, height: resolution.height, pixelFormat: .r32Float, usage: [.shaderRead, .shaderWrite])
                let labels = try DistancePicture.signed.mask(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let sphere = try naturalTexture(device: surfaces.device, width: 256, height: 256, frame: 0)
                let ramp = try makeRampTexture(device: surfaces.device)
                let colors = try defaultVisualizationRamp()
                let contours = ColorScale(0...1, colors: colors.stops).contoured(every: 0.08)
                let camera = try defaultViewportCamera(width: resolution.width, height: resolution.height)
                let plane = try defaultViewportPlane()
                return WorkloadDescriptor(label: "Viewport.\(pass.name)", outputTexture: surfaces.output, inputs: surfaces.natural + positions + normals + scalars + [angles, labels, sphere, ramp]) {
                    frame, graph throws(RenderingError) in
                    let view = StyleFrame(
                        surface: ViewportSurfaces(worldPosition: positions[frame], worldNormal: normals[frame]), shade: surfaces.natural[frame], angles: angles, scalar: scalars[frame], labels: labels,
                        sphere: sphere, ramp: ramp, colors: colors, contours: contours, camera: camera, plane: plane, rotation: Float(frame) * 0.4)
                    try graph.encode(pass.passes(view, surfaces.output))
                }
            }
        }

        MeshDraw.allCases.forEach { mode in
            [512, 4_096].forEach { triangles in
                registerMetalWorkload("Viewport.\(mode.rawValue)", tags: ["triangles": "\(triangles)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let output = try resolution.output()
                    let mesh = try makeMeshVertices(triangles: triangles, device: output.device)
                    let (cameras, _, depth) = try await resolution.geometry(on: output.device, shift: 0.1)
                    return WorkloadDescriptor(label: "Viewport.\(mode.rawValue)", outputTexture: output, inputs: [depth, mesh.buffer]) { frame, graph throws(RenderingError) in
                        try graph.encode(mode.pass(mesh, camera: cameras[frame], behind: depth, into: output))
                    }
                }
            }
        }
    }
}
