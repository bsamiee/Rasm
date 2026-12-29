internal import BenchmarkSupport
internal import Containers
internal import Darwin
internal import Effects
internal import EffectsLayout
internal import Fixtures
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
internal import ReconstructionLayout
internal import Rendering
internal import Vector
internal import VectorLayout
internal import Viewport
internal import ViewportLayout
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let ground = ViewportPlane(origin: SIMD3(0, -1, -4), normal: SIMD3(0, 1, 0), across: SIMD3(1, 0, 0)) ?? .ground
private let ink = SIMD4<Float>(0.1, 0.1, 0.12, 1)
private let side = 16
private let up = packed_float3(x: 0, y: 1, z: 0)

extension Stage {
    fileprivate func surface(_ distance: (SIMD2<Float>) -> Float = Stage.hills, _ normal: (SIMD2<Float>) -> SIMD3<Float> = Stage.normal) async throws(any Error) -> ViewportSurfaces {
        let normals = try await picture(.rgba32) { place in SIMD4(normal(place), 1) }
        return ViewportSurfaces(points: .depths(try await depths(distance)), normals: normals, color: photograph(at: 0), camera: try camera())
    }

    fileprivate func boxes() throws(RenderingError) -> [ViewportMesh] {
        let faces: [[UInt32]] = [[0, 2, 3, 1], [4, 5, 7, 6], [0, 1, 5, 4], [2, 6, 7, 3], [0, 4, 6, 2], [1, 3, 7, 5]]
        let corners = BoundingBox(minimum: SIMD3(repeating: -0.1), maximum: SIMD3(repeating: 0.1)).corners.map { corner in SIMD3<Float>(corner) }
        let box: [UInt32] = faces.flatMap { face in [0, 1, 2, 0, 2, 3].map { corner in face[corner] } }
        let places = (0..<(side * side)).map { index -> SIMD3<Float> in
            let (column, row) = (index % side - side / 2, index / side - side / 2)
            return SIMD3<Float>(Float(column), Float(row), -10) / 3
        }
        let colors = places.flatMap { place -> [SIMD4<Float>] in
            let warm: Float = place.x / 6
            return [SIMD4<Float>](repeating: SIMD4(0.5 + warm, 0.6, 0.5 - warm, 0.5), count: corners.count)
        }
        let mesh = try ViewportMesh(
            positions: places.flatMap { place in corners.map { corner in place + corner } },
            triangles: places.indices.flatMap { index in box.map { corner in UInt32(corners.count * index) + corner } }, colors: colors,
            parts: places.indices.flatMap { index in repeatElement(UInt32(index), count: box.count / 3) }, on: device)
        return [mesh]
    }

    fileprivate func tubes(_ count: Int) throws(RenderingError) -> [ViewportMesh] {
        var random = SeededGenerator(seed: UInt64(count))
        let tubes = (0..<count).map { _ in
            let start = SIMD4<Float>(.random(in: -2..<2, using: &random), .random(in: -1.5..<1.5, using: &random), -4, 0.03)
            let end = start + SIMD4<Float>(SIMD3.random(in: -0.4..<0.4, using: &random), 0)
            let bend = SIMD4<Float>(0, 0.2, 0, 0.01)
            return CubicTube(start: start, startHandle: simd_mix(start, end, SIMD4(repeating: 0.33)) + bend, endHandle: simd_mix(start, end, SIMD4(repeating: 0.66)) - bend, end: end)
        }
        return [try ViewportMesh(tubes: tubes, on: device)]
    }

    fileprivate func shade() async throws(any Error) -> ViewportAcceleration {
        let corners: [SIMD3<Float>] = [SIMD3(-2, -1, -4), SIMD3(2, -1, -4), SIMD3(0, 2, -4), SIMD3(-1.5, -0.5, -2.5), SIMD3(1.5, -0.5, -2.5), SIMD3(0, 1.5, -2.5)]
        let vertices = try device.buffer(corners)
        let triangles = MTL4AccelerationStructureTriangleGeometryDescriptor()
        triangles.vertexBuffer = MTL4BufferRange(bufferAddress: vertices.gpuAddress, length: UInt64(vertices.length))
        (triangles.vertexFormat, triangles.vertexStride, triangles.triangleCount) = (.float3, MemoryLayout<SIMD3<Float>>.stride, corners.count / 3)
        let shape = MTL4PrimitiveAccelerationStructureDescriptor()
        shape.geometryDescriptors = [triangles]
        let built = try await renderer.buildAccelerationStructure(shape, reading: [vertices])
        let instance = MTLIndirectAccelerationStructureInstanceDescriptor(
            transformationMatrix: MTLPackedFloat4x3(columns: (MTLPackedFloat3Make(1, 0, 0), MTLPackedFloat3Make(0, 1, 0), MTLPackedFloat3Make(0, 0, 1), MTLPackedFloat3Make(0, 0, 0))),
            options: .opaque, mask: 0xFF, intersectionFunctionTableOffset: 0, userID: 0, accelerationStructureID: built.gpuResourceID)
        let instances = try device.buffer([instance])
        let scene = MTL4InstanceAccelerationStructureDescriptor()
        scene.instanceDescriptorBuffer = MTL4BufferRange(bufferAddress: instances.gpuAddress, length: UInt64(instances.length))
        (scene.instanceCount, scene.instanceDescriptorStride) = (1, MemoryLayout<MTLIndirectAccelerationStructureInstanceDescriptor>.stride)
        return ViewportAcceleration(try await renderer.buildAccelerationStructure(scene, reading: [instances, built]), dependencies: [built, vertices, instances])
    }
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

extension Workload {
    private static func surface(
        _ regime: String, _ draw: @escaping @Sendable (_ surface: ViewportSurfaces, _ stage: Stage, _ step: Int, _ graph: inout PassGraph) throws(RenderingError) -> Void
    ) -> Self {
        Self(ViewportSurfaces.self, regime) { stage in
            let surface = try await stage.surface()
            return { step, graph throws(RenderingError) in try draw(surface, stage, step, &graph) }
        }.shows(light: 1e-4...3, detail: 1e-6...4, changed: 0.9...1)
    }

    private static func mesh(
        _ regime: String, of meshes: @escaping @Sendable (Stage) throws(RenderingError) -> [ViewportMesh],
        _ draw: @escaping @Sendable (_ meshes: [ViewportMesh], _ camera: Camera, _ stage: Stage, _ graph: inout PassGraph) throws(RenderingError) -> Void
    ) -> Self {
        Self(ViewportMesh.self, regime) { stage in
            let (meshes, cameras) = (try meshes(stage), [try stage.camera(), try stage.camera(moved: 0.08)])
            return { step, graph throws(RenderingError) in
                try graph.encode(.render(into: stage.output, load: .clear))
                try draw(meshes, cameras[step % cameras.count], stage, &graph)
            }
        }.shows(light: 1e-3...2, detail: 1e-3...3, changed: 0.2...1)
    }

    private static func daylight(
        _ regime: String,
        _ draw: @escaping @Sendable (_ surface: ViewportSurfaces, _ scene: ViewportAcceleration, _ total: any MTLTexture, _ values: any MTLTexture, _ step: Int) throws(RenderingError) -> Pass
    ) -> Self {
        Self(ViewportAcceleration.self, regime) { stage in
            let (surface, scene, total) = (try await stage.surface(), try await stage.shade(), try stage.device.texture(.rg32Float, stage.size.x, stage.size.y, storage: .private))
            return { step, graph throws(RenderingError) in try graph.encode([try draw(surface, scene, total, stage.output, step)]) }
        }.shows(light: 1e-4...30, detail: 0...30, changed: 0.5...1)
    }

    // --- [WORKLOADS]

    @ListBuilder<Workload> static var surfaces: [Self] {
        let section = ViewportSection([ViewportPlane(origin: SIMD3(0, 0, -3.3), normal: SIMD3(0, 0, 1), across: SIMD3(1, 0, 0))].compactMap(\.self))
        mesh(
            "\(side * side)-boxes-hatched-where-cut", of: { stage throws(RenderingError) in try stage.boxes() },
            { boxes, camera, stage, graph throws(RenderingError) in try graph.encode(ViewportSurfaces.capped(boxes, cut: section, from: camera, into: stage.output, graph: &graph)) })
        let layers: KeyValuePairs<String, viewport_layers> = ["xray": .xray, "glass": .glass]
        layers.map { name, layers in
            Self(ViewportMesh.self, "\(side * side)-boxes-as-\(name)") { stage in
                let (boxes, surface) = (try stage.boxes(), try await stage.surface())
                return { step, graph throws(RenderingError) in
                    try graph.encode(ImagePresentation.copy(stage.photograph(at: step), into: stage.output))
                    try graph.encode(.plan(surface.layered(boxes, as: layers, over: stage.output, graph: &graph)))
                }
            }.shows(light: 0.1...2, detail: 0.1...3, changed: 0.05...1)
        }
        mesh(
            "512-tubes", of: { stage throws(RenderingError) in try stage.tubes(512) },
            { tubes, camera, stage, graph throws(RenderingError) in
                let drawn = try ViewportSurfaces(of: tubes, from: camera, width: stage.size.x, height: stage.size.y, graph: &graph)
                try graph.encode(.plan(drawn.toned(.captured, into: stage.output)))
            })
        let segments = 4_096
        Self(ViewportLines.self, "\(segments)-segments-in-pencil") { stage in
            var random = SeededGenerator(seed: UInt64(segments))
            let lines = (0..<segments).map { _ -> [SIMD3<Float>] in
                let spread = SIMD3<Float>(2, 1.5, 1) * SIMD3<Float>.random(in: -1..<1, using: &random)
                let start = SIMD3<Float>(0, 0, -4) + spread
                let way = SIMD3<Float>.random(in: -1..<1, using: &random)
                return [start, start + 0.6 * way]
            }
            let (drawn, surface) = (try ViewportLines(lines, on: stage.device), try await stage.surface())
            var fading = vector_sketch.pencil
            (fading.fading, fading.fading_reach) = (0.5, 4)
            let pen = ViewportLines.Pen(width: 2, color: SIMD4(0.95, 0.95, 0.98, 1), sketch: .pencil)
            let hidden = ViewportLines.Pen(color: SIMD4(0.5, 0.5, 0.6, 0.5), style: VectorStrokeStyle(dashes: [6, 4], space: .pixels), sketch: fading)
            return { _, graph throws(RenderingError) in
                try graph.encode(drawn.drafted(by: pen, hidden: hidden, behind: surface.points, from: surface.camera, into: stage.output, load: .clear, graph: &graph))
            }
        }.shows(light: 0.001...1.5, detail: 0.001...3, changed: 0.9...1)
        let (count, degree) = (16_384, 3)
        Self(ViewportSplats.self, "\(count)-splats-of-degree-\(degree)") { stage in
            var random = SeededGenerator(seed: UInt64(count))
            let splats = (0..<count).map { _ in
                let place = SIMD3<Float>(1.8, 1.2, 1) * SIMD3<Float>.random(in: -1..<1, using: &random)
                return effect_splat(center: SIMD3<Float>(0, 0, -4.5) + place, opacity: 0.75, axes: simd_float3x3(diagonal: SIMD3(repeating: 0.08)))
            }
            let terms = (degree + 1) * (degree + 1)
            let harmonics = (0..<(terms * splats.count)).map { index in index.isMultiple(of: terms) ? SIMD3<Float>.random(in: 0.3..<0.9, using: &random) : SIMD3(0.05, -0.04, 0.03) }
            let (cloud, surface) = (try ViewportSplats(splats, harmonics: harmonics, degree: degree, on: stage.device), try await stage.surface())
            return { _, graph throws(RenderingError) in try graph.encode(surface.splatted(cloud, into: stage.output, graph: &graph)) }
        }.shows(light: 0.005...2.5, detail: 0.001...3, changed: 0.9...1)

        // --- [DAYLIGHT]

        daylight("shadow-of-a-wide-sun") { surface, scene, total, values, step throws(RenderingError) in
            let rim: Float = cos(0.02)
            let shadow = viewport_exposure.standard.with { exposure in (exposure.up, exposure.reading, exposure.rim, exposure.sequence) = (up, .share, rim, UInt32(step)) }
            return try surface.sunlight(from: [(toward: SIMD3(0.4, 0.6, 0.7), light: 1)], as: shadow, through: scene, total: total, into: values)
        }
        daylight("16-suns") { surface, scene, total, values, _ throws(RenderingError) in
            let path = (0..<16).map { hour -> (toward: SIMD3<Float>, light: Float) in (toward: SIMD3(0.5 - Float(hour) / 15, 0.7, 0.4), light: 0.375) }
            let hours = viewport_exposure.standard.with { exposure in exposure.up = up }
            return try surface.sunlight(from: path, as: hours, through: scene, total: total, into: values)
        }
        daylight("8-sky-rays") { surface, scene, total, values, step throws(RenderingError) in
            let sky = viewport_exposure.standard.with { exposure in (exposure.up, exposure.reading, exposure.rays, exposure.contrast, exposure.sequence) = (up, .share, 8, 0.6, UInt32(8 * step)) }
            return try surface.skyExposure(as: sky, through: scene, total: total, into: values)
        }

        // --- [SURFACES]

        surface("occluded-4-steps") { surface, stage, _, graph throws(RenderingError) in
            let near = viewport_occlusion.standard.with { record in (record.occlusion.slices, record.occlusion.steps) = (3, 4) }
            try graph.encode(.plan(surface.occluded(near, writing: [.picture: stage.output])))
        }
        surface("shadowed-8-steps") { surface, stage, _, graph throws(RenderingError) in
            let shadow = viewport_shadow.contact.with { record in (record.contact.steps, record.sun, record.up) = (8, packed_float3(x: 0.4, y: 0.7, z: 0.5), packed_float3()) }
            try graph.encode(.plan(surface.shadowed(shadow, into: stage.output)))
        }
        Self(ViewportSurfaces.self, "bounced-over-frames") { stage in
            let (surface, stream) = (try await stage.surface(), Pass.Plan.Stream())
            return { step, graph throws(RenderingError) in
                let wide = viewport_occlusion.standard.with { record in (record.occlusion.radius, record.occlusion.frame) = (1.2, UInt32(step)) }
                try graph.encode(surface.bounced(stage.photograph(at: step), by: wide, into: stage.output, following: stream, graph: &graph))
            }
        }.with { bounced in bounced.costs = [.timed, .counted] }.shows(light: 1e-7...1, detail: 1e-7...1, changed: 0.9...1)
        Self(ViewportSurfaces.self, "relieved-at-an-edge") { stage in
            let surface = ViewportSurfaces(points: .depths(try await stage.depths { place in place.x < 0.5 ? 2 : 4 }), camera: try stage.camera())
            return { step, graph throws(RenderingError) in try graph.encode(.plan(surface.relieved(.edged, over: stage.photograph(at: step), into: stage.output))) }
        }.shows(light: 0.99...1, detail: 0.99...1.01, changed: 0.001...0.02)
        surface("relieved-in-creases") { surface, stage, step, graph throws(RenderingError) in try graph.encode(.plan(surface.relieved(.creased, over: stage.photograph(at: step), into: stage.output)))
        }.shows(light: 0.3...1.5, detail: 0.3...2, changed: 0.05...1)
        Self(ViewportSurfaces.self, "outlined-behind") { stage in
            let (surface, part) = (try await stage.surface(), try await stage.surface { place in Stage.hills(place + SIMD2(0.07, 0)) })
            let marks = viewport_marks.hidden.with { marks in (marks.outline, marks.outline_width) = (ink, 3) }
            return { _, graph throws(RenderingError) in
                try graph.encode(part.ghosted(viewport_mark.dots(diameter: 0.7, ink: ink), as: marks, behind: surface.points, into: stage.output, graph: &graph))
            }
        }.shows(light: 1e-5...2, detail: 1e-6...4, changed: 0.9...1)
        Self(ViewportSurfaces.self, "mirrored-32-steps") { stage in
            let floor = { @Sendable (place: SIMD2<Float>) in place.y > 0.5 ? Float(3).squareRoot() / (2 * place.y - 1) : .infinity }
            let surface = try await stage.surface { place in
                min(floor(place), Stage.hills(place))
            } _: { place in
                floor(place) < Stage.hills(place) ? SIMD3(0, 1, 0) : Stage.normal(place)
            }
            let mirror = viewport_reflection.ground.with { record in (record.steps, record.reflectance, record.tolerance) = (32, 0.75, 0.35) }
            return { step, graph throws(RenderingError) in try graph.encode(.plan(surface.mirrored(mirror, on: ground, over: stage.photograph(at: step), into: stage.output))) }
        }.shows(light: 0.001...0.5, detail: 0.001...1, changed: 0.9...1)

        // --- [STYLES]

        let rows: KeyValuePairs<String, [viewport_mark]> = ["hatched": viewport_mark.hatch(crossingFrom: 0.45, ink: ink), "dotted": viewport_mark.dots(ink: ink)]
        rows.map { name, rows in
            surface(name) { surface, stage, step, graph throws(RenderingError) in try graph.encode(.plan(surface.marked(rows, toned: stage.photograph(at: step), into: stage.output))) }
        }
        surface("ruled-by-a-grid") { surface, stage, _, graph throws(RenderingError) in
            let grid = viewport_marks.grid.with { marks in marks.reach = 30 }
            try graph.encode(.plan(surface.marked(viewport_mark.grid(), as: grid, on: ground, into: stage.output)))
        }
        let tones: KeyValuePairs<String, viewport_tone_table> = ["captured": .captured, "lit": .lit]
        tones.map { name, tones in
            Self(ViewportSurfaces.self, "toned-by-a-\(name)-table") { stage in
                let table = try stage.device.toneTable(from: SIMD3(0.2, 0.35, 0.75), to: SIMD3(0.95, 0.65, 0.3))
                let surface = try await stage.surface()
                return { _, graph throws(RenderingError) in try graph.encode(.plan(surface.toned(tones, by: table, into: stage.output))) }
            }.shows(light: 0.05...3, detail: 0.005...3, changed: 0.9...1)
        }
        let slope = viewport_measure.standard.with { measure in measure.axis = up }
        let aspect = slope.with { measure in (measure.reading, measure.north) = (.heading, packed_float3(x: 0, y: 0, z: -1)) }
        let mirrored = slope.with { measure in measure.reading = .reflection }
        let measures: KeyValuePairs<String, (measure: viewport_measure, colors: ColorScale)> = [
            "slope": (slope, ColorScale(0...(.pi), colors: heat)), "aspect": (aspect, ColorScale(0...(2 * .pi), colors: heat)), "reflected-lines": (mirrored, .reflectionLines())
        ]
        measures.map { name, row in
            surface("measured-as-\(name)") { surface, stage, _, graph throws(RenderingError) in try graph.encode(surface.colored(by: row.measure, in: row.colors, into: stage.output, graph: &graph)) }
        }
        let maps: KeyValuePairs<String, viewport_texture_map> = ["color": .color, "normal": .normal]
        maps.map { name, map in
            Self(ViewportSurfaces.self, "textured-with-\(name)") { stage in
                let tile = try await stage.picture(.rgba16, SIMD2(256, 256)) { place in SIMD4<Float16>(SIMD4(0.5 * (Stage.normal(place) + 1), 1)) }
                let (surface, texture) = (try await stage.surface(), viewport_texture.repeated(every: 0.5, as: map).with { texture in (texture.turn, texture.shifting) = (0.26, 0.8) })
                return { _, graph throws(RenderingError) in try graph.encode(.plan(surface.textured(with: tile, version: 1, as: texture, graph: &graph).toned(.captured, into: stage.output))) }
            }.shows(light: 0.1...3, detail: 1e-4...3, changed: 0.9...1)
        }

        // --- [MAPS]

        Self(ColorScale.self, "contours-around-labels") { stage in
            let (values, labels) = (try await stage.waves(), try await stage.disc { distance in SIMD4(Float16(distance), 0, 0, 1) })
            let colors = ColorScale(0...1, colors: heat).contoured(every: 0.08)
            return { _, graph throws(RenderingError) in try graph.encode(colors.pass(values, around: labels, into: stage.output)) }
        }.shows(light: 0.05...2.5, detail: 1e-3...3, changed: 0.8...1)
        Self(ViewportSurfaces.self, "hill-shaded-by-3-lamps") { stage in
            let (heights, colors) = (try await stage.waves(), ColorScale(0...(.pi / 2), colors: heat))
            let lights: [(toward: SIMD3<Float>, weight: Float)] = [(SIMD3(0.6, 0.5, 0.9), 0.6), (SIMD3(-0.5, 0.4, 0.8), 0.25), (SIMD3(0.1, -0.7, 0.7), 0.15)]
            return { _, graph throws(RenderingError) in
                let ground = try ViewportSurfaces(over: heights, cell: .one, rise: 2.5, width: stage.size.x, height: stage.size.y, graph: &graph)
                try graph.encode(ground.hillshaded(in: colors, by: lights, into: stage.output, graph: &graph))
            }
        }.shows(light: 0.02...2.5, detail: 1e-5...2, changed: 0.8...1)
        Self.passes(Renderer.self, "4-passes-timed") { stage in
            let (values, colors) = (try await stage.waves(), ColorScale(0...1, colors: heat).contoured(every: 0.1))
            return { _ throws(RenderingError) in try (0..<4).map { _ throws(RenderingError) in try colors.pass(values, into: stage.output) } }
        }.with { timed in timed.timesPasses = true }.shows(light: 0.05...2.5, detail: 1e-3...3, changed: 0.8...1)
        let levels = 5
        let reductions: KeyValuePairs<String, imaging_pyramid_reduction> = ["mean": .mean, "least": .least]
        reductions.map { name, reduction in
            Self(ComputeEffectSession.self, "\(levels)-levels-of-the-\(name)") { stage in
                let session = ComputeEffectSession(device: stage.device)
                return { step, graph throws(RenderingError) in
                    let pyramid = try session.pyramid(of: stage.photograph(at: step), levels: levels, reduction: reduction, into: &graph)
                    let last = try MipPyramid(pyramid).levels[levels - 1]
                    try graph.encode(ImagePresentation(blend: .disabled).passes(last, into: stage.output))
                }
            }.shows(light: 0.2...1.03, detail: 0.001...0.3, changed: 0.8...1)
        }
        Self(reconstruction_frame_history.self, "motion-of-10-objects") { stage in
            let identifiers = try await stage.picture(.r32UInt) { place in UInt32(8 * place.x) + 1 }
            let reactive = try stage.device.texture(.r16Float, stage.size.x, stage.size.y, storage: .private)
            let view = try reconstruction_frame_motion(stage.camera(), after: stage.camera(moved: 0.04), covering: stage.output)
            let objects = (UInt32(0)..<10).map { number in reconstruction_object_motion(number..<number + 1, previousFromCurrent: matrix_identity_float4x4, reactivity: 0.25) }
            let depths = try await stage.depths()
            return { _, graph throws(RenderingError) in
                try graph.encode(
                    .plan(
                        reconstruction_frame_history.live.plan(
                            seeing: view, reading: [.depth: depths, .identifiers: identifiers], moved: objects, writing: [.motion: stage.output, .reactive: reactive])))
            }
        }.shows(light: -60...60, detail: 1e-3...50, changed: 0.9...1)
    }
}
