internal import Algorithms
public import Meshes
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
internal import Synchronization
internal import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public enum MeshPositions: Sendable {
    case single([SIMD3<Float>])
    case double([SIMD3<Double>])

    var count: Int {
        switch self {
        case .single(let places): places.count
        case .double(let places): places.count
        }
    }

    var areFinite: Bool {
        switch self {
        case .single(let places): places.allSatisfy { place in (place.x + place.y + place.z).isFinite }
        case .double(let places): places.allSatisfy { place in (place.x + place.y + place.z).isFinite }
        }
    }

    subscript(place: Int) -> SIMD3<Double> {
        switch self {
        case .single(let places): SIMD3<Double>(places[place])
        case .double(let places): places[place]
        }
    }

    fileprivate func write(to storage: MeshStorage) -> SIMD3<Double> {
        switch self {
        case .single(let places):
            storage.write(places.lazy.map { place in packed_float3(place) }, to: .positions)
            return .zero
        case .double(let places):
            let origin = BoundingBox(places).center
            storage.write(places.lazy.map { place in packed_float3(SIMD3<Float>(place - origin)) }, to: .positions)
            return origin
        }
    }
}

public enum MeshAttribute<Value: BitwiseCopyable & Sendable>: Sendable {
    case vertices([Value])
    case corners([Value])

    var isByVertex: Bool {
        switch self {
        case .vertices: true
        case .corners: false
        }
    }

    fileprivate func fits(vertices: Int, corners: Int) -> Bool {
        switch self {
        case .vertices(let values): values.count == vertices
        case .corners(let values): values.count == corners
        }
    }
}

public struct SurfaceMesh: Sendable {
    public struct Part: Identifiable, Equatable, Sendable {
        public let id: UInt32
        public let triangles: Range<Int>
        public let bounds: BoundingBox
        public let isClosed: Bool
        public let slot: Int
    }

    private final class CornerNormals: Sendable {
        private let held = Mutex<MeshStorage?>(nil)

        @unsafe func column(of mesh: SurfaceMesh) -> UnsafePointer<packed_float3>? {
            let made = held.withLock { held in
                let made = held ?? Self.expanded(mesh)
                held = made
                return made
            }
            return switch made {
            case let made?: unsafe made.column(.normals)
            case nil: nil
            }
        }

        private static func expanded(_ mesh: SurfaceMesh) -> MeshStorage? {
            let made = try? MeshStorage([.normals: 3 * mesh.triangleCount], on: mesh.storage.buffer.device, label: "Viewport.CornerNormals")
            let normals: UnsafeMutableBufferPointer<packed_float3> = unsafe mesh.storage.rows(.normals)
            let corners: UnsafeMutableBufferPointer<UInt32> = unsafe mesh.storage.rows(.triangles)
            unsafe made?.write(corners.lazy.map { corner in unsafe normals[Int(corner)] }, to: .normals)
            return made
        }
    }

    public let origin: SIMD3<Double>
    public let bounds: BoundingBox
    public let parts: [Part]
    public let order: [UInt32]?
    public let slotCount: Int
    let drawnEdgeCount: Int
    let byVertex: viewport_vertex_flags
    let storage: MeshStorage
    private let outline: MeshStorage?
    private let cornerNormals = CornerNormals()

    // --- [CREATION]

    @concurrent public init(
        positions: MeshPositions, triangles: [UInt32], normals: MeshAttribute<SIMD3<Float>>? = nil, coordinates: MeshAttribute<SIMD2<Float>>? = nil, colors: MeshAttribute<SIMD4<Float>>? = nil,
        slots: [UInt32] = [], parts: [UInt32] = [], lines: [SIMD2<UInt32>] = [], values: [Float] = [], isOutlined: Bool = true, on device: any MTLDevice
    ) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        let (vertices, corners) = (positions.count, triangles.count)
        func fits(_ attribute: MeshAttribute<some BitwiseCopyable & Sendable>?) -> Bool { attribute?.fits(vertices: vertices, corners: corners) ?? true }
        let isStated = fits(normals) && fits(coordinates) && fits(colors) && (values.isEmpty || values.count == vertices)
        let isWhole = vertices > 0 && corners.isMultiple(of: 3) && triangles.allSatisfy { corner in corner < vertices }
        try RenderingError.require(isStated && isWhole && [slots, parts].allSatisfy { column in column.isEmpty || column.count == corners / 3 }, .parameters)

        let order = Self.grouping(parts)
        func arranged<Value>(_ column: [Value], width: Int = 1) -> [Value] {
            switch order {
            case let order? where !column.isEmpty: order.flatMap { triangle in column[(width * Int(triangle))..<(width * (Int(triangle) + 1))] }
            case .some, nil: column
            }
        }
        let arrangedTriangles = arranged(triangles, width: 3)
        func rows(_ attribute: MeshAttribute<some BitwiseCopyable & Sendable>?) -> Int { attribute.map { attribute in attribute.isByVertex ? vertices : corners } ?? 0 }
        let storage = try MeshStorage(
            [
                .positions: vertices, .triangles: corners, .normals: rows(normals), .coordinates: coordinates == nil ? 0 : corners, .slots: slots.count, .parts: parts.count, .colors: rows(colors),
                .values: values.count
            ], on: device)
        func write<Value, Row: BitwiseCopyable>(_ attribute: MeshAttribute<Value>?, to column: MeshStorage.Column, _ row: @escaping (Value) -> Row) {
            switch attribute {
            case .vertices(let values)?: storage.write(values.lazy.map(row), to: column)
            case .corners(let values)?: storage.write(arranged(values, width: 3).lazy.map(row), to: column)
            case nil: ()
            }
        }
        let origin = positions.write(to: storage)
        storage.write(arrangedTriangles, to: .triangles)
        write(normals, to: .normals) { normal in packed_float3(normal) }
        write(colors, to: .colors) { color in SIMD4<Float16>(color) }
        switch coordinates {
        case .vertices(let values)?: storage.write(arrangedTriangles.lazy.map { corner in values[Int(corner)] }, to: .coordinates)
        case .corners, nil: write(coordinates, to: .coordinates) { place in place }
        }
        storage.write(arranged(slots), to: .slots)
        storage.write(arranged(parts), to: .parts)
        storage.write(values, to: .values)
        let byVertex: viewport_vertex_flags = [normals?.isByVertex == true ? .normals : [], colors?.isByVertex == true ? .colors : []]
        try self.init(storage, from: origin, byVertex: byVertex, order: order, lines: lines, isOutlined: isOutlined)
    }

    init(
        _ storage: MeshStorage, from origin: SIMD3<Double> = .zero, byVertex: viewport_vertex_flags = [], order: [UInt32]? = nil, lines: [SIMD2<UInt32>] = [], isOutlined: Bool = true
    ) throws(RenderingError) {
        let faces = MeshFaces(storage)
        let vertices = storage.count(of: .positions)
        try RenderingError.require(storage.count(of: .triangles) > 0 || !lines.isEmpty, .requiredInput)
        try RenderingError.require(faces.areSound && lines.allSatisfy { line in line.max() < vertices }, .parameters)
        try RenderingError.checkCancellation()
        let outline = try isOutlined || !lines.isEmpty ? Self.outline(of: storage, byVertex: byVertex, lines: lines) : nil
        try RenderingError.checkCancellation()
        (self.storage, self.origin, self.byVertex, self.order, self.outline, drawnEdgeCount) = (storage, origin, byVertex, order, outline?.edges, outline?.drawn ?? 0)
        let slotCount = faces.slotCount
        (self.slotCount, parts) = (slotCount, faces.parts(from: origin, among: slotCount))
        bounds = parts.reduce(BoundingBox(lines.lazy.flatMap { line in [line.x, line.y] }.map { vertex in origin + SIMD3<Double>(faces.place(Int(vertex))) })) { held, part in held.union(part.bounds) }
    }

    private static func outline(of storage: MeshStorage, byVertex: viewport_vertex_flags, lines: [SIMD2<UInt32>]) throws(RenderingError) -> (edges: MeshStorage, drawn: Int) {
        let (vertices, corners) = (storage.count(of: .positions), storage.count(of: .triangles))
        let room = corners + lines.count
        try RenderingError.require(room < Int(UInt32.max) && vertices < Int(UInt32.max), .capacity(max(room, vertices), limit: Int(UInt32.max)))
        let found = try MeshStorage([.edges: room, .sides: corners, .marks: room], on: storage.buffer.device, label: "Viewport.FoundEdges")
        let counts = lines.withUnsafeBytes { ends -> viewport_edge_counts in
            let positions: UnsafePointer<packed_float3>? = unsafe storage.column(.positions)
            switch unsafe (positions, found.rows(.edges, as: viewport_edge.self).baseAddress) {
            case (let positions?, let edges?):
                let mesh = unsafe viewport_mesh(
                    positions: positions, triangles: storage.column(.triangles), lines: lines.isEmpty ? nil : ends.assumingMemoryBound(to: UInt32.self).baseAddress, normals: storage.column(.normals),
                    slots: storage.column(.slots), parts: storage.column(.parts), vertex_count: UInt32(vertices), triangle_count: UInt32(corners / 3), line_count: UInt32(lines.count),
                    by_vertex: byVertex.intersection(.normals))
                return withUnsafePointer(to: mesh) { mesh in unsafe viewport_edges_write(mesh, edges, found.rows(.sides, as: UInt32.self).baseAddress, found.rows(.marks, as: UInt32.self).baseAddress)
                }
            case (nil, _), (_, nil): return viewport_edge_counts()
            }
        }
        let written = Int(counts.written)
        try RenderingError.require(written > 0, .capacity(room, limit: 0))
        let edges = try MeshStorage([.edges: written, .sides: corners, .marks: lines.isEmpty ? 0 : written], on: storage.buffer.device, label: "Viewport.Edges")
        unsafe edges.write(found.rows(.edges, as: viewport_edge.self).prefix(written), to: .edges)
        unsafe edges.write(found.rows(.sides, as: UInt32.self), to: .sides)
        unsafe edges.write(found.rows(.marks, as: UInt32.self).prefix(edges.count(of: .marks)), to: .marks)
        return (edges, Int(counts.drawn))
    }

    private static func grouping(_ parts: [UInt32]) -> [UInt32]? {
        let runs = parts.chunked(by: ==)
        let isGrouped = Set(runs.lazy.compactMap(\.first)).count == runs.count
        return isGrouped ? nil : (0..<UInt32(parts.count)).sorted { first, second in parts[Int(first)] < parts[Int(second)] }
    }

    // --- [READING]

    public var vertexCount: Int { storage.count(of: .positions) }

    public var triangleCount: Int { storage.count(of: .triangles) / 3 }

    public var edgeCount: Int { outline?.count(of: .edges) ?? 0 }

    public var isClosed: Bool { parts.allSatisfy(\.isClosed) }

    public var hasColors: Bool { storage.count(of: .colors) > 0 }

    public var partCount: Int { Int(parts.lazy.map(\.id).max() ?? 0) + 1 }

    var buffers: [any MTLBuffer] { [storage.buffer, outline?.buffer].compactMap(\.self) }

    var placement: simd_double4x4 { simd_double4x4(SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(origin, 1)) }

    func addresses(from triangle: Int = 0) -> (positions: UInt64, triangles: UInt64, normals: UInt64, slots: UInt64, parts: UInt64, colors: UInt64) {
        (
            storage.address(of: .positions), storage.address(of: .triangles, at: 3 * triangle), storage.address(of: .normals, at: byVertex.contains(.normals) ? 0 : 3 * triangle),
            storage.address(of: .slots, at: triangle), storage.address(of: .parts, at: triangle), storage.address(of: .colors, at: byVertex.contains(.colors) ? 0 : 3 * triangle)
        )
    }

    func topology(after start: SIMD3<Int>) -> viewport_topology {
        viewport_topology(
            edges: outline?.address(of: .edges) ?? 0, sides: outline?.address(of: .sides) ?? 0, marks: outline?.address(of: .marks) ?? 0, attributes: storage.address(of: .values),
            first_edge: UInt32(clamping: start.x), first_triangle: UInt32(clamping: start.y), first_vertex: UInt32(clamping: start.z), drawn_edges: UInt32(clamping: drawnEdgeCount))
    }

    var segments: [(start: SIMD3<Double>, end: SIMD3<Double>)] {
        let faces = MeshFaces(storage)
        func place(_ vertex: UInt32) -> SIMD3<Double> { origin + SIMD3<Double>(faces.place(Int(vertex))) }
        return unsafe outline?.rows(.edges, as: viewport_edge.self).map { edge in (place(edge.ends.0), place(edge.ends.1)) } ?? []
    }

    @unsafe public var body: mesh_body {
        unsafe mesh_body(
            positions: storage.column(.positions), vertex_count: vertexCount, triangles: storage.column(.triangles), triangle_count: triangleCount,
            normals: byVertex.contains(.normals) ? cornerNormals.column(of: self) : storage.column(.normals), coordinates: storage.column(.coordinates), slots: storage.column(.slots),
            parts: storage.column(.parts), frame: nil)
    }
}

// --- [MEASURES] ------------------------------------------------------------------------

@safe private struct MeshFaces {
    private let places: UnsafeMutableBufferPointer<packed_float3>
    private let corners: UnsafeMutableBufferPointer<UInt32>
    private let slots: UnsafeMutableBufferPointer<UInt32>
    private let names: UnsafeMutableBufferPointer<UInt32>

    init(_ storage: MeshStorage) { unsafe (places, corners, slots, names) = (storage.rows(.positions), storage.rows(.triangles), storage.rows(.slots), storage.rows(.parts)) }

    var slotCount: Int { unsafe Int(slots.max() ?? 0) + 1 }

    var areSound: Bool {
        let count = unsafe UInt32(clamping: places.count)
        return unsafe corners.allSatisfy { corner in corner < count } && places.allSatisfy { place in (place.x + place.y + place.z).isFinite }
    }

    func place(_ vertex: Int) -> SIMD3<Float> {
        let held = unsafe places[vertex]
        return SIMD3(held.x, held.y, held.z)
    }

    private func corner(_ corner: Int) -> SIMD3<Float> { unsafe place(Int(corners[corner])) }

    // --- [PARTS]

    func parts(from origin: SIMD3<Double>, among slotCount: Int) -> [SurfaceMesh.Part] {
        let count = unsafe corners.count / 3
        let ranges = unsafe count == 0 ? [] : names.isEmpty ? [0..<count] : (0..<count).chunked(by: { first, second in unsafe names[first] == names[second] })
        return ranges.map { range in part(range, id: unsafe names.isEmpty ? 0 : names[range.lowerBound], from: origin, among: slotCount) }
    }

    private func part(_ triangles: Range<Int>, id: UInt32, from origin: SIMD3<Double>, among slotCount: Int) -> SurfaceMesh.Part {
        let range = (3 * triangles.lowerBound)..<(3 * triangles.upperBound)
        let least = range.reduce(SIMD3<Float>(repeating: .infinity)) { held, corner in simd_min(held, self.corner(corner)) }
        let most = range.reduce(SIMD3<Float>(repeating: -.infinity)) { held, corner in simd_max(held, self.corner(corner)) }
        let box = BoundingBox(minimum: origin + SIMD3<Double>(least), maximum: origin + SIMD3<Double>(most))
        return SurfaceMesh.Part(id: id, triangles: triangles, bounds: box, isClosed: encloses(range), slot: slotCount == 1 ? 0 : widestSlot(triangles, among: slotCount))
    }

    private static func key(_ place: SIMD3<Float>) -> UInt64 {
        let lanes = place + .zero
        return mixed(mixed(UInt64(lanes.x.bitPattern) << 32 | UInt64(lanes.y.bitPattern), 0x9E37_79B9_7F4A_7C15), UInt64(lanes.z.bitPattern))
    }

    private static func mixed(_ first: UInt64, _ second: UInt64) -> UInt64 {
        let product = (first ^ 0xA076_1D64_78BD_642F).multipliedFullWidth(by: second ^ 0xE703_7ED1_A0B4_28DB)
        return product.high ^ product.low
    }

    private func encloses(_ range: Range<Int>) -> Bool {
        range.reduce(UInt64.zero) { sum, corner in
            let (from, to) = (Self.key(self.corner(corner)), Self.key(self.corner(corner % 3 == 2 ? corner - 2 : corner + 1)))
            return from == to ? sum : from < to ? sum &+ Self.mixed(from, to) : sum &- Self.mixed(to, from)
        } == 0
    }

    private func widestSlot(_ triangles: Range<Int>, among slotCount: Int) -> Int {
        let areas = triangles.reduce(into: [Float](repeating: 0, count: slotCount)) { areas, triangle in
            let (a, b, c) = (corner(3 * triangle), corner(3 * triangle + 1), corner(3 * triangle + 2))
            unsafe areas[Int(slots[triangle])] += simd_length(simd_cross(b - a, c - a))
        }
        return areas.indices.max { first, second in areas[first] < areas[second] } ?? 0
    }
}
