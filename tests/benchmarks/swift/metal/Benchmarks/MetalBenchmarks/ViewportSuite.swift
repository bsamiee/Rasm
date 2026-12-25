internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private enum ViewportMeshMode: String, CaseIterable, Sendable {
    case sectionCap
    case xray
    case layeredTransparency

    func encode(
        using drawing: ViewportDrawing, mesh: ViewportGeometryBuffer<ViewportMeshVertex>, camera: ViewportCamera, plane: ViewportPlane, positions: any MTLTexture, depth: any MTLTexture,
        section: ViewportDrawing.SectionMaterial, to target: any MTLTexture, into graph: inout PassGraph
    ) throws(RenderingError) {
        switch self {
        case .sectionCap: try drawing.sectionCap(closedMesh: mesh, camera: camera, plane: plane, positions: positions, material: section, surfaceBias: 0.02, to: target, into: &graph, load: .clear)
        case .xray: try drawing.xray(mesh, camera: camera, depth: depth, density: 0.45, rimExponent: 2.2, minimumDensity: 0.1, depthBias: 0.02, to: target, into: &graph, load: .clear)
        case .layeredTransparency:
            try drawing.layeredTransparency(mesh, camera: camera, depth: depth, tint: SIMD4(0.75, 0.88, 1, 0.5), depthBias: 0.02, to: target, into: &graph, load: .clear)
        }
    }
}

private struct SplatRow: Sendable {
    let count: Int
    let degree: ViewportSplats.Harmonics
    let label: String

    static let all: [Self] = [Self(count: 4_096, degree: .linear, label: "sh1"), Self(count: 16_384, degree: .cubic, label: "sh3")]
}

private struct VisibilityFrame {
    let visibility: ViewportVisibility
    let surface: ViewportSurfaces
    let depth: any MTLTexture
    let selected: any MTLTexture
    let color: any MTLTexture
    let history: ViewportVisibility.History
    let camera: ViewportCamera
    let ground: ViewportPlane
    let depthPyramid: any MTLTexture
    let colorPyramid: any MTLTexture
    let intermediate: any MTLTexture
    let sequence: UInt32
}

private enum VisibilityPass: Sendable {
    case ambientOcclusion(steps: Int)
    case cavityShade
    case eyeDomeShade
    case contactShadow(steps: Int)
    case occludedGhost
    case resolveHistory
    case groundReflection(steps: Int)

    static let all: [(name: String, tags: [String: String], pass: Self)] =
        [4, 16].map { steps in (name: "ambientOcclusion", tags: ["steps": "\(steps)"], pass: Self.ambientOcclusion(steps: steps)) } + [
            (name: "cavityShade", tags: [String: String](), pass: Self.cavityShade), (name: "eyeDomeShade", tags: [String: String](), pass: Self.eyeDomeShade)
        ] + [8, 32].map { steps in (name: "contactShadow", tags: ["steps": "\(steps)"], pass: Self.contactShadow(steps: steps)) } + [
            (name: "occludedGhost", tags: [String: String](), pass: Self.occludedGhost), (name: "resolveHistory", tags: [String: String](), pass: Self.resolveHistory)
        ] + [8, 32].map { steps in (name: "groundReflection", tags: ["steps": "\(steps)"], pass: Self.groundReflection(steps: steps)) }

    func encode(_ view: VisibilityFrame, to target: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) {
        switch self {
        case .ambientOcclusion(let steps):
            try view.visibility.ambientOcclusion(
                view.surface, camera: view.camera, radius: 0.6, thickness: 0.15, strength: 1.2, sequence: view.sequence, filterDistance: 0.4, filterSharpness: 8, filterStride: 2,
                intermediate: view.intermediate, to: target, into: &graph, slices: 3, steps: steps)
        case .cavityShade:
            try view.visibility.cavityShade(view.surface, camera: view.camera, color: view.color, ridgeGain: 0.6, valleyGain: 0.8, stride: 3, maximumCavityDepth: 0.5, to: target, into: &graph)
        case .eyeDomeShade:
            try view.visibility.eyeDomeShade(
                depth: view.depth, camera: view.camera, color: view.color, strength: 1.4, shortRadius: 2, longRadius: 8, longRangeInfluence: 0.45, to: target, into: &graph)
        case .contactShadow(let steps):
            try view.visibility.contactShadow(
                view.surface, camera: view.camera, lightDirection: SIMD3(0.4, 0.7, 0.5), length: 0.8, thickness: 0.12, normalBias: 0.01, fadeFrom: 0.7, sequence: view.sequence, to: target,
                into: &graph, steps: steps)
        case .occludedGhost:
            try view.visibility.occludedGhost(
                scene: view.surface.worldPosition, selected: view.selected, camera: view.camera, relativeDepthBias: 0.02, patternSpacing: 6, dotRadius: 0.35, outlineWidth: 3,
                tint: SIMD4(0.2, 0.75, 1, 0.85), to: target, into: &graph)
        case .resolveHistory:
            try view.visibility.resolveHistory(
                color: view.color, positions: view.surface.worldPosition, history: view.history, disocclusionDistance: 0.25, to: target, into: &graph)
        case .groundReflection(let steps):
            try view.visibility.groundReflection(
                view.surface, camera: view.camera, ground: view.ground, depthPyramid: view.depthPyramid, colorPyramid: view.colorPyramid, maximumDistance: 12, thickness: 0.25, steps: steps,
                reflectance: 0.75, planeTolerance: 0.35, normalBias: 0.02, roughness: 0.15, screenEdgeFade: 0.12, environment: SIMD4(0.15, 0.2, 0.28, 1), to: target, into: &graph)
        }
    }
}

private struct StyleFrame {
    let style: ViewportSurfaceStyle
    let surface: ViewportSurfaces
    let shade: any MTLTexture
    let scalar: any MTLTexture
    let labels: any MTLTexture
    let sphere: any MTLTexture
    let ramp: any MTLTexture
    let camera: ViewportCamera
    let plane: ViewportPlane
    let rotation: Float
}

private enum StylePass: Sendable {
    case printSurface(ViewportSurfaceStyle.Print)
    case referenceGrid
    case isolineBands(labeled: Bool)
    case materialCapture
    case surfaceAngleMap(ViewportSurfaceStyle.Angle)
    case coolWarmShade
    case reflectionLines

    static let all: [(name: String, tags: [String: String], pass: Self)] = [
        (name: "printSurface", tags: ["style": "hatch"], pass: .printSurface(.hatch(wobble: 0.2, crossThreshold: 0.45))),
        (name: "printSurface", tags: ["style": "dots"], pass: .printSurface(.dots(contrast: 1.1, maximumRadius: 0.48))), (name: "referenceGrid", tags: [:], pass: .referenceGrid),
        (name: "isolineBands", tags: ["labels": "off"], pass: .isolineBands(labeled: false)), (name: "isolineBands", tags: ["labels": "on"], pass: .isolineBands(labeled: true)),
        (name: "materialCapture", tags: [:], pass: .materialCapture), (name: "surfaceAngleMap", tags: ["measurement": "slope"], pass: .surfaceAngleMap(.slope)),
        (name: "surfaceAngleMap", tags: ["measurement": "aspect"], pass: .surfaceAngleMap(.aspect(north: SIMD3(0, 0, -1)))),
        (name: "surfaceAngleMap", tags: ["measurement": "draft"], pass: .surfaceAngleMap(.draft)), (name: "coolWarmShade", tags: [:], pass: .coolWarmShade),
        (name: "reflectionLines", tags: [:], pass: .reflectionLines)
    ]

    func encode(_ view: StyleFrame, to target: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) {
        switch self {
        case .printSurface(let print):
            try view.style.printSurface(
                view.surface, shade: view.shade, style: print, spacing: 6, angle: 0.5, paper: SIMD4(0.96, 0.94, 0.9, 1), ink: SIMD4(0.1, 0.1, 0.12, 1), to: target, into: &graph)
        case .referenceGrid:
            try view.style.referenceGrid(
                camera: view.camera, plane: view.plane, occlusion: view.surface.worldPosition, unit: 1, subdivisions: 10, lineWidth: 1.5, fadeDistance: 30, minor: SIMD4(0.4, 0.4, 0.45, 0.4),
                major: SIMD4(0.6, 0.6, 0.7, 0.7), xAxis: SIMD4(0.9, 0.2, 0.2, 1), yAxis: SIMD4(0.2, 0.85, 0.3, 1), to: target, into: &graph)
        case .isolineBands(let labeled):
            try view.style.isolineBands(
                view.scalar, ramp: view.ramp, interval: 0.08, indexEvery: 5, range: 0...1, fillBands: 0.65, lineWidth: 1.2, ink: SIMD4(0.08, 0.08, 0.1, 1), to: target, into: &graph,
                labelMask: labeled ? view.labels : nil)
        case .materialCapture: try view.style.materialCapture(view.surface, camera: view.camera, sphere: view.sphere, objectTint: view.shade, rotation: view.rotation, to: target, into: &graph)
        case .surfaceAngleMap(let measurement):
            try view.style.surfaceAngleMap(
                view.surface, measurement: measurement, axis: SIMD3(0, 1, 0), rangeInRadians: 0...Float.pi, bands: 12, opacity: 0.9, faceNormalsFromPositions: false, palette: view.ramp, to: target,
                into: &graph)
        case .coolWarmShade:
            try view.style.coolWarmShade(
                view.surface, camera: view.camera, material: view.shade, lightDirection: SIMD3(0.4, 0.6, 0.7), cool: SIMD3(0.2, 0.35, 0.75), warm: SIMD3(0.95, 0.65, 0.3), materialInfluence: 0.4,
                highlight: 0.5, shininess: 32, to: target, into: &graph)
        case .reflectionLines:
            try view.style.reflectionLines(
                view.surface, camera: view.camera, stripeAxis: SIMD3(0, 1, 0), cycles: 12, softness: 0.12, dark: SIMD3(0.08, 0.08, 0.1), light: SIMD3(0.95, 0.95, 0.98), opacity: 0.9, to: target,
                into: &graph)
        }
    }
}

private let reflectionLevels = 5

private let sunHours: Float = 6

private func sunPath(from start: SIMD3<Float>, samples: Int) -> [(direction: SIMD3<Float>, hours: Float, directIrradiance: Float)] {
    (0..<samples).map { index in
        let along = Float(index) / Float(max(1, samples - 1))
        return (direction: simd_normalize(simd_mix(start, SIMD3(0.1, 0.8, 0.5), SIMD3(repeating: along))), hours: sunHours / Float(samples), directIrradiance: 1)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum ViewportSuite {
    internal static func register() {
        Resolution.sweep.forEach { resolution in
            registerMetalWorkload("ViewportDaylight.sunShadow", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
                let renderer = try Renderer.shared
                let device = renderer.device
                let daylight = try await ViewportDaylight.prepare(using: EffectLibrary.pipelineLibrary(on: device))
                let scene = try await makeViewportAcceleration(renderer: renderer)
                let positions = try worldPositionTexture(device: device, width: resolution.width, height: resolution.height, frame: 0)
                let normals = try worldNormalTexture(device: device, width: resolution.width, height: resolution.height, frame: 0)
                let output = try makeTexture(device: device, width: resolution.width, height: resolution.height, pixelFormat: .r32Float, usage: [.shaderRead, .shaderWrite])
                let surface = ViewportSurfaces(worldPosition: positions, worldNormal: normals)
                let options = ViewportDaylight.RayOptions(normalBias: 0.01, maximumDistance: 50)
                return WorkloadDescriptor(label: "Viewport.sunShadow", outputTexture: output, trackedAllocations: [positions, normals, output] + scene.dependencies) {
                    frame, graph throws(RenderingError) in
                    try daylight.sunShadow(
                        surface, scene: scene, direction: frame == 0 ? SIMD3(0.4, 0.6, 0.7) : SIMD3(-0.4, 0.7, 0.6), up: SIMD3(0, 1, 0), angularRadius: 0.02, options: options, sequence: UInt32(frame),
                        to: output, into: &graph)
                }
            }

            [4, 16].forEach { samples in
                registerMetalWorkload("ViewportDaylight.sunlightAndMap", tags: ["samples": "\(samples)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let renderer = try Renderer.shared
                    let device = renderer.device
                    let daylight = try await ViewportDaylight.prepare(using: EffectLibrary.pipelineLibrary(on: device))
                    let scene = try await makeViewportAcceleration(renderer: renderer)
                    let positions = try worldPositionTexture(device: device, width: resolution.width, height: resolution.height, frame: 0)
                    let normals = try worldNormalTexture(device: device, width: resolution.width, height: resolution.height, frame: 0)
                    let accumulation = try makeTexture(device: device, width: resolution.width, height: resolution.height, pixelFormat: .r32Float, usage: [.shaderRead, .shaderWrite])
                    let palette = try makeRampTexture(device: device)
                    let output = try makeTexture(device: device, width: resolution.width, height: resolution.height, usage: [.shaderRead, .shaderWrite])
                    let surface = ViewportSurfaces(worldPosition: positions, worldNormal: normals)
                    let options = ViewportDaylight.RayOptions(normalBias: 0.01, maximumDistance: 50)
                    let paths = [sunPath(from: SIMD3(0.5, 0.4, 0.7), samples: samples), sunPath(from: SIMD3(-0.5, 0.4, 0.7), samples: samples)]
                    return WorkloadDescriptor(label: "Viewport.sunlight", outputTexture: output, trackedAllocations: [positions, normals, accumulation, palette, output] + scene.dependencies) {
                        frame, graph throws(RenderingError) in
                        try daylight.sunlight(surface, scene: scene, path: paths[frame], up: SIMD3(0, 1, 0), measure: .energy, options: options, to: accumulation, into: &graph)
                        try daylight.mapDaylight(accumulation, positions: positions, statistic: .total, range: 0...sunHours, palette: palette, to: output, into: &graph)
                    }
                }
            }

            [8, 32].forEach { rays in
                registerMetalWorkload("ViewportDaylight.skyExposure", tags: ["rays": "\(rays)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let renderer = try Renderer.shared
                    let device = renderer.device
                    let library = try EffectLibrary.pipelineLibrary(on: device)
                    let daylight = try await ViewportDaylight.prepare(using: library)
                    let scene = try await makeViewportAcceleration(renderer: renderer)
                    let positions = try worldPositionTexture(device: device, width: resolution.width, height: resolution.height, frame: 0)
                    let normals = try worldNormalTexture(device: device, width: resolution.width, height: resolution.height, frame: 0)
                    let output = try makeTexture(device: device, width: resolution.width, height: resolution.height, pixelFormat: .rg32Float, usage: [.shaderRead, .shaderWrite])
                    let surface = ViewportSurfaces(worldPosition: positions, worldNormal: normals)
                    let options = ViewportDaylight.RayOptions(normalBias: 0.01, maximumDistance: 50)
                    return WorkloadDescriptor(label: "Viewport.skyExposure", outputTexture: output, trackedAllocations: [positions, normals, output] + scene.dependencies) {
                        frame, graph throws(RenderingError) in
                        try daylight.skyExposure(
                            surface, scene: scene, up: SIMD3(0, 1, 0), measure: .luminanceGradient(contrast: 0.6), options: options, firstSample: UInt32(frame * rays), rays: rays, to: output,
                            into: &graph)
                    }
                }
            }

            [512, 4_096].forEach { segmentCount in
                registerMetalWorkload("ViewportDrawing.draftingLines", tags: ["segments": "\(segmentCount)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let library = try EffectLibrary.pipelineLibrary(on: surfaces.device)
                    let drawing = try await ViewportDrawing.prepare(using: library, format: surfaces.output.pixelFormat)
                    let segments = try makeLineSegments(count: segmentCount, device: surfaces.device)
                    let positions = try worldPositionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                    let camA = try defaultViewportCamera(width: resolution.width, height: resolution.height, shift: 0)
                    let camB = try defaultViewportCamera(width: resolution.width, height: resolution.height, shift: 0.08)
                    let depth = try await prepareOnGPU(on: surfaces.device, label: "SceneDepth") { graph throws(RenderingError) in try ViewportSurfaces.depth(of: positions, camera: camA, into: &graph) }
                    let stroke = ViewportDrawing.Stroke(width: 2, color: SIMD4(0.95, 0.95, 0.98, 1))
                    let hidden = ViewportDrawing.HiddenStroke(
                        depth: depth, stroke: ViewportDrawing.Stroke(width: 1, color: SIMD4(0.5, 0.5, 0.6, 0.5), dash: [6, 4]), depthBias: 0.02, fade: 0.5, fadeDepth: 4)
                    let pencil = ViewportDrawing.Pencil(passes: 2, overshoot: 4, wobble: 1.2, pressure: 0.75, paperGrain: 0.2)
                    return WorkloadDescriptor(label: "Viewport.draftingLines", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [depth, segments.buffer]) {
                        frame, graph throws(RenderingError) in
                        try drawing.draftingLines(segments, camera: frame == 0 ? camA : camB, stroke: stroke, to: surfaces.output, into: &graph, hiddenStyle: hidden, pencilStyle: pencil, load: .clear)
                    }
                }
            }

            SplatRow.all.forEach { row in
                registerMetalWorkload("ViewportSplats.draw", tags: ["splats": "\(row.count)", "harmonics": row.label, "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let library = try EffectLibrary.pipelineLibrary(on: surfaces.device)
                    let splatsRenderer = try await ViewportSplats.prepare(using: library, format: surfaces.output.pixelFormat)
                    let (splats, harmonics) = try makeGaussians(count: row.count, degree: row.degree, device: surfaces.device)
                    let positions = try worldPositionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                    let camA = try defaultViewportCamera(width: resolution.width, height: resolution.height, shift: 0)
                    let camB = try defaultViewportCamera(width: resolution.width, height: resolution.height, shift: 0.08)
                    let depth = try await prepareOnGPU(on: surfaces.device, label: "SceneDepth") { graph throws(RenderingError) in try ViewportSurfaces.depth(of: positions, camera: camA, into: &graph) }
                    return WorkloadDescriptor(label: "Viewport.splats", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [depth, splats.buffer, harmonics.buffer]) {
                        frame, graph throws(RenderingError) in
                        try splatsRenderer.draw(
                            splats, harmonics: harmonics, degree: row.degree, camera: frame == 0 ? camA : camB, depth: depth, supportSigma: 3, minimumPixelVariance: 0.3,
                            to: surfaces.output, into: &graph, load: .clear)
                    }
                }
            }

            VisibilityPass.all.forEach { name, tags, pass in
                registerMetalWorkload("ViewportVisibility.\(name)", tags: tags.merging(["resolution": resolution.label]) { _, newest in newest }) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let visibility = try await ViewportVisibility.prepare(using: EffectLibrary.pipelineLibrary(on: surfaces.device))
                    let positionsA = try worldPositionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                    let positionsB = try worldPositionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                    let normalsA = try worldNormalTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                    let normalsB = try worldNormalTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                    let intermediate = try makeTexture(device: surfaces.device, width: resolution.width, height: resolution.height, usage: [.shaderRead, .shaderWrite])
                    let camera = try defaultViewportCamera(width: resolution.width, height: resolution.height)
                    let ground = try defaultViewportPlane()
                    let session = ComputeEffectSession(device: surfaces.device)
                    let (depthA, depthB, colorPyramid, sceneA, sceneB) = try await prepareOnGPU(on: surfaces.device, label: "VisibilityPyramids") { graph throws(RenderingError) in
                        try (
                            visibility.buildDepthPyramid(positions: positionsA, camera: camera, into: &graph), visibility.buildDepthPyramid(positions: positionsB, camera: camera, into: &graph),
                            PlatformImagePass.imagePyramid(source: surfaces.naturalA, levels: reflectionLevels, session: session, into: &graph),
                            ViewportSurfaces.depth(of: positionsA, camera: camera, into: &graph), ViewportSurfaces.depth(of: positionsB, camera: camera, into: &graph)
                        )
                    }
                    return WorkloadDescriptor(
                        label: "Viewport.\(name)", outputTexture: surfaces.output,
                        trackedAllocations: surfaces.allocations + [positionsA, positionsB, normalsA, normalsB, intermediate, depthA, depthB, colorPyramid, sceneA, sceneB]
                    ) { frame, graph throws(RenderingError) in
                        let view = VisibilityFrame(
                            visibility: visibility, surface: ViewportSurfaces(worldPosition: frame == 0 ? positionsA : positionsB, worldNormal: frame == 0 ? normalsA : normalsB),
                            depth: frame == 0 ? sceneA : sceneB, selected: frame == 0 ? positionsB : positionsA, color: frame == 0 ? surfaces.naturalA : surfaces.naturalB,
                            history: .resting(color: frame == 0 ? positionsB : positionsA, positions: frame == 0 ? positionsB : positionsA, accumulatedSamples: 3),
                            camera: camera, ground: ground, depthPyramid: frame == 0 ? depthA : depthB, colorPyramid: colorPyramid, intermediate: intermediate, sequence: UInt32(frame))
                        try pass.encode(view, to: surfaces.output, into: &graph)
                    }
                }
            }

            StylePass.all.forEach { name, tags, pass in
                registerMetalWorkload("ViewportSurfaceStyle.\(name)", tags: tags.merging(["resolution": resolution.label]) { _, newest in newest }) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let style = try await ViewportSurfaceStyle.prepare(using: EffectLibrary.pipelineLibrary(on: surfaces.device))
                    let positionsA = try worldPositionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                    let positionsB = try worldPositionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                    let normalsA = try worldNormalTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                    let normalsB = try worldNormalTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                    let scalarA = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                    let scalarB = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                    let labels = try signedDistanceMaskTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                    let sphere = try naturalTexture(device: surfaces.device, width: 256, height: 256, frame: 0)
                    let ramp = try makeRampTexture(device: surfaces.device)
                    let camera = try defaultViewportCamera(width: resolution.width, height: resolution.height)
                    let plane = try defaultViewportPlane()
                    return WorkloadDescriptor(
                        label: "Viewport.\(name)", outputTexture: surfaces.output,
                        trackedAllocations: surfaces.allocations + [positionsA, positionsB, normalsA, normalsB, scalarA, scalarB, labels, sphere, ramp]
                    ) { frame, graph throws(RenderingError) in
                        let view = StyleFrame(
                            style: style, surface: ViewportSurfaces(worldPosition: frame == 0 ? positionsA : positionsB, worldNormal: frame == 0 ? normalsA : normalsB),
                            shade: frame == 0 ? surfaces.naturalA : surfaces.naturalB, scalar: frame == 0 ? scalarA : scalarB, labels: labels, sphere: sphere, ramp: ramp, camera: camera, plane: plane,
                            rotation: Float(frame) * 0.4)
                        try pass.encode(view, to: surfaces.output, into: &graph)
                    }
                }
            }

            ViewportMeshMode.allCases.forEach { mode in
                [512, 4_096].forEach { triangles in
                    registerMetalWorkload("ViewportDrawing.\(mode.rawValue)", tags: ["triangles": "\(triangles)", "resolution": resolution.label]) { () async throws(RenderingError) in
                        let surfaces = try sharedSurfaces(resolution)
                        let drawing = try await ViewportDrawing.prepare(using: EffectLibrary.pipelineLibrary(on: surfaces.device), format: surfaces.output.pixelFormat)
                        let mesh = try makeMeshVertices(triangles: triangles, device: surfaces.device)
                        let positions = try worldPositionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                        let cameraA = try defaultViewportCamera(width: resolution.width, height: resolution.height)
                        let cameraB = try defaultViewportCamera(width: resolution.width, height: resolution.height, shift: 0.1)
                        let plane = try defaultViewportPlane()
                        let depth = try await prepareOnGPU(on: surfaces.device, label: "SceneDepth") { graph throws(RenderingError) in try ViewportSurfaces.depth(of: positions, camera: cameraA, into: &graph) }
                        let section = ViewportDrawing.SectionMaterial(color: SIMD4(0.85, 0.35, 0.25, 1), ink: SIMD4(0.1, 0.1, 0.12, 1), spacing: 8, angle: 0.785, hatchWidth: 1.5, cutWidth: 2)
                        return WorkloadDescriptor(label: "Viewport.\(mode.rawValue)", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [positions, depth, mesh.buffer]) {
                            frame, graph throws(RenderingError) in
                            try mode.encode(using: drawing, mesh: mesh, camera: frame == 0 ? cameraA : cameraB, plane: plane, positions: positions, depth: depth, section: section, to: surfaces.output, into: &graph)
                        }
                    }
                }
            }
        }
    }
}
