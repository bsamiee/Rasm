internal import Effects
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
internal import ShadingLayout
public import ViewportLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ViewportMesh: Sendable {
    @Init(label: "_") public var body: viewport_body
    public let triangles: Int
    public let origin: SIMD3<Double>
    public let buffers: [any MTLBuffer]
}

// --- [PRESETS] -------------------------------------------------------------------------

extension viewport_layers {
    public static let xray = Self(
        tint: .one, facing: 0.1, rim: 2, focus: 0, focused: .max, others: 0.25, hidden: 0, fade: .infinity, bias: 0.001, stain: .infinity, ordered: 0, falloff: 0, rest: 1, colors: 0)
    public static let glass = xray.with { glass in (glass.facing, glass.rim, glass.stain, glass.ordered) = (0.4, 3, 1, viewport_most_layers) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension viewport_body {
    init(positions address: UInt64, at place: SIMD3<Float> = .zero) {
        self.init()
        (positions, origin) = (address, packed_float3(place))
        (x, y, z) = (packed_float3(x: 1, y: 0, z: 0), packed_float3(x: 0, y: 1, z: 0), packed_float3(x: 0, y: 0, z: 1))
    }
}

extension ViewportMesh {
    public init(
        positions: [SIMD3<Float>], triangles: [UInt32], normals: [SIMD3<Float>] = [], colors: [SIMD4<Float>] = [], parts: [UInt32] = [], from origin: SIMD3<Double> = .zero, on device: any MTLDevice
    ) throws(RenderingError) {
        let isWhole = !triangles.isEmpty && triangles.count.isMultiple(of: 3) && triangles.allSatisfy { corner in corner < positions.count }
        let columnCounts: [(count: Int, whole: Int)] = [(normals.count, positions.count), (colors.count, positions.count), (parts.count, triangles.count / 3)]
        let isMatched = columnCounts.allSatisfy { column in column.count == 0 || column.count == column.whole }
        try RenderingError.require(isWhole && isMatched, .parameters)
        func column<Row: BitwiseCopyable>(_ rows: [Row], _ label: String) throws(RenderingError) -> (any MTLBuffer)? { try rows.isEmpty ? nil : device.buffer(copying: rows.span, label: label) }
        let columns = [
            try column(positions.map { place in packed_float3(place) }, "Viewport.Positions"), try column(triangles, "Viewport.Triangles"),
            try column(normals.map { normal in packed_float3(normal) }, "Viewport.Normals"), try column(colors.map { color in SIMD4<Float16>(color) }, "Viewport.Colors"),
            try column(parts, "Viewport.Parts")
        ]
        let places: [UInt64] = columns.map { column in column?.gpuAddress ?? 0 }
        var body = viewport_body(positions: places[0])
        (body.triangles, body.normals, body.colors, body.parts) = (places[1], places[2], places[3], places[4])
        (body.fill, body.by_vertex) = (.solid, [.normals, .colors])
        self.init(body, triangles: triangles.count / 3, origin: origin, buffers: columns.compactMap(\.self))
    }

    fileprivate func placed(from place: SIMD3<Double>) -> viewport_body {
        var body = body
        body.origin = packed_float3(body.origin.vector + SIMD3<Float>(origin - place))
        return body
    }

    fileprivate var cap: viewport_batch_flags {
        switch body.fill {
        case .none: []
        case .solid: .solids
        case .enclosed, .below: .curves
        }
    }
}

extension ViewportSurfaces {
    public init(
        of meshes: [ViewportMesh], cut section: ViewportSection = ViewportSection(), showing faces: viewport_batch_flags = .faces, from camera: Camera, width: Int, height: Int, pixel: Float = 1,
        keepsPositions: Bool = false, graph: inout PassGraph
    ) throws(RenderingError) {
        let isColored = meshes.contains { mesh in mesh.body.colors != 0 }
        let places: (SurfaceRole, MTLPixelFormat) = keepsPositions ? (SurfaceRole(viewport_surface_role.positions), .rgba32Float) : (SurfaceRole(viewport_surface_role.depths), .depth32Float)
        let formats: [(SurfaceRole, MTLPixelFormat)] = [
            (SurfaceRole(viewport_surface_role.normals), .rgba16Float), (SurfaceRole(viewport_surface_role.identities), .rg32Uint), places, (SurfaceRole(viewport_model_role.colors), .rgba16Float)
        ]
        let planes = try formats.prefix(isColored ? 4 : 3).map { _, format throws(RenderingError) in
            try Self.plane(format, SIMD2(width, height), usage: [.renderTarget, .shaderRead], label: "Viewport.Surfaces", graph: &graph)
        }
        let points: Points = keepsPositions ? .positions(planes[2]) : .depths(planes[2])
        self.init(points: points, normals: planes[0], identities: planes[1], color: isColored ? planes[3] : nil, camera: camera, pixel: pixel, cuts: section.planes)
        let results = Dictionary(uniqueKeysWithValues: zip(formats, planes).map { row, plane in (row.0, Pass.Plan.Resource.texture(plane)) })
        try graph.encode(Self.plan(of: meshes, cut: section, showing: faces, seen: camera.view(width: width, height: height), from: camera.origin, writing: results))
    }

    public func layered(
        _ meshes: [ViewportMesh], as layers: viewport_layers = .glass, cut section: ViewportSection = ViewportSection(), before nearest: (any MTLTexture)? = nil, over picture: any MTLTexture,
        graph: inout PassGraph
    ) throws(RenderingError) -> Pass.Plan {
        let reading: [SurfaceRole: Pass.Plan.Resource?] = [
            SurfaceRole(viewport_model_role.scene): .texture(try depths(graph: &graph)), SurfaceRole(viewport_model_role.nearest): nearest.map { texture in .texture(texture) }
        ]
        return try Self.plan(
            of: meshes, cut: section, showing: .faces, seen: camera.view(of: picture), from: camera.origin, as: [layers.held], reading: reading, writing: writing([viewport_model_role.picture: picture]))
    }

    private static func plan(
        of meshes: [ViewportMesh], cut section: ViewportSection, showing faces: viewport_batch_flags, seen view: shading_camera_view, from origin: SIMD3<Double>, as layers: [viewport_layers] = [],
        reading: [SurfaceRole: Pass.Plan.Resource?] = [:], writing: [SurfaceRole: Pass.Plan.Resource]
    ) throws(RenderingError) -> Pass.Plan {
        let record = try section.record(seen: view, from: origin)
        let batches = meshes.enumerated().map { index, mesh in viewport_batch(first: UInt32(index), count: 1, triangles: UInt32(mesh.triangles), work: mesh.cap.union(faces)) }
        let reached = meshes.flatMap(\.buffers).map { buffer in PassResourceUsage(resource: buffer, access: .read(stages: [.vertex, .fragment])) }
        let bodies: [SurfaceRole: Pass.Plan.Resource?] = [SurfaceRole(viewport_model_role.bodies): .array(meshes.map { mesh in mesh.placed(from: origin) }, accesses: reached)]
        return Pass.Plan(size: SIMD2(Int(view.camera.lens.width), Int(view.camera.lens.height)), reading: reading.merging(bodies) { _, bodies in bodies }, writing: writing, library: library) {
            request, storage, size, refusal in
            batches.withUnsafeBufferPointer { batches in
                layers.withUnsafeBufferPointer { layers in
                    let model = unsafe viewport_model(
                        section: record, bodies: UInt32(batches.count), shown: nil, batches: batches.baseAddress, layers: layers.isEmpty ? nil : layers.baseAddress, colors: nil, shown_count: 0,
                        batch_count: UInt32(batches.count))
                    return withUnsafePointer(to: model) { model in unsafe viewport_model_plan(model, request, storage, size, refusal) }
                }
            }
        }
    }
}
