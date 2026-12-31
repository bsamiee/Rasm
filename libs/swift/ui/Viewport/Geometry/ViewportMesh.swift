internal import Algorithms
internal import Containers
internal import Effects
internal import Encoding
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
public import ViewportLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewportMesh: Sendable {
    public let vertices: Int
    public let triangles: Int
    public let origin: SIMD3<Double>
    public let buffers: [any MTLBuffer]

    public var axes: simd_float3x3
    public var translation: SIMD3<Double>

    public var object: UInt32
    public var material: UInt32
    public var cutMaterial: UInt32
    public var precedence: UInt32
    public var fill: viewport_fill

    let columns: viewport_body
    private let materials: Int
    private let largest: (slot: UInt32, part: UInt32)

    @unsafe public init(
        _ body: viewport_body, vertices: Int, triangles: Int, materials: Int, largestSlot: UInt32, largestPart: UInt32, origin: SIMD3<Double> = .zero, buffers: [any MTLBuffer]
    ) throws(RenderingError) {
        try RenderingError.require(origin.isFinite && (body.slots != 0 || largestSlot == 0) && (body.parts != 0 || largestPart == 0), .parameters)
        try RenderingError.require(buffers.allSatisfy { buffer in buffer.device === buffers.first?.device }, .sameDevice)
        let drawn = body.count == 0 ? triangles : min(triangles, Int(body.count))
        let limit = Int(UInt32.max / viewport_section_curve_vertices)
        try RenderingError.require(vertices > 0 && drawn >= 0 && (body.materials == 0 ? materials == 0 : largestSlot < materials), .parameters)
        try RenderingError.require(vertices < Int(viewport_turning), .capacity(vertices, limit: Int(viewport_turning) - 1))
        try RenderingError.require(drawn <= limit, .capacity(drawn, limit: limit))
        (self.vertices, self.triangles, self.origin, self.buffers) = (vertices, drawn, origin, buffers)
        (self.materials, largest) = (materials, (largestSlot, largestPart))
        columns = body.with { columns in (columns.count, columns.reserved) = (UInt32(drawn), 0) }
        (axes, translation) = (simd_float3x3(SIMD3<Float>(body.x), SIMD3<Float>(body.y), SIMD3<Float>(body.z)), SIMD3<Double>(SIMD3<Float>(body.origin)))
        (object, material, cutMaterial, precedence, fill) = (body.object, body.material, body.cut_material, body.precedence, body.fill)
        _ = try reads(in: .dispatch)
    }

    public init(
        positions: [SIMD3<Float>], triangles: [UInt32], normals: [SIMD3<Float>] = [], colors: [SIMD4<Float>] = [], slots: [UInt32] = [], materials: [UInt32] = [], parts: [UInt32] = [],
        byVertex: viewport_vertex_flags = [.normals, .colors], from origin: SIMD3<Double> = .zero, on device: any MTLDevice
    ) throws(RenderingError) {
        let (vertices, corners) = (positions.count, triangles.count)
        let isWhole = corners > 0 && corners.isMultiple(of: 3) && triangles.allSatisfy { corner in corner < vertices }
        let faces = corners / 3
        func matches(_ count: Int, _ flag: viewport_vertex_flags) -> Bool { count == 0 || count == (byVertex.contains(flag) ? vertices : corners) }
        let isMatched = matches(normals.count, .normals) && matches(colors.count, .colors) && [slots.count, parts.count].allSatisfy([0, faces].contains)
        let isFinite = positions.allSatisfy(\.isFinite) && normals.allSatisfy(\.isFinite) && colors.allSatisfy { color in SIMD4<Float16>(color).isFinite }
        let slot = slots.max() ?? 0
        try RenderingError.require(origin.isFinite && isWhole && isMatched && isFinite && (materials.isEmpty || slot < materials.count), .parameters)
        try RenderingError.require(none: viewport_identity.refusals(of: Double(materials.max() ?? slot), at: \.material))
        func column<Row: BitwiseCopyable>(_ rows: [Row], _ label: String) throws(RenderingError) -> (any MTLBuffer)? { try rows.isEmpty ? nil : device.buffer(copying: rows.span, label: label) }
        let places = try device.buffer(packing: positions.lazy.map { point in packed_float3(point) }, label: "Viewport.Positions")
        let ways = try normals.isEmpty ? nil : device.buffer(packing: normals.lazy.map { normal in packed_float3(normal) }, label: "Viewport.Normals")
        let inks = try colors.isEmpty ? nil : device.buffer(packing: colors.lazy.map { color in SIMD4<Float16>(color) }, label: "Viewport.Colors")
        let columns: [(any MTLBuffer)?] = try [
            places, column(triangles, "Viewport.Triangles"), ways, inks, column(slots, "Viewport.Slots"), column(materials, "Viewport.Materials"), column(parts, "Viewport.Parts")
        ]
        let addresses = columns.map { column in column?.gpuAddress ?? 0 }
        var body = viewport_body(positions: addresses[0])
        (body.triangles, body.normals, body.colors, body.slots, body.materials, body.parts) = (addresses[1], addresses[2], addresses[3], addresses[4], addresses[5], addresses[6])
        (body.fill, body.by_vertex) = (.solid, byVertex.intersection([normals.isEmpty ? [] : .normals, colors.isEmpty ? [] : .colors]))
        try unsafe self.init(
            body, vertices: vertices, triangles: corners / 3, materials: materials.count, largestSlot: slot, largestPart: parts.max() ?? 0, origin: origin, buffers: columns.compactMap(\.self))
    }

    static func selection(_ shown: [UInt32]?, in meshes: [Self], on device: any MTLDevice) throws(RenderingError) -> [Int] {
        try RenderingError.require(!meshes.isEmpty && shown?.isEmpty != true, .requiredInput)
        let limit = min(Int(UInt32.max), device.maxBufferLength / MemoryLayout<viewport_body>.stride)
        let count = max(meshes.count, shown?.count ?? 0)
        try RenderingError.require(count <= limit, .capacity(count, limit: limit))
        let order = shown?.map { index in Int(index) } ?? Array(meshes.indices)
        try RenderingError.require(order.allSatisfy(meshes.indices.contains), .region)
        try RenderingError.require(order.allSatisfy { index in meshes[index].buffers.first?.device === device }, .sameDevice)
        return order
    }

    func sharesGeometry(with mesh: Self) -> Bool {
        vertices == mesh.vertices && triangles == mesh.triangles && materials == mesh.materials && largest == mesh.largest && columns == mesh.columns
            && buffers.elementsEqual(mesh.buffers) { one, other in one === other }
    }

    // --- [PLACEMENT]

    public var body: viewport_body { get throws(RenderingError) { try placed(from: origin) } }

    func placed(from place: SIMD3<Double>, filling isFilled: Bool = false) throws(RenderingError) -> viewport_body {
        let (start, size) = (SIMD3<Float>(origin - place + translation), simd_determinant(axes))
        let own = columns.materials == 0 ? Double(material) + Double(largest.slot) : 0
        let named = isFilled ? [own, Double(cutMaterial)] : [own]
        let cofactors = (0..<3).allSatisfy { axis in simd_cross(axes[axis], axes[(axis + 1) % 3]).isFinite }
        try RenderingError.require(cofactors && start.isFinite && size.isFinite && (size != 0 || fill != .solid) && object <= .max - largest.part, .parameters)
        try RenderingError.require(none: named.flatMap { number in viewport_identity.refusals(of: number, at: \.material) })
        return columns.with { body in
            (body.x, body.y, body.z, body.origin) = (packed_float3(axes.columns.0), packed_float3(axes.columns.1), packed_float3(axes.columns.2), packed_float3(start))
            (body.object, body.material, body.cut_material, body.precedence, body.fill) = (object, material, cutMaterial, precedence, fill)
        }
    }

    fileprivate func draws(_ work: viewport_batch_flags) -> (triangles: Int, work: viewport_batch_flags) {
        let kinds: viewport_batch_flags =
            switch fill {
            case .none: .faces
            case .solid: [.faces, .solids]
            case .enclosed, .below: [.faces, .curves]
            }
        return (triangles, kinds.intersection(work))
    }

    // --- [COLUMNS]

    func reads(in stages: MTLStages) throws(RenderingError) -> [PassResourceUsage] {
        let (corners, access) = (3 * triangles, ResourceAccess.read(stages: stages))
        func carried(_ flag: viewport_vertex_flags) -> Int { columns.by_vertex.contains(flag) ? vertices : corners }
        func usage<Row: BitwiseCopyable>(_ address: UInt64, _ count: Int, of _: Row.Type) throws(RenderingError) -> PassResourceUsage? {
            let place = try column(at: address)
            return try place.map { place throws(RenderingError) in
                try RenderingError.require(count <= (place.buffer.length - place.offset) / MemoryLayout<Row>.stride, .region)
                return try PassResourceUsage(buffer: place.buffer, offset: place.offset, length: count * MemoryLayout<Row>.stride, access: access, alignment: MemoryLayout<Row>.alignment)
            }
        }
        try RenderingError.require(columns.positions != 0 && (triangles == 0 || columns.triangles != 0), .requiredInput)
        let reads: [PassResourceUsage?] = try [
            usage(columns.positions, vertices, of: packed_float3.self), usage(columns.triangles, corners, of: UInt32.self), usage(columns.normals, carried(.normals), of: packed_float3.self),
            usage(columns.colors, carried(.colors), of: SIMD4<Float16>.self), usage(columns.slots, triangles, of: UInt32.self), usage(columns.parts, triangles, of: UInt32.self),
            usage(columns.materials, materials, of: UInt32.self)
        ]
        return reads.compactMap(\.self)
    }

    @unsafe func rows<Row: BitwiseCopyable>(at address: UInt64, count: Int, as _: Row.Type = Row.self) throws(RenderingError) -> UnsafeBufferPointer<Row> {
        switch try column(at: address) {
        case (let buffer, let offset)?:
            let bytes = try buffer.region(offset: offset, length: count * MemoryLayout<Row>.stride)
            try RenderingError.require(bytes.lowerBound.isMultiple(of: MemoryLayout<Row>.alignment), .region)
            try RenderingError.require(buffer.storageMode == .shared, .storageMode(.shared))
            return unsafe UnsafeBufferPointer(start: (buffer.contents() + bytes.lowerBound).assumingMemoryBound(to: Row.self), count: count)
        case nil: return unsafe UnsafeBufferPointer(start: nil, count: 0)
        }
    }

    func column(at address: UInt64) throws(RenderingError) -> (buffer: any MTLBuffer, offset: Int)? {
        let owners = buffers.lazy.filter { buffer in address >= buffer.gpuAddress && address - buffer.gpuAddress < UInt64(buffer.length) }
        try RenderingError.require(address == 0 || owners.prefix(2).count == 1, .region)
        return address == 0 ? nil : owners.first.map { buffer in (buffer, Int(address - buffer.gpuAddress)) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension viewport_layers {
    public static let xray = Self(
        tint: .one, facing: 0.1, rim: 2, focus: 0, focused: .max, others: 0.25, hidden: 0, fade: .infinity, bias: 0.001, stain: .infinity, ordered: 0, falloff: 0, rest: 1, colors: 0)

    public static let glass = xray.with { glass in (glass.facing, glass.rim, glass.stain, glass.ordered) = (0.4, 3, 1, viewport_most_layers) }
}

extension viewport_body {
    init(positions address: UInt64) {
        self.init()
        positions = address
        (x, y, z) = (packed_float3(x: 1, y: 0, z: 0), packed_float3(x: 0, y: 1, z: 0), packed_float3(x: 0, y: 0, z: 1))
    }
}

extension ViewportSurfaces {
    struct Model: Sendable {
        let shown: [UInt32]
        let placed: [viewport_body]
        let reached: [PassResourceUsage]
        let jobs: [(triangles: Int, work: viewport_batch_flags)]

        init(_ meshes: [ViewportMesh], shown: [UInt32]?, cut section: ViewportSection, showing work: viewport_batch_flags, from camera: ViewportCamera, on device: any MTLDevice) throws(RenderingError)
        {
            let order = try ViewportMesh.selection(shown, in: meshes, on: device)
            let last = Dictionary(zip(order, order.indices), uniquingKeysWith: max)
            let selected = meshes.indices.filter { index in last[index] != nil }
            try RenderingError.require(selected.allSatisfy { index in meshes[index].triangles > 0 }, .parameters)
            let requested = section.planes.isEmpty ? work.intersection(.faces) : work
            self.shown = shown ?? []
            jobs = order.enumerated().map { position, index in meshes[index].draws(last[index] == position ? requested : requested.intersection(.faces)) }
            placed = try meshes.enumerated().map { index, mesh throws(RenderingError) in
                let fills = !mesh.draws(requested).work.isDisjoint(with: [.solids, .curves])
                return try last[index] == nil ? viewport_body() : mesh.placed(from: camera.origin, filling: fills)
            }
            reached = try selected.map { index throws(RenderingError) in try meshes[index].reads(in: [.vertex, .fragment]) }.flatMap(\.self)
        }

        func stored(in graph: inout PassGraph) throws(RenderingError) -> Pass.Plan.Resource {
            let slice = try graph.scratch.allocate(placed.span)
            return .buffer(slice.buffer, offset: slice.offset, length: slice.byteCount, accesses: reached)
        }

        func raster(
            _ bodies: Pass.Plan.Resource, cut section: ViewportSection, showing work: viewport_batch_flags, from camera: ViewportCamera, size: SIMD2<Int>, keeping roles: Set<viewport_surface_role>,
            graph: inout PassGraph
        ) throws(RenderingError) -> ViewportSurfaces {
            try RenderingError.require(!roles.isDisjoint(with: [.positions, .depths]), .requiredInput)
            let view = try camera.views(over: size).local
            func plane(_ format: MTLPixelFormat, _ isKept: Bool) throws(RenderingError) -> (any MTLTexture)? {
                try isKept ? graph.texture(.plane(format, over: size, usage: [.renderTarget, .shaderRead]), label: "Viewport.Surfaces") : nil
            }
            let (positions, depths) = (try plane(.rgba32Float, roles.contains(.positions)), try plane(.depth32Float, roles.contains(.depths)))
            let points = positions.map { positions in Points.positions(positions, depths: depths) } ?? depths.map { depths in Points.depths(depths) }
            let surface = try ViewportSurfaces(
                points: RenderingError.require(points, or: .unmet(.requiredInput)), normals: plane(.rgba16Float, roles.contains(.normals)), identities: plane(.rg32Uint, roles.contains(.identities)),
                tint: plane(.rgba16Float, work.contains(.faces) && placed.contains { body in body.colors != 0 }), camera: camera, cuts: section.planes)
            let results: [viewport_surface_role: (any MTLTexture)?] = [.positions: positions, .depths: depths, .normals: surface.normals, .identities: surface.identities]
            var writing = surface.writing(results.compactMapValues(\.self))
            writing[Pass.Plan.Role(viewport_model_role.colors)] = surface.tint.map { texture in .texture(texture) }
            try graph.encode(plan(cut: section.record(seen: view, from: camera.origin), showing: work, size: size, reading: [.bodies: bodies], writing: writing))
            return surface
        }

        func plan(
            cut section: viewport_section, showing work: viewport_batch_flags, size: SIMD2<Int>, as layers: viewport_layers? = nil, colors: [SIMD4<Float>] = [],
            reading: [viewport_model_role: Pass.Plan.Resource], writing: [Pass.Plan.Role: Pass.Plan.Resource]
        ) throws(RenderingError) -> Pass.Plan {
            let requested = jobs.map { job in (triangles: job.triangles, work: job.work.intersection(work)) }
            let runs = requested.chunked { one, other in one.triangles == other.triangles && one.work == other.work }
            let batches = try runs.filter { run in !run[run.startIndex].1.isEmpty }.map { run throws(RenderingError) in
                let (triangles, flags) = run[run.startIndex]
                let limit = Int(UInt32.max / max(1, section.cut.count))
                try RenderingError.require(!flags.contains(.curves) || run.endIndex <= limit, .capacity(run.endIndex, limit: limit))
                return viewport_batch(first: UInt32(run.startIndex), count: UInt32(run.count), triangles: UInt32(triangles), work: flags)
            }
            let style = layers?.held.with { style in style.colors = UInt32(colors.count) }
            return unsafe Pass.Plan(viewport_model_plan, size: size, reading: Pass.Plan.Role.numbered(reading), writing: writing, library: EffectLibrary.planLibrary) {
                [shown, count = UInt32(placed.count)] arena in
                unsafe viewport_model(
                    section: section, bodies: count, shown: arena.buffer(shown), batches: arena.buffer(batches), layers: arena.stored(style), colors: arena.buffer(colors),
                    shown_count: UInt32(shown.count), batch_count: UInt32(batches.count))
            }
        }
    }

    public init(
        of meshes: [ViewportMesh], shown: [UInt32]? = nil, cut section: ViewportSection = ViewportSection(), showing work: viewport_batch_flags = .all, from camera: ViewportCamera, width: Int,
        height: Int, keeping roles: Set<viewport_surface_role> = [.depths, .normals, .identities], graph: inout PassGraph
    ) throws(RenderingError) {
        let model = try Model(meshes, shown: shown, cut: section, showing: work, from: camera, on: graph.commandQueue.device)
        let bodies = try model.stored(in: &graph)
        self = try model.raster(bodies, cut: section, showing: work, from: camera, size: SIMD2(width, height), keeping: roles, graph: &graph)
    }

    public func layered(
        _ meshes: [ViewportMesh], shown: [UInt32]? = nil, as layers: viewport_layers = .glass, colors: [SIMD4<Float>] = [], cut section: ViewportSection = ViewportSection(),
        before nearest: (any MTLTexture)? = nil, over picture: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        try RenderingError.requireMatchingExtent([points.texture, nearest].compactMap(\.self), picture)
        try RenderingError.require(none: viewport_identity.refusals(of: Double(colors.count), at: \.material))
        try RenderingError.require(colors.allSatisfy(\.isFinite), .parameters)
        let model = try Model(meshes, shown: shown, cut: section, showing: .faces, from: camera, on: picture.device)
        let cut = try section.record(seen: view, from: camera.origin)
        let bodies = Pass.Plan.Resource.array(model.placed, accesses: model.reached)
        @Sendable func laid(behind role: viewport_model_role, _ texture: any MTLTexture) throws(RenderingError) -> Pass {
            .plan(
                try model.plan(
                    cut: cut, showing: .faces, size: picture.extent, as: layers, colors: colors, reading: [.bodies: bodies, role: .texture(texture)],
                    writing: writing([viewport_model_role.picture: picture])))
        }
        return switch nearest {
        case let nearest?: [try laid(behind: .nearest, nearest)]
        case nil: try withDepths { _, depths throws(RenderingError) in try laid(behind: .scene, depths) }
        }
    }
}
