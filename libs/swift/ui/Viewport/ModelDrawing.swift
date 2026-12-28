public import Effects
internal import EffectsLayout
internal import IdentifiedCollections
internal import Imaging
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import Synchronization
internal import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

final class RetainedModel: Sendable {
    struct Surfaces: Equatable, Sendable {
        let numbering: ModelNumbering
        let objects: IdentifiedArrayOf<ModelObject>
        let layers: [SurfaceLayers.Subject]
        let section: ModelSection
        let camera: Camera
    }

    private struct State: Sendable {
        var bodies: ModelBodies?
        var shares: ModelShares?
        var written: (buffer: any MTLBuffer, bodies: ModelBodies)?
        var drawn: (planes: SurfacePlanes, surfaces: Surfaces)?
    }

    let memory = SurfaceMemory()
    let rays: ModelRays
    let light: LitModel
    private let state = Mutex(State())

    init(beside shared: SharedModel) { (rays, light) = (ModelRays(shared.rays), LitModel(shared.light)) }

    func bodies(of scene: ModelScene, from pose: CameraPose, on device: any MTLDevice) throws(RenderingError) -> ModelBodies {
        try state.withLock { held throws(RenderingError) in
            let bodies = try ModelBodies.standing(held.bodies, for: scene, from: pose.origin(keeping: held.bodies?.origin), on: device)
            held.bodies = bodies
            return bodies
        }
    }

    func shares(of bodies: ModelBodies, among layers: [SurfaceLayers.Subject]) -> ModelShares {
        state.withLock { held in
            let shares =
                switch held.shares {
                case let shares? where shares.numbering == bodies.numbering && shares.subjects == layers: shares
                case nil, .some: ModelShares(of: bodies, among: layers)
                }
            held.shares = shares
            return shares
        }
    }

    func write(_ bodies: ModelBodies, on device: any MTLDevice, graph: inout PassGraph) throws(RenderingError) -> any MTLBuffer {
        let stride = MemoryLayout<viewport_body>.stride
        let held = state.withLock(\.written).flatMap { written in written.buffer.length >= bodies.rows.count * stride ? written : nil }
        let buffer =
            switch held {
            case let held?: held.buffer
            case nil: try device.buffer(of: viewport_body.self, count: max(1, bodies.rows.count), label: "Viewport.Bodies")
            }
        switch bodies.rows(changedSince: held?.bodies) {
        case nil: ()
        case let changed?:
            try graph.prepare(
                buffer, onSubmission: { [self] in state.withLock { held in held.written = (buffer, bodies) } },
                { graph throws(RenderingError) in
                    let rows = try graph.scratch.allocate(bodies.rows[changed].span)
                    try graph.encode(.copy(from: rows.buffer, to: buffer, size: rows.byteCount, sourceOffset: rows.offset, targetOffset: changed.lowerBound * stride), label: "Viewport.Bodies")
                })
        }
        return buffer
    }

    func holds(_ surfaces: Surfaces, in planes: SurfacePlanes) -> Bool {
        state.withLock { held in held.drawn.map { drawn in drawn.planes.depth === planes.depth && drawn.surfaces == surfaces } ?? false }
    }

    func hold(_ surfaces: Surfaces, in planes: SurfacePlanes) { state.withLock { held in held.drawn = (planes, surfaces) } }
}

final class SharedModel: Sendable {
    let rays = SharedRays()
    let light = SharedLight()
}

final class ModelTurns: Sendable {
    private final class Turn: Sendable {}

    private let turns = Mutex<[Turn]>([])

    func next(in graph: inout PassGraph) -> Int {
        let known = turns.withLock(\.self)
        let index = known.firstIndex { turn in !graph.isPrepared(turn) } ?? known.count
        let turn = index < known.count ? known[index] : Turn()
        turns.withLock { held in held = index < held.count ? held : held + [turn] }
        graph.onSubmission(of: turn) {}
        return index
    }
}

struct ModelDrawing {
    private let record: viewport_section
    private let isNotched: Bool
    private let rows: Int
    private let shown: [UInt32]
    private let buffer: any MTLBuffer
    private let materials: (any MTLBuffer)?

    init(_ draws: ModelDraws, of bodies: ModelBodies, in buffer: any MTLBuffer, from camera: Camera, cut section: ModelSection, width: Int, height: Int) throws(RenderingError) {
        record = try section.record(in: camera, width: width, height: height)
        isNotched = section.removal == .beyondEveryPlane
        (rows, shown, self.buffer, materials) = (max(1, bodies.rows.count), draws.shown, buffer, bodies.numbering.materials)
    }

    private var reached: [PassResourceUsage] { [materials].compactMap(\.self).map { materials in PassResourceUsage(resource: materials, access: .read(stages: [.vertex, .fragment])) } }

    func surfaces(_ batches: [viewport_batch], into planes: SurfacePlanes) -> Pass.Plan {
        let written: [SurfaceRole: (any MTLTexture)?] = [
            SurfaceRole(viewport_surface_role.positions): planes.positions, SurfaceRole(viewport_surface_role.normals): planes.normals, SurfaceRole(viewport_surface_role.identities): planes.identities,
            SurfaceRole(viewport_surface_role.depths): planes.depth, SurfaceRole(viewport_model_role.colors): planes.colors
        ]
        return Pass.Plan(
            reading: [SurfaceRole(viewport_model_role.bodies): .buffer(buffer, accesses: reached)], writing: written.compactMapValues { texture in texture.map { texture in .texture(texture) } },
            library: SurfacePicture.library
        ) { [record, isNotched, rows, shown] request, storage, size, refusal in
            unsafe shown.withUnsafeBufferPointer { shown in
                unsafe batches.withUnsafeBufferPointer { batches in
                    let model = unsafe viewport_model(
                        section: record, notched: isNotched ? 1 : 0, bodies: UInt32(rows), shown: shown.baseAddress, batches: batches.baseAddress, shown_count: UInt32(shown.count),
                        batch_count: UInt32(batches.count))
                    return unsafe withUnsafePointer(to: model) { model in unsafe viewport_model_plan(model, request, storage, size, refusal) }
                }
            }
        }
    }

    // --- [LAYERS]

    func layers(
        _ layers: [SurfaceLayers], drawn draws: [[viewport_batch]], of bodies: ModelBodies, behind depth: any MTLTexture, before nearest: (any MTLTexture)?, through planes: LayerPlanes,
        over picture: any MTLTexture, graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let shown = try graph.scratch.allocate((shown.isEmpty ? [0] : shown).span)
        let read: [Pass.Binding: Pass.Argument] = [.buffer(0): .value(record), .buffer(1): .buffer(buffer, accesses: reached)]
        func command(_ vertex: String, _ fragment: String, _ draw: Pass.Draw, vertexBindings: [Pass.Binding: Pass.Argument] = [:], with own: [Pass.Binding: Pass.Argument], resolves: Bool) -> Pass.RenderCommand {
            .draw(
                .functions(
                    vertex: vertex, fragment: fragment, library: SurfacePicture.library, constants: [Int(viewport_section_constant_notched.rawValue): .bool(isNotched)],
                    writeMasks: (0..<6).map { index in (index == 0) == resolves ? .all : [] }), draw, vertexBindings: vertexBindings, fragmentBindings: own, state: RenderState())
        }
        return zip(layers, draws).filter { _, batches in !batches.isEmpty }.map { layer, batches in
            let record = Pass.Argument.value(layer.record(focusing: layer.focus.flatMap(bodies.parts) ?? 0..<UInt32.max, colors: UInt32(bodies.scene.materials.count)))
            let draw = Pass.Draw.batch(batches.map { batch in .primitives(.triangle, vertexCount: 3 * Int(batch.triangles), instances: Int(batch.count), baseInstance: Int(batch.first)) })
            return .render(descriptor: planes.descriptor(over: picture), label: "Viewport.Layers") {
                command(
                    "viewport_surface_vertex", "viewport_layers_gather", draw, vertexBindings: read.merging([.buffer(2): .buffer(shown.buffer, offset: shown.offset)]) { _, own in own },
                    with: read.merging([.buffer(2): record, .buffer(3): .buffer(bodies.colors), .texture(0): .texture(depth), .texture(1): .texture(nearest)]) { _, own in own }, resolves: false)
                command("viewport_fullscreen_vertex", "viewport_layers_resolve", .primitives(.triangle, vertexCount: 3), with: [.buffer(2): record], resolves: true)
            }
        }
    }
}

struct ModelPicture {
    private struct Shown {
        let picture: any MTLTexture
        let nearest: (any MTLTexture)?
    }

    let context: EffectContext
    let style: ModelStyle
    let bodies: ModelBodies
    let buffer: any MTLBuffer
    let shares: ModelShares
    let rays: SurfaceRays?
    let light: LitModel.Shown?
    let retained: RetainedModel
    let session: ComputeEffectSession

    func drawn(
        from pose: CameraPose, face: Int = 0, width: Int, height: Int, pixel: Float, graph: inout PassGraph
    ) throws(RenderingError) -> (picture: any MTLTexture, camera: Camera, isRefining: Bool) {
        let (scene, device) = (bodies.scene, session.device)
        let held = try session.resources(of: SurfacePlanes.self, for: (width, height, scene.isColored), in: graph) { allocator throws(RenderingError) in
            let picture = SurfacePlanes.descriptor(.rgba16Float, width: width, height: height, usage: [.shaderRead, .shaderWrite, .renderTarget])
            let textures = try retained.memory.textures(SurfacePlanes.descriptors(width: width, height: height, isColored: scene.isColored) + [picture], on: device)
            allocator.track(textures.map { texture in texture as any MTLAllocation })
            return (planes: SurfacePlanes(textures.dropLast()), picture: textures[textures.count - 1])
        }
        let draws = ModelDraws(bodies, shared: shares, in: VisibleRegion(pose, aspect: Double(width) / Double(height), cut: style.section))
        let camera = try Camera(pose, width: width, height: height, from: bodies, showing: draws)
        let drawing = try ModelDrawing(draws, of: bodies, in: buffer, from: camera, cut: style.section, width: width, height: height)

        let surfaces = RetainedModel.Surfaces(numbering: bodies.numbering, objects: scene.objects, layers: shares.subjects, section: style.section, camera: camera)
        switch !graph.isPrepared(held.planes.depth) && retained.holds(surfaces, in: held.planes) {
        case true: ()
        case false:
            try graph.encode(drawing.surfaces(draws.surfaces, into: held.planes))
            graph.onSubmission(of: held.planes.depth) { [retained] in retained.hold(surfaces, in: held.planes) }
        }

        var picture = SurfacePicture(
            points: .positions(held.planes.positions), normals: style.isFaceted ? nil : held.planes.normals, identities: held.planes.identities, tint: held.planes.colors, camera: camera, pixel: pixel,
            colors: scene.materials.map(\.color), cuts: style.section.planes, context: context)
        picture.number = { material in scene.number(of: material) }
        picture.lit = light?.lit(numbered: bodies.numbering)
        let isRefining = try studied(&picture, as: surfaces, face: face, graph: &graph)
        picture = try picture.textured(style.textures, graph: &graph)
        try picture.encode(
            rays == nil && style.surface.exposure != nil ? .plain : style.surface, occlusion: style.occlusion, shadow: style.shadow, relief: style.relief, reflection: style.reflection,
            marks: style.marks, into: held.picture, graph: &graph)
        let isInking =
            try style.lines.map { lines throws(RenderingError) in
                let ink = try session.instance(face).resources(of: ModelInk.self, for: device.registryID, in: graph) { _ in ModelInk() }
                let drawing = ModelInk.Drawing(surfaces: surfaces, lines: lines, size: SIMD2(width, height), pixel: pixel)
                return try ink.encode(lines, of: bodies, over: picture, cut: style.section, as: drawing, into: held.picture, graph: &graph)
            } ?? false
        let clouded = try self.clouded(picture, by: scene.clouds.filter { cloud in !cloud.isHidden }[...], over: Shown(picture: held.picture, nearest: nil), graph: &graph)
        let charts = scene.charts.enumerated().sorted { one, other in simd_distance(one.element.middle, pose.eye) > simd_distance(other.element.middle, pose.eye) }
        let shown = try hung(picture, with: charts[...], over: clouded, face: face, graph: &graph)
        switch style.layers.isEmpty {
        case true: ()
        case false:
            let planes = try session.resources(of: LayerPlanes.self, for: (width, height), in: graph) { _ throws(RenderingError) in try LayerPlanes(width: width, height: height, on: device) }
            let layers = try drawing.layers(
                style.layers, drawn: draws.layers, of: bodies, behind: held.planes.depth, before: shown.nearest, through: planes, over: shown.picture, graph: &graph)
            try graph.encode(layers, label: "Viewport.Layers")
        }
        return (shown.picture, camera, isRefining || isInking)
    }

    private func plane(_ format: MTLPixelFormat, like picture: any MTLTexture, graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let usage: MTLTextureUsage = format == .rgba16Float ? [.shaderRead, .shaderWrite, .renderTarget] : [.shaderRead, .shaderWrite]
        return try graph.texture(SurfacePlanes.descriptor(format, width: picture.width, height: picture.height, usage: usage), label: "Viewport.Shown")
    }

    private func clouded(_ surface: SurfacePicture, by clouds: ArraySlice<ModelCloud>, over shown: Shown, graph: inout PassGraph) throws(RenderingError) -> Shown {
        switch clouds.first {
        case nil: return shown
        case let cloud?:
            let next = Shown(picture: try plane(.rgba16Float, like: shown.picture, graph: &graph), nearest: try plane(.r32Float, like: shown.picture, graph: &graph))
            let written = next.nearest.map { nearest in [effect_sprites_role.nearest: nearest] } ?? [:]
            try graph.encode(surface.splatted(cloud, cut: style.section, over: shown.picture, into: next.picture, writing: written, graph: &graph), label: "Viewport.Splats")
            return try clouded(surface, by: clouds.dropFirst(), over: next, graph: &graph)
        }
    }

    private func hung(_ surface: SurfacePicture, with charts: ArraySlice<(offset: Int, element: ModelChart)>, over shown: Shown, face: Int, graph: inout PassGraph) throws(RenderingError) -> Shown {
        switch charts.first {
        case nil: return shown
        case let chart?:
            let next = Shown(picture: try plane(.rgba16Float, like: shown.picture, graph: &graph), nearest: shown.nearest)
            try surface.hung(chart.element, before: shown.nearest, over: shown.picture, into: next.picture, session: session.instance(face).instance(chart.offset), graph: &graph)
            return try hung(surface, with: charts.dropFirst(), over: next, face: face, graph: &graph)
        }
    }

    private func studied(_ picture: inout SurfacePicture, as surfaces: RetainedModel.Surfaces, face: Int, graph: inout PassGraph) throws(RenderingError) -> Bool {
        switch (style.surface, rays) {
        case (.exposed(let exposure, _, let pace), let rays?):
            let (width, height) = (picture.points.texture.width, picture.points.texture.height)
            let held = try session.instance(face).resources(of: ModelExposure.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                try ModelExposure(width: width, height: height, from: allocator)
            }
            let isRefining = try held.encode(.init(surfaces: surfaces, exposure: exposure, isFaceted: style.isFaceted), of: picture, through: rays, pace: pace, graph: &graph)
            picture.light = held.values
            return isRefining
        case (.exposed, nil), (.plain, _), (.headlit, _), (.toned, _), (.measured, _), (.lit, _): return false
        }
    }

    func seen(through pose: CameraPose, width: Int, height: Int, pixel: Float, graph: inout PassGraph) throws(RenderingError) -> (picture: any MTLTexture, camera: Camera, isRefining: Bool) {
        let points = style.marks.map(\.record.outline_width).reduce(style.relief.map { relief in max(relief.near_radius, relief.far_radius) } ?? 0, max)
        let neighbors = max(points / pixel, style.lines?.reach(across: pixel) ?? 0)
        let faces = LensFaces(around: pose, width: width, height: height, neighbors: Double(neighbors))
        let picture = try graph.texture(SurfacePlanes.descriptor(.rgba16Float, width: width, height: height), label: "Viewport.Lens")
        switch Camera(pose, aspect: Double(width) / Double(height), from: bodies.origin) {
        case nil: throw .unmet(.parameters)
        case let lens?:
            let view = try lens.view(width: width, height: height)
            try graph.encode(Pass.render(into: picture, label: "Viewport.Lens"), label: "Viewport.Lens")
            let refining = try faces.poses.enumerated().map { index, face throws(RenderingError) in
                let flat = try self.drawn(from: face, face: index, width: faces.size, height: faces.size, pixel: pixel * Float(faces.scale), graph: &graph)
                let bindings = Pass.bindings([flat.picture], buffers: [.value(view), .value(try flat.camera.view(of: flat.picture))])
                let shown = Pass.render(into: picture, load: .load, label: "Viewport.Lens") {
                    .draw(
                        .functions(vertex: "viewport_fullscreen_vertex", fragment: "viewport_face_seen", library: .bundle(EffectLibrary.bundle)), .primitives(.triangle, vertexCount: 3),
                        fragmentBindings: bindings)
                }
                try graph.encode(shown, label: "Viewport.Lens")
                return flat.isRefining
            }
            return (picture, lens, refining.contains(true))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ComputeEffectSession {
    func turn(in graph: inout PassGraph) throws(RenderingError) -> ComputeEffectSession {
        let turns = try resources(of: ModelTurns.self, for: device.registryID, in: graph) { _ in ModelTurns() }
        return instance(turns.next(in: &graph))
    }
}

extension Camera {
    init(_ pose: CameraPose, width: Int, height: Int, from bodies: ModelBodies, showing draws: ModelDraws) throws(RenderingError) {
        let drawn = bodies.scene.objects.lazy.filter { object in !object.isHidden && object.mesh.triangleCount == 0 }.map(\.bounds)
        let boxes = pose.lens.isParallel ? draws.visible.map { row in bodies.bounds[Int(row)] } + drawn : []
        switch Self(pose, aspect: Double(width) / Double(height), from: bodies.origin, holding: boxes) {
        case let camera?: self = camera
        case nil: throw .unmet(.parameters)
        }
    }
}

extension ModelScene {
    @discardableResult public func encode(_ style: ModelStyle, from pose: CameraPose, into textures: EffectTextures, in frame: EffectFrame, graph: inout PassGraph) throws(RenderingError) -> Bool {
        let (target, session) = (textures.destination, try textures.session.turn(in: &graph))
        let (width, height, pixel) = (target.width, target.height, Float(frame.context.pixelLength))
        let shared = try textures.session.resources(of: SharedModel.self, for: session.device.registryID, in: graph) { _ in SharedModel() }
        let retained = try session.resources(of: RetainedModel.self, for: session.device.registryID, in: graph) { _ in RetainedModel(beside: shared) }
        let bodies = try retained.bodies(of: self, from: pose, on: session.device)
        let buffer = try retained.write(bodies, on: session.device, graph: &graph)
        bodies.numbering.reside(in: &graph)
        let layers = style.layers.map(\.subject)
        let rays = try style.surface.exposure == nil ? nil : retained.rays.rays(of: bodies, among: layers, on: session.device, graph: &graph)
        let shares = retained.shares(of: bodies, among: layers)
        let light = try style.surface.light.map { light throws(RenderingError) in
            try retained.light.shown(for: LitModel.Subject(bodies, shown: shares.surfaces, by: light, from: pose, width: width, height: height))
        }
        switch light?.light {
        case let shown?: graph.retain(object: shown)
        case nil: ()
        }
        let view = ModelPicture(context: frame.context, style: style, bodies: bodies, buffer: buffer, shares: shares, rays: rays, light: light?.light, retained: retained, session: session)
        let drawn =
            switch try pose.lens.isRound {
            case false: try view.drawn(from: pose, width: width, height: height, pixel: pixel, graph: &graph)
            case true: try view.seen(through: pose, width: width, height: height, pixel: pixel, graph: &graph)
            }
        let mapping = ImagePresentation.ColorMapping(from: metal_pixel_encoding(space: .extendedLinearSRGB), to: metal_pixel_encoding(space: frame.context.destination))
        try graph.encode(ImagePresentation(blend: .disabled).passes(drawn.picture, into: target, color: mapping), label: "Viewport.Picture")
        let isRefining = drawn.isRefining || light?.isRefining ?? false
        isRefining ? session.requestFrame() : ()
        return isRefining
    }
}
