internal import Algorithms
public import Effects
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
internal import Synchronization
internal import ViewportLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ModelHit: Equatable, Sendable {
    public enum Face: Equatable, Sendable {
        case surface(slot: Int)
        case cut(plane: Int)
    }

    public let object: Int
    public let part: UInt32
    public let face: Face
    public let position: SIMD3<Double>
    public let normal: SIMD3<Double>
}

public struct ModelRenderer: Sendable {
    private struct Drawing: Equatable, Sendable {
        let contents: ModelPlacement.Contents
        let camera: Camera
    }

    private final class HeldPlanes: Sendable {
        let planes: SurfacePlanes
        private let drawn = Mutex<Drawing?>(nil)
        private let placed = Mutex<ModelPlacement?>(nil)

        init(_ planes: SurfacePlanes) { self.planes = planes }

        func holds(_ drawing: Drawing) -> Bool { drawn.withLock { held in held == drawing } }

        func hold(_ drawing: Drawing) { drawn.withLock { held in held = drawing } }

        func placement(of contents: ModelPlacement.Contents, for pose: CameraPose) throws(RenderingError) -> ModelPlacement {
            try placed.withLock { held throws(RenderingError) in
                let origin = pose.origin(keeping: held?.origin)
                let placement =
                    switch held {
                    case let current? where current.contents == contents && current.origin == origin: current
                    case nil, .some: try ModelPlacement(contents, from: origin)
                    }
                held = placement
                return placement
            }
        }
    }

    private struct Sight {
        let view: metal_depth_view
        let order: DepthOrder
        let planeCount: Int
        private let settings: Pass.Argument
        private let constants: FunctionConstants

        init(_ camera: Camera, cut section: ModelSection, over target: any MTLTexture) throws(RenderingError) {
            let limit = Int(viewport_section_most_planes)
            let cuts = section.planes.map { plane in plane.record(in: camera) }
            try RenderingError.require(cuts.count <= limit, .capacity(cuts.count, limit: limit))
            let placed = cuts + repeatElement(viewport_plane(), count: limit - cuts.count)
            (view, order, planeCount) = (try camera.view(of: target), camera.order, cuts.count)
            settings = .value(
                viewport_section(
                    camera: view, planes: (placed[0], placed[1], placed[2], placed[3], placed[4], placed[5], placed[6], placed[7]), count: UInt32(cuts.count), tolerance: max(0, section.tolerance)))
            constants = [Int(viewport_section_constant_notched.rawValue): .bool(section.removal == .beyondEveryPlane)]
        }

        func command(
            _ vertex: String = "viewport_fullscreen_vertex", _ fragment: String, _ geometry: Pass.Draw = .primitives(.triangle, vertexCount: 3), of bodies: ModelBodies,
            reading mesh: SurfaceMesh? = nil, with bindings: [Pass.Binding: Pass.Argument] = [:], writing masks: [MTLColorWriteMask], state: RenderState = RenderState()
        ) -> Pass.RenderCommand {
            let meshes = [mesh].compactMap { mesh in mesh.map { PassResourceUsage(resource: $0.storage, access: .read(stages: [.vertex, .fragment])) } }
            let shared: [Pass.Binding: Pass.Argument] = [.buffer(0): settings, .buffer(1): .buffer(bodies.buffer, accesses: meshes)]
            return .draw(
                .functions(vertex: vertex, fragment: fragment, library: .bundle(EffectLibrary.bundle), constants: constants, writeMasks: masks), geometry, fragmentBindings: bindings,
                sharedBindings: shared, state: state)
        }

        func surfaces(
            _ fragment: String, of bodies: ModelBodies, with bindings: [Pass.Binding: Pass.Argument] = [:], writing masks: [MTLColorWriteMask], state: RenderState = RenderState()
        ) -> [Pass.RenderCommand] {
            bodies.runs.map { run in
                command(
                    "viewport_surface_vertex", fragment, .primitives(.triangle, vertexCount: 3 * run.triangleCount, instances: run.count, baseInstance: run.first), of: bodies, reading: run.mesh,
                    with: bindings, writing: masks, state: state)
            }
        }

        func counts(of bodies: ModelBodies, writing masks: [MTLColorWriteMask]) -> [Pass.RenderCommand] {
            bodies.runs.map { run in
                let isSolid = run.filling == .solid
                let (corners, instances) = isSolid ? (3, 1) : (Int(viewport_section_curve_vertices), planeCount)
                return command(
                    isSolid ? "viewport_section_count_vertex" : "viewport_section_curve_vertex", isSolid ? "viewport_section_count" : "viewport_section_curve",
                    .primitives(.triangle, vertexCount: corners * run.triangleCount, instances: run.count * instances, baseInstance: run.first * instances), of: bodies, reading: run.mesh,
                    writing: masks)
            }
        }
    }

    private static let mostMaterials = 0xFFF_FFFF

    public let device: any MTLDevice
    public let bounds: BoundingBox
    let members: [ModelMember]
    private let boxes: [BoundingBox]
    private let colors: any MTLBuffer
    private let colorCount: UInt32

    public init(_ scene: ModelScene, on device: any MTLDevice) throws(RenderingError) {
        let objects = scene.objects
        let parts = objects.lazy.map(\.mesh.partCount).reductions(1, +)
        let materials = objects.lazy.map(\.mesh.slotCount).reductions(0, +)
        let (lastPart, lastMaterial) = (parts.reduce(1, max), materials.reduce(0, max))
        try RenderingError.require(lastPart <= Int(UInt32.max), .capacity(lastPart, limit: Int(UInt32.max)))
        try RenderingError.require(lastMaterial <= Self.mostMaterials, .capacity(lastMaterial, limit: Self.mostMaterials))
        try RenderingError.require(Set(objects.lazy.map(\.id)).count == objects.count, .parameters)
        let ascending = objects.indices.sorted { former, latter in (objects[former].precedence, former) < (objects[latter].precedence, latter) }
        let ranks = ascending.enumerated().sorted { former, latter in former.element < latter.element }.map(\.offset)
        let colors = objects.flatMap(\.slotColors)
        let members = zip(zip(objects, ranks), zip(parts, materials)).map { member, first in
            ModelMember(object: member.0, firstPart: UInt32(first.0), firstMaterial: UInt32(first.1), rank: UInt32(member.1), bounds: member.0.bounds)
        }
        let boxes = members.lazy.filter { member in !member.object.isHidden }.map(\.bounds)
        self.device = device
        self.members = members
        self.boxes = Array(boxes)
        self.colors = try device.buffer(copying: (colors.isEmpty ? [.one] : colors).span, label: "Viewport.Colors")
        colorCount = UInt32(colors.count)
        bounds = boxes.reduce(.empty) { held, box in held.union(box) }
    }

    private func camera(_ pose: CameraPose, from origin: SIMD3<Double>, width: Int, height: Int) throws(RenderingError) -> Camera {
        switch Camera(pose, aspect: Double(width) / Double(height), from: origin, holding: boxes) {
        case let camera?: camera
        case nil: throw .unmet(.parameters)
        }
    }

    // --- [DRAWING]

    public func encode(_ style: ModelStyle, from pose: CameraPose, into textures: EffectTextures, in frame: EffectFrame, graph: inout PassGraph) throws(RenderingError) {
        let target = textures.destination
        let (width, height) = (target.width, target.height)
        let held = try textures.session.resources(of: Self.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
            let planes = try SurfacePlanes(width: width, height: height, on: device)
            allocator.track(planes.kept)
            let picture = try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Viewport.Picture", usage: [.shaderRead, .shaderWrite, .renderTarget])
            return (surfaces: HeldPlanes(planes), picture: picture)
        }
        let contents = ModelPlacement.Contents(model: self, section: style.section, layers: style.layers.map(\.subject))
        let placement = try held.surfaces.placement(of: contents, for: pose)
        let camera = try self.camera(pose, from: placement.origin, width: width, height: height)
        let drawing = Drawing(contents: contents, camera: camera)
        let planes = held.surfaces.planes
        switch held.surfaces.holds(drawing) {
        case true: ()
        case false:
            let pass = try surfaces(placement, into: planes, from: camera)
            try graph.prepare(planes.positions, onSubmission: { held.surfaces.hold(drawing) }, { graph throws(RenderingError) in try graph.encode([pass], label: "Viewport.Surfaces") })
        }
        let color = try colored(planes, as: style.surface, from: camera, into: held.picture)
        let layers = try style.layers.isEmpty ? [] : self.layers(style.layers, of: placement, behind: planes.depth, from: camera, over: held.picture, session: textures.session, graph: graph)
        let mapping = ImagePresentation.ColorMapping(from: metal_pixel_encoding(space: .extendedLinearSRGB), to: metal_pixel_encoding(space: frame.context.destination))
        try graph.encode([color] + layers + ImagePresentation(blend: .disabled).passes(held.picture, into: target, color: mapping), label: "Viewport.Picture")
    }

    private func surfaces(_ placement: ModelPlacement, into planes: SurfacePlanes, from camera: Camera) throws(RenderingError) -> Pass {
        let sight = try Sight(camera, cut: placement.contents.section, over: planes.positions)
        let nearer = RenderState(depthStencil: try depthState(sight.order == .reversed ? .greater : .less))
        let filled = RenderState(depthStencil: try depthState(.always))
        let written: [MTLColorWriteMask] = [.all, .all, .all, []]
        let counted: [MTLColorWriteMask] = [[], [], [], .all]
        let cuts = placement.cuts
        let cap =
            [sight.command("viewport_section_open", of: cuts, writing: counted)] + sight.counts(of: cuts, writing: counted) + [
                sight.command("viewport_section_fill", of: cuts, writing: written, state: filled)
            ]
        let isCut = sight.planeCount > 0
        return .render(descriptor: planes.descriptor(counting: isCut, empty: sight.view.depth.empty), label: "Viewport.Surfaces") {
            (isCut ? cap : []) + sight.surfaces("viewport_surface_fragment", of: placement.surfaces, writing: written, state: nearer)
        }
    }

    private func depthState(_ comparing: MTLCompareFunction) throws(RenderingError) -> any MTLDepthStencilState {
        let descriptor = MTLDepthStencilDescriptor()
        (descriptor.depthCompareFunction, descriptor.isDepthWriteEnabled) = (comparing, true)
        return switch device.makeDepthStencilState(descriptor: descriptor) {
        case let state?: state
        case nil: throw .unavailable(.depthStencilState)
        }
    }

    private func colored(_ planes: SurfacePlanes, as appearance: SurfaceAppearance, from camera: Camera, into picture: any MTLTexture) throws(RenderingError) -> Pass {
        var table = appearance.table
        (table.camera, table.colors) = (try camera.view(of: picture), colorCount)
        return Pass(
            "viewport_toned", bindings: Pass.bindings([picture, planes.positions, planes.normals, nil, nil, nil, planes.identities], buffers: [.value(table), .buffer(colors)]),
            library: .bundle(EffectLibrary.bundle))
    }

    private func layers(
        _ layers: [SurfaceLayers], of placement: ModelPlacement, behind depth: any MTLTexture, from camera: Camera, over picture: any MTLTexture, session: ComputeEffectSession, graph: PassGraph
    ) throws(RenderingError) -> [Pass] {
        let sight = try Sight(camera, cut: placement.contents.section, over: picture)
        let planes = try session.resources(of: LayerPlanes.self, for: (picture.width, picture.height), in: graph) { _ throws(RenderingError) in
            try LayerPlanes(width: picture.width, height: picture.height, on: device)
        }
        let gathered: [MTLColorWriteMask] = [[], .all, .all, .all, .all, .all]
        let resolved: [MTLColorWriteMask] = [.all, [], [], [], [], []]
        return zip(layers, placement.layers).map { layer, bodies in
            let focused = layer.focus.flatMap { focus in members.first { member in member.object.id == focus } }.map(\.parts)
            let record = Pass.Argument.value(layer.record(focusing: focused ?? 0..<UInt32.max, colors: colorCount))
            let gather = sight.surfaces("viewport_layers_gather", of: bodies, with: [.buffer(2): record, .buffer(3): .buffer(colors), .texture(0): .texture(depth)], writing: gathered)
            return .render(descriptor: planes.descriptor(over: picture), label: "Viewport.Layers") {
                gather + [sight.command("viewport_layers_resolve", of: bodies, with: [.buffer(2): record], writing: resolved)]
            }
        }
    }

    // --- [PICKING]

    @concurrent public func hit(at place: SIMD2<Double>, from pose: CameraPose, width: Int, height: Int, section: ModelSection = ModelSection()) async throws(RenderingError) -> ModelHit? {
        let size = 1 / SIMD2(Double(width), Double(height))
        let whole = try camera(pose, from: pose.origin(), width: width, height: height)
        switch whole.cropped(to: (place / size).rounded(.down) * size, size: size) {
        case let camera? where (0..<1).contains(place.x) && (0..<1).contains(place.y):
            let planes = try SurfacePlanes(width: 1, height: 1, storage: .shared, on: device)
            let placement = try ModelPlacement(ModelPlacement.Contents(model: self, section: section, layers: []), from: camera.origin)
            _ = try await Renderer.shared(for: device).run([surfaces(placement, into: planes, from: camera)])
            return found(position: Self.texel(of: planes.positions, .zero), normal: Self.texel(of: planes.normals, .zero), identity: Self.texel(of: planes.identities, .zero), from: camera)
        case nil, .some: return nil
        }
    }

    private func found(position: SIMD4<Float>, normal: SIMD4<Float16>, identity packed: SIMD2<UInt32>, from camera: Camera) -> ModelHit? {
        let identity = viewport_identity_unpacked(packed)
        let member = members.prefix(members.partitioningIndex { member in member.firstPart > identity.object }).last
        return position.w > 0
            ? member.map { member in
                let face: ModelHit.Face =
                    switch identity.cut {
                    case 0: .surface(slot: Int(identity.material - member.firstMaterial))
                    case let cut: .cut(plane: Int(cut) - 1)
                    }
                return ModelHit(
                    object: member.object.id, part: identity.object - member.firstPart, face: face, position: camera.world(SIMD3(position.x, position.y, position.z)),
                    normal: SIMD3(Double(normal.x), Double(normal.y), Double(normal.z)))
            } : nil
    }

    private static func texel<Value: BitwiseCopyable>(of texture: any MTLTexture, _ empty: Value) -> Value {
        var value = empty
        _ = withUnsafeMutableBytes(of: &value) { bytes in
            unsafe bytes.baseAddress.map { start in unsafe texture.getBytes(start, bytesPerRow: MemoryLayout<Value>.stride, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0) }
        }
        return value
    }
}

extension ModelRenderer: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { lhs.colors === rhs.colors } }
