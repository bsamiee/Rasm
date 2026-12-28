internal import CoreGraphics
internal import Darwin
internal import Effects
internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import ReconstructionLayout
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import Vector
internal import VectorLayout
internal import Viewport
internal import ViewportLayout
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let ground = ModelPlane(origin: SIMD3(0, -1, -4), normal: SIMD3(0, 1, 0), across: SIMD3(1, 0, 0))
private let ink = SIMD4<Float>(0.1, 0.1, 0.12, 1)
private let side = 64

private func boxes(on device: any MTLDevice) async throws(RenderingError) -> ModelScene {
    let faces: [[UInt32]] = [[0, 2, 3, 1], [4, 5, 7, 6], [0, 1, 5, 4], [2, 6, 7, 3], [0, 4, 6, 2], [1, 3, 7, 5]]
    let ends: [Float] = [0, 0.5]
    let corners = ends.flatMap { z in ends.flatMap { y in ends.map { x in SIMD3<Float>(0.25 + x, 0.25 + y, z) } } }
    let mesh = try await SurfaceMesh(positions: .single(corners), triangles: faces.flatMap { face in [0, 1, 2, 0, 2, 3].map { corner in face[corner] } }, on: device)
    let objects = (0..<(side * side)).map { index in
        var place = matrix_identity_double4x4
        place.columns.3 = SIMD4(Double(index % side), Double(index / side), 0, 1)
        return ModelObject(id: index, mesh: mesh, transform: place, materials: [index % 12], cutMaterial: 12)
    }
    let materials = (0..<12).map { index in ModelMaterial(id: index, color: SIMD4(Float(index) / 11, 0.6, 1 - Float(index) / 11, 0.5)) }
    return ModelScene(objects, materials: materials + [ModelMaterial(id: 12)])
}

private func tubes(_ count: Int) -> [SurfaceTube] {
    var random = SeededGenerator(seed: UInt64(count))
    return (0..<count).map { _ in
        let start = SIMD4<Float>(.random(in: 4..<60, using: &random), .random(in: 4..<60, using: &random), 0, 0.3)
        let way = SIMD4<Float>(SIMD3.random(in: -4..<4, using: &random), 0)
        let bend = SIMD4<Float>(0, 2, 0, 0.1)
        return SurfaceTube(start: start, startHandle: start + 0.33 * way + bend, endHandle: start + 0.66 * way - bend, end: start + way)
    }
}

extension Stage {
    fileprivate func surface(_ distance: (SIMD2<Float>) -> Float = Stage.hills, _ normal: (SIMD2<Float>) -> SIMD3<Float> = Stage.normal) async throws(any Error) -> SurfacePicture {
        let normals = try await picture(.rgba32) { place in SIMD4(normal(place), 1) }
        return SurfacePicture(points: .depths(try await depths(distance)), normals: normals, color: photographs[0], camera: try camera())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Workload {
    private static func surface(_ regime: String, _ draw: @escaping @Sendable (_ surface: SurfacePicture, _ stage: Stage, _ step: Int, _ graph: inout PassGraph) throws(RenderingError) -> Void) -> Self
    {
        Self("SurfacePicture", regime) { stage in
            let surface = try await stage.surface()
            return { step, graph throws(RenderingError) in try draw(surface, stage, step, &graph) }
        }.shows(light: 1e-4...3, detail: 1e-6...4, changed: 0.9...1)
    }

    private static func model(
        _ regime: String, _ style: ModelStyle, of scene: @escaping @Sendable (Stage) async throws(any Error) -> ModelScene = { stage in try await boxes(on: stage.device) }
    ) -> Self {
        Self("ModelScene", regime) { stage in
            let (scene, session) = (try await scene(stage), ComputeEffectSession(device: stage.device))
            let poses = [32, 32.25].compactMap { across in CameraPose(eye: SIMD3(across, 32, 10), target: SIMD3(across, 32, 0), up: SIMD3(0, 1, 0), lens: .parallel(height: Double(side))) }
            return { step, graph throws(RenderingError) in
                let textures = EffectTextures(destination: stage.output, session: session)
                try scene.encode(style, from: poses[step % 2], into: textures, in: EffectFrame(covering: stage.output), graph: &graph)
            }
        }.with { model in model.size = SIMD2(1_024, 1_024) }.shows(light: 0.01...2, detail: 0.01...2, changed: 0.2...1)
    }

    // --- [WORKLOADS]

    @ListBuilder<Workload> static var models: [Self] {
        let section = ModelSection([ModelPlane(origin: SIMD3(0, 0, 0.25), normal: SIMD3(0, 0, 1)), ModelPlane(origin: SIMD3(0, 48.75, 0), normal: SIMD3(0, 1, 0))].compactMap(\.self))
        let suns = (0..<16).map { hour in SurfaceExposure.Sun(toward: SIMD3(0.5 - Double(hour) / 15, 0.4, 0.7), light: 0.375) }
        model("4096-boxes", ModelStyle()).with { boxes in boxes.costs = [.timed, .instructions] }
        model("4096-boxes-cut", ModelStyle(surface: .plain, section: section))
        model("4096-boxes-as-xray", ModelStyle(layers: [.xray]))
        model("4096-boxes-as-glass", ModelStyle(layers: [.glass]))
        model("16-suns-over-boxes", ModelStyle(surface: .exposed(SurfaceExposure(.suns(suns)), ColorScale(0...6, colors: heat), pace: 16)))
        model("8-sky-rays-over-boxes", ModelStyle(surface: .exposed(SurfaceExposure(.sky(rays: 8, contrast: 0.6)), ColorScale(0...1, colors: heat), pace: 16)))
        model("512-tubes", ModelStyle()) { stage in ModelScene([ModelObject(id: 0, mesh: try await SurfaceMesh(tubes: tubes(512), on: stage.device))]) }
        Self("ModelLines", "4096-segments-in-pencil") { stage in
            var random = SeededGenerator(seed: 4_096)
            let ends = (0..<4_096).flatMap { _ -> [SIMD3<Float>] in
                let (place, way) = (SIMD3<Float>.random(in: -1..<1, using: &random), SIMD3<Float>.random(in: -1..<1, using: &random))
                let start = SIMD3<Float>(0, 0, -4) + SIMD3<Float>(2, 1.5, 1) * place
                return [start, start + 0.6 * way]
            }
            let mesh = try await SurfaceMesh(positions: .single(ends), triangles: [], lines: (0..<4_096).map { line in SIMD2(UInt32(2 * line), UInt32(2 * line + 1)) }, on: stage.device)
            let (scene, session) = (ModelScene([ModelObject(id: 1, mesh: mesh)]), ComputeEffectSession(device: stage.device))
            let surface = try await stage.surface()
            var fading = vector_sketch.pencil
            (fading.fading, fading.fading_reach) = (0.5, 4)
            let pen = ModelPen(
                .boundary, visible: ModelPen.Stroke(width: 2, ink: .color(SIMD4(0.95, 0.95, 0.98, 1)), sketch: .pencil),
                hidden: ModelPen.Stroke(ink: .color(SIMD4(0.5, 0.5, 0.6, 0.5)), style: VectorStrokeStyle(dashes: [6, 4], space: .pixels), sketch: fading))
            return { _, graph throws(RenderingError) in
                try graph.encode(.render(into: stage.output, load: .clear))
                try surface.encode(ModelLines([pen]), of: scene, into: stage.output, session: session, graph: &graph)
            }
        }.shows(light: 0.001...1.5, detail: 0.001...3, changed: 0.9...1)
        Self("ModelCloud", "16384-splats-of-degree-3") { stage in
            var random = SeededGenerator(seed: 16_384)
            let splats = (0..<16_384).map { _ in
                let place = SIMD3<Float>(1.8, 1.2, 1) * SIMD3<Float>.random(in: -1..<1, using: &random)
                return SplatCloud.Splat(center: SIMD3<Float>(0, 0, -4.5) + place, opacity: 0.75, axes: simd_float3x3(diagonal: SIMD3(repeating: 0.08)))
            }
            let harmonics = (0..<(16 * splats.count)).map { index in SplatCloud.Harmonic(index % 16 == 0 ? SIMD3<Float>.random(in: 0.3..<0.9, using: &random) : SIMD3(0.05, -0.04, 0.03)) }
            let (cloud, surface) = (ModelCloud(try SplatCloud(splats, harmonics: harmonics, degree: .cubic, on: stage.device)), try await stage.surface())
            return { _, graph throws(RenderingError) in try graph.encode(surface.splatted(cloud, into: stage.output, graph: &graph)) }
        }.shows(light: 0.005...2.5, detail: 0.001...3, changed: 0.9...1)
    }

    // --- [SURFACES]

    @ListBuilder<Workload> static var surfaces: [Self] {
        surface("occluded-4-steps") { surface, stage, _, graph throws(RenderingError) in
            var record = viewport_occlusion.standard
            (record.occlusion.slices, record.occlusion.steps) = (3, 4)
            try graph.encode(.plan(surface.occluded(record, writing: [.picture: stage.output])))
        }
        surface("shadowed-8-steps") { surface, stage, _, graph throws(RenderingError) in
            var record = viewport_shadow.contact
            record.contact.steps = 8
            try graph.encode(.plan(surface.shadowed(by: SurfaceShadow(toward: SIMD3(0.4, 0.7, 0.5), record: record), into: stage.output)))
        }
        Self("SurfacePicture", "bounced-over-frames") { stage in
            let (surface, stream) = (try await stage.surface(), Pass.Plan.Stream())
            return { step, graph throws(RenderingError) in
                var record = viewport_occlusion.standard
                (record.occlusion.radius, record.occlusion.frame) = (1.2, UInt32(step))
                try graph.encode(surface.bounced(stage.photographs[step % 2], by: record, into: stage.output, following: stream, graph: &graph))
            }
        }.with { bounced in bounced.costs = [.timed, .counted] }.shows(light: 1e-7...1, detail: 1e-7...1, changed: 0.9...1)
        Self("SurfacePicture", "relieved-at-an-edge") { stage in
            let surface = SurfacePicture(points: .depths(try await stage.depths { place in place.x < 0.5 ? 2 : 4 }), camera: try stage.camera())
            return { step, graph throws(RenderingError) in try graph.encode(.plan(surface.relieved(.edged, over: stage.photographs[step % 2], into: stage.output))) }
        }.shows(light: 0.99...1, detail: 0.99...1.01, changed: 0.001...0.02)
        Self("SurfacePicture", "outlined-behind") { stage in
            let (surface, part) = (try await stage.surface(), try await stage.surface { place in Stage.hills(place + SIMD2(0.07, 0)) })
            var record = viewport_marks.hidden
            (record.outline, record.outline_width) = (ink, 3)
            let marks = SurfaceMarks(SurfaceMarks.Row.dots(diameter: 0.7, ink: ink), record: record, tone: .measured(.hidden(behind: surface.points)))
            return { _, graph throws(RenderingError) in try graph.encode(part.inked(marks, into: stage.output, graph: &graph)) }
        }.shows(light: 1e-5...2, detail: 1e-6...4, changed: 0.9...1)
        Self("SurfacePicture", "mirrored-32-steps") { stage in
            let floor = { @Sendable (place: SIMD2<Float>) in place.y > 0.5 ? Float(3).squareRoot() / (2 * place.y - 1) : .infinity }
            let surface = try await stage.surface { place in
                min(floor(place), Stage.hills(place))
            } _: { place in
                floor(place) < Stage.hills(place) ? SIMD3(0, 1, 0) : Stage.normal(place)
            }
            var record = viewport_reflection.ground
            (record.steps, record.reflectance, record.tolerance) = (32, 0.75, 0.35)
            let reflection = SurfaceReflection(plane: ground, record: record)
            return { step, graph throws(RenderingError) in try graph.encode(.plan(surface.mirrored(reflection, over: stage.photographs[step % 2], into: stage.output))) }
        }.shows(light: 0.001...0.5, detail: 0.001...1, changed: 0.9...1)

        // --- [STYLES]

        surface("hatched") { surface, stage, step, graph throws(RenderingError) in
            let rows = SurfaceMarks.Row.hatch(angle: .radians(0.5), wander: 0.2, width: 0.86, crossingFrom: 0.45, over: 0.2, ink: ink)
            try graph.encode(surface.inked(SurfaceMarks(rows), toned: stage.photographs[step % 2], into: stage.output, graph: &graph))
        }
        surface("dotted") { surface, stage, step, graph throws(RenderingError) in
            try graph.encode(surface.inked(SurfaceMarks(SurfaceMarks.Row.dots(angle: .radians(0.5), diameter: 1, ink: ink)), toned: stage.photographs[step % 2], into: stage.output, graph: &graph))
        }
        surface("ruled-by-a-grid") { surface, stage, _, graph throws(RenderingError) in
            let rows = SurfaceMarks.Row.grid(
                every: 10, minor: SIMD4(0.4, 0.4, 0.45, 0.4), heavy: SIMD4(0.6, 0.6, 0.7, 0.7), horizontal: SIMD4(0.9, 0.2, 0.2, 1), vertical: SIMD4(0.2, 0.85, 0.3, 1), width: 1, heavyWidth: 1.4)
            var record = viewport_marks.grid
            record.reach = 30
            try graph.encode(surface.inked(SurfaceMarks(rows, record: record, plane: ground, tone: .full), into: stage.output, graph: &graph))
        }
        let tones: KeyValuePairs<String, viewport_tone_table> = ["captured": .captured, "lit": .lit]
        tones.map { name, record in
            Self("SurfacePicture", "toned-by-a-\(name)-table") { stage in
                let table = try await stage.picture(.rgba32, SIMD2(256, 256)) { place in SIMD4(place.x, place.y, 0.5, 1) }
                let surface = try await stage.surface()
                return { _, graph throws(RenderingError) in try surface.encode(.toned(SurfaceTones(record: record, table: table)), into: stage.output, graph: &graph) }
            }.shows(light: 0.05...3, detail: 0.005...3, changed: 0.9...1)
        }
        let measures: KeyValuePairs<String, (measure: SurfaceMeasure, colors: ColorScale)> = [
            "slope": (.angle(from: SIMD3(0, 1, 0)), ColorScale(0...(.pi), colors: heat)), "aspect": (.heading(around: SIMD3(0, 1, 0), from: SIMD3(0, 0, -1)), ColorScale(0...(2 * .pi), colors: heat)),
            "reflected-lines": (.reflection(along: SIMD3(0, 1, 0)), .reflectionLines())
        ]
        measures.map { name, row in
            surface("measured-as-\(name)") { surface, stage, _, graph throws(RenderingError) in try surface.encode(.measured(row.measure, row.colors), into: stage.output, graph: &graph) }
        }
        let maps: KeyValuePairs<String, viewport_texture_map> = ["color": .color, "normal": .normal]
        maps.map { name, map in
            Self("SurfacePicture", "textured-with-\(name)") { stage in
                let tile = try await stage.picture(.rgba16, SIMD2(256, 256)) { place in SIMD4<Float16>(SIMD4(0.5 * (Stage.normal(place) + 1), 1)) }
                let (surface, texture) = (try await stage.surface(), SurfaceTexture(tile, version: 1, map: map, tile: 0.5, turn: .degrees(15), shifting: 0.8))
                return { _, graph throws(RenderingError) in try surface.textured([texture], graph: &graph).encode(map == .color ? .plain : .headlit(), into: stage.output, graph: &graph) }
            }.shows(light: 0.1...3, detail: 1e-4...3, changed: 0.9...1)
        }

        // --- [MAPS]

        Self("ColorScale", "contours-around-labels") { stage in
            let (values, labels) = (try await stage.waves(), try await stage.disc { distance in SIMD4(Float16(distance), 0, 0, 1) })
            let colors = ColorScale(0...1, colors: heat).contoured(every: 0.08)
            return { _, graph throws(RenderingError) in try graph.encode(colors.pass(values, around: labels, into: stage.output)) }
        }.shows(light: 0.05...2.5, detail: 1e-3...3, changed: 0.8...1)
        Self("SurfaceTerrain", "hill-shaded-by-3-lamps") { stage in
            let (heights, plane) = (try await stage.waves(), ModelPlane(origin: .zero, normal: SIMD3(0, 0, 1), across: SIMD3(1, 0, 0)))
            let colors = ColorScale(0...(.pi / 2), colors: heat)
            let lamps: [(toward: SIMD3<Double>, weight: Float)] = [(SIMD3(0.6, 0.5, 0.9), 0.6), (SIMD3(-0.5, 0.4, 0.8), 0.25), (SIMD3(0.1, -0.7, 0.7), 0.15)]
            return { _, graph throws(RenderingError) in
                let terrain = plane.map { plane in SurfaceTerrain(heights, plane: plane, cell: .one, rise: 2.5) }
                try terrain?.surface(width: 1_920, height: 1_080, graph: &graph).encode(.measured(.angle(from: SIMD3(0, 0, 1)), colors, under: .hill(lamps)), into: stage.output, graph: &graph)
            }
        }.shows(light: 0.02...2.5, detail: 1e-5...2, changed: 0.8...1)
        Self.passes("Renderer", "4-passes-timed") { stage in
            let (values, colors) = (try await stage.waves(), ColorScale(0...1, colors: heat).contoured(every: 0.1))
            return { _ throws(RenderingError) in try (0..<4).map { _ throws(RenderingError) in try colors.pass(values, into: stage.output) } }
        }.with { timed in timed.timesPasses = true }.shows(light: 0.05...2.5, detail: 1e-3...3, changed: 0.8...1)
        let reductions: KeyValuePairs<String, PyramidReduction> = ["mean": .average, "least": .minimum]
        reductions.map { name, reduction in
            Self("ComputeEffectSession", "5-levels-of-the-\(name)") { stage in
                let session = ComputeEffectSession(device: stage.device)
                return { step, graph throws(RenderingError) in
                    let pyramid = try session.pyramid(of: stage.photographs[step % 2], levels: 5, reduction: reduction, into: &graph)
                    let last = try MipPyramid(pyramid).levels[4]
                    try graph.encode(ImagePresentation(blend: .disabled).passes(last, into: stage.output))
                }
            }.shows(light: 0.2...1.03, detail: 0.001...0.3, changed: 0.8...1)
        }
        Self("Frame_history", "motion-of-10-objects") { stage in
            let identifiers = try await stage.picture(.r32UInt) { place in UInt32(8 * place.x) + 1 }
            let reactive = try stage.device.texture(.r16Float, stage.size.x, stage.size.y, storage: .private)
            let view = try Frame_motion(stage.camera(), after: stage.camera(moved: 0.04), covering: stage.output)
            let objects = (UInt32(0)..<10).map { number in Object_motion(number..<number + 1, previousFromCurrent: matrix_identity_float4x4, reactivity: 0.25) }
            let depths = try await stage.depths()
            return { _, graph throws(RenderingError) in
                try graph.encode(
                    .plan(Frame_history.live.plan(seeing: view, reading: [.depth: depths, .identifiers: identifiers], moved: objects, writing: [.motion: stage.output, .reactive: reactive])))
            }
        }.shows(light: -60...60, detail: 1e-3...50, changed: 0.9...1)
    }
}
