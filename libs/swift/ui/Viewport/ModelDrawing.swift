public import Effects
internal import IdentifiedCollections
internal import Imaging
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import Synchronization
internal import ViewportLayout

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

    private let state = Mutex(State())

    func bodies(of scene: ModelScene, from pose: CameraPose, on device: any MTLDevice) throws(RenderingError) -> ModelBodies {
        try state.withLock { held throws(RenderingError) in
            let origin = pose.origin(keeping: held.bodies?.origin)
            let bodies =
                switch held.bodies {
                case let bodies?: try bodies.updated(to: scene, from: origin, on: device)
                case nil: try ModelBodies(scene, from: origin, on: device)
                }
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
            try graph.prepare(buffer, onSubmission: { [self] in state.withLock { held in held.written = (buffer, bodies) } }) { graph throws(RenderingError) in
                let rows = try graph.scratch.allocate(bodies.rows[changed].span)
                try graph.encode(.copy(from: rows.buffer, to: buffer, size: rows.byteCount, sourceOffset: rows.offset, targetOffset: changed.lowerBound * stride), label: "Viewport.Bodies")
            }
        }
        return buffer
    }

    func holds(_ surfaces: Surfaces, in planes: SurfacePlanes) -> Bool { state.withLock { held in held.drawn.map { drawn in drawn.planes.depth === planes.depth && drawn.surfaces == surfaces } ?? false } }

    func hold(_ surfaces: Surfaces, in planes: SurfacePlanes) { state.withLock { held in held.drawn = (planes, surfaces) } }
}

struct ModelDrawing {
    let camera: Camera
    let cuts: [viewport_plane]
    private let empty: Float
    private let draws: ModelDraws
    private let isNotched: Bool
    private let section: Pass.Argument
    private let bodies: Pass.Argument
    private let shown: Pass.Argument

    init(
        _ draws: ModelDraws, of bodies: ModelBodies, in buffer: any MTLBuffer, from camera: Camera, cut section: ModelSection, width: Int, height: Int, graph: inout PassGraph
    ) throws(RenderingError) {
        let limit = Int(viewport_section_most_planes)
        let cuts = section.planes.map { plane in plane.record(in: camera) }
        try RenderingError.require(cuts.count <= limit, .capacity(cuts.count, limit: limit))
        let planes = cuts + repeatElement(viewport_plane(), count: limit - cuts.count)
        let view = try camera.view(width: width, height: height)
        let shown = try graph.scratch.allocate((draws.shown.isEmpty ? [0] : draws.shown).span)
        graph.commandBuffer.useResidencySet(bodies.numbering.meshes.set)
        graph.retain(object: bodies.numbering)
        (self.camera, self.cuts, self.draws, empty, isNotched) = (camera, cuts, draws, view.depth.empty, section.removal == .beyondEveryPlane)
        self.section = .value(
            viewport_section(
                camera: view, planes: (planes[0], planes[1], planes[2], planes[3], planes[4], planes[5], planes[6], planes[7]), count: UInt32(cuts.count), tolerance: max(0, section.tolerance)))
        self.bodies = .buffer(buffer, accesses: bodies.numbering.materials.map { materials in [PassResourceUsage(resource: materials, access: .read(stages: [.vertex, .fragment]))] } ?? [])
        self.shown = .buffer(shown.buffer, offset: shown.offset)
    }

    private func fullscreen(
        _ fragment: String, with bindings: [Pass.Binding: Pass.Argument], writing masks: [MTLColorWriteMask], state: RenderState = RenderState()
    ) -> Pass.RenderCommand {
        command("viewport_fullscreen_vertex", fragment, .primitives(.triangle, vertexCount: 3), fragmentBindings: bindings, writing: masks, state: state)
    }

    private func command(
        _ vertex: String, _ fragment: String, _ draw: Pass.Draw, vertexBindings: [Pass.Binding: Pass.Argument] = [:], fragmentBindings: [Pass.Binding: Pass.Argument], writing masks: [MTLColorWriteMask],
        state: RenderState = RenderState()
    ) -> Pass.RenderCommand {
        .draw(
            .functions(
                vertex: vertex, fragment: fragment, library: .bundle(EffectLibrary.bundle), constants: [Int(viewport_section_constant_notched.rawValue): .bool(isNotched)], writeMasks: masks), draw,
            vertexBindings: vertexBindings, fragmentBindings: fragmentBindings, state: state)
    }

    // --- [SURFACES]

    private var vertexInputs: [Pass.Binding: Pass.Argument] { [.buffer(0): section, .buffer(1): bodies, .buffer(2): shown] }

    private var fragmentInputs: [Pass.Binding: Pass.Argument] { [.buffer(0): section, .buffer(1): bodies] }

    func surfaces(into planes: SurfacePlanes, on device: any MTLDevice) throws(RenderingError) -> Pass { try surfaces(draws.surfaces, isCut: !cuts.isEmpty, into: planes, on: device) }

    func layer(_ index: Int, into planes: SurfacePlanes, on device: any MTLDevice) throws(RenderingError) -> Pass { try surfaces(draws.layers[index], isCut: false, into: planes, on: device) }

    private func surfaces(_ draw: Pass.Draw?, isCut: Bool, into planes: SurfacePlanes, on device: any MTLDevice) throws(RenderingError) -> Pass {
        let written: [MTLColorWriteMask] = [.all, .all, .all, []]
        let nearer = RenderState(depthStencil: try Self.depthState(camera.order == .reversed ? .greater : .less, on: device))
        let caps = try isCut ? self.caps(writing: written, on: device) : []
        let shown = draw.map { draw in command("viewport_surface_vertex", "viewport_surface_fragment", draw, vertexBindings: vertexInputs, fragmentBindings: fragmentInputs, writing: written, state: nearer) }
        let commands: [Pass.RenderCommand] = caps + [shown].compactMap(\.self)
        return .render(descriptor: planes.descriptor(counting: isCut, empty: empty), label: "Viewport.Surfaces") { commands }
    }

    private func caps(writing written: [MTLColorWriteMask], on device: any MTLDevice) throws(RenderingError) -> [Pass.RenderCommand] {
        let counted: [MTLColorWriteMask] = [[], [], [], .all]
        let filled = RenderState(depthStencil: try Self.depthState(.always, on: device))
        let open = fullscreen("viewport_section_open", with: [.buffer(0): section], writing: counted)
        let solids = draws.solids.map { draw in command("viewport_section_count_vertex", "viewport_section_count", draw, vertexBindings: vertexInputs, fragmentBindings: fragmentInputs, writing: counted) }
        let curves = draws.curves.map { draw in
            command("viewport_section_curve_vertex", "viewport_section_curve", draw, vertexBindings: vertexInputs, fragmentBindings: [.buffer(1): bodies], writing: counted)
        }
        return [open, solids, curves, fullscreen("viewport_section_fill", with: fragmentInputs, writing: written, state: filled)].compactMap(\.self)
    }

    private static func depthState(_ comparing: MTLCompareFunction, on device: any MTLDevice) throws(RenderingError) -> any MTLDepthStencilState {
        let descriptor = MTLDepthStencilDescriptor()
        (descriptor.depthCompareFunction, descriptor.isDepthWriteEnabled) = (comparing, true)
        return switch device.makeDepthStencilState(descriptor: descriptor) {
        case let state?: state
        case nil: throw .unavailable(.depthStencilState)
        }
    }

    // --- [LAYERS]

    func layers(
        _ layers: [SurfaceLayers], of bodies: ModelBodies, behind depth: any MTLTexture, through planes: LayerPlanes, over picture: any MTLTexture
    ) -> [Pass] {
        let gathered: [MTLColorWriteMask] = [[], .all, .all, .all, .all, .all]
        let resolved: [MTLColorWriteMask] = [.all, [], [], [], [], []]
        return zip(layers, draws.layers).compactMap { layer, draw in
            draw.map { draw in
                let record = Pass.Argument.value(layer.record(focusing: layer.focus.flatMap(bodies.parts) ?? 0..<UInt32.max, colors: UInt32(bodies.scene.materials.count)))
                let read = fragmentInputs.merging([.buffer(2): record, .buffer(3): .buffer(bodies.colors), .texture(0): .texture(depth)]) { _, own in own }
                return .render(descriptor: planes.descriptor(over: picture), label: "Viewport.Layers") {
                    command("viewport_surface_vertex", "viewport_layers_gather", draw, vertexBindings: vertexInputs, fragmentBindings: read, writing: gathered)
                    fullscreen("viewport_layers_resolve", with: [.buffer(2): record], writing: resolved)
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Camera {
    init(_ pose: CameraPose, width: Int, height: Int, from bodies: ModelBodies, showing draws: ModelDraws) throws(RenderingError) {
        let boxes = pose.lens.isParallel ? draws.visible.map { row in bodies.bounds[Int(row)] } : []
        switch Self(pose, aspect: Double(width) / Double(height), from: bodies.origin, holding: boxes) {
        case let camera?: self = camera
        case nil: throw .unmet(.parameters)
        }
    }
}

extension ModelScene {
    public func encode(_ style: ModelStyle, from pose: CameraPose, into textures: EffectTextures, in frame: EffectFrame, graph: inout PassGraph) throws(RenderingError) {
        let (target, session) = (textures.destination, textures.session)
        let (width, height, device) = (target.width, target.height, session.device)
        let retained = try session.resources(of: RetainedModel.self, for: device.registryID, in: graph) { _ in RetainedModel() }
        let held = try session.resources(of: SurfacePlanes.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
            let planes = try SurfacePlanes(width: width, height: height, on: device)
            allocator.track(planes.kept)
            return (planes: planes, picture: try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Viewport.Picture", usage: [.shaderRead, .shaderWrite, .renderTarget]))
        }

        let layers = style.layers.map(\.subject)
        let bodies = try retained.bodies(of: self, from: pose, on: device)
        let region = VisibleRegion(pose, aspect: Double(width) / Double(height), cut: style.section)
        let draws = ModelDraws(bodies, shared: retained.shares(of: bodies, among: layers), in: region)
        let camera = try Camera(pose, width: width, height: height, from: bodies, showing: draws)
        let buffer = try retained.write(bodies, on: device, graph: &graph)
        let drawing = try ModelDrawing(draws, of: bodies, in: buffer, from: camera, cut: style.section, width: width, height: height, graph: &graph)

        let surfaces = RetainedModel.Surfaces(numbering: bodies.numbering, objects: objects, layers: layers, section: style.section, camera: camera)
        switch retained.holds(surfaces, in: held.planes) {
        case true: ()
        case false:
            let pass = try drawing.surfaces(into: held.planes, on: device)
            try graph.prepare(held.planes.depth, onSubmission: { retained.hold(surfaces, in: held.planes) }) { graph throws(RenderingError) in try graph.encode(pass, label: "Viewport.Surfaces") }
        }

        let picture = SurfacePicture(
            planes: held.planes, camera: camera, cuts: drawing.cuts, colors: (bodies.colors, UInt32(materials.count)), number: { material in number(of: material) }, isFaceted: style.isFaceted)
        try picture.encode(style.surface, relief: style.relief, marks: style.marks, into: held.picture, graph: &graph)
        let seen = try layers.isEmpty
            ? []
            : drawing.layers(
                style.layers, of: bodies, behind: held.planes.depth,
                through: session.resources(of: LayerPlanes.self, for: (width, height), in: graph) { _ throws(RenderingError) in try LayerPlanes(width: width, height: height, on: device) },
                over: held.picture)
        let mapping = ImagePresentation.ColorMapping(from: metal_pixel_encoding(space: .extendedLinearSRGB), to: metal_pixel_encoding(space: frame.context.destination))
        try graph.encode(seen + ImagePresentation(blend: .disabled).passes(held.picture, into: target, color: mapping), label: "Viewport.Picture")
    }
}
