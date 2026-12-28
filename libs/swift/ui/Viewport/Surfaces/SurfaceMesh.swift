internal import Algorithms
internal import Concurrency
public import Meshes
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
internal import ViewportLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

public enum MeshPositions: Sendable {
    case single([SIMD3<Float>])
    case double([SIMD3<Double>])

    fileprivate var local: (origin: SIMD3<Double>, places: [SIMD3<Float>]) {
        switch self {
        case .single(let places): return (.zero, places)
        case .double(let places):
            let origin = BoundingBox(places).center
            return (origin, places.map { place in SIMD3<Float>(place - origin) })
        }
    }
}

public enum MeshAttribute<Value: BitwiseCopyable & Sendable>: Sendable {
    case vertices([Value])
    case corners([Value])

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

    public let origin: SIMD3<Double>
    public let bounds: BoundingBox
    public let parts: [Part]
    public let order: [UInt32]?
    public let vertexCount: Int
    public let triangleCount: Int
    public let slotCount: Int
    public let edgeCount: Int
    let drawnEdgeCount: Int
    let storage: any MTLBuffer
    private let columns: (triangles: Int, normals: Int?, coordinates: Int?, slots: Int?, parts: Int?, colors: Int?, edges: Int?, sides: Int?, marks: Int?, values: Int?)

    @concurrent public init(
        positions: MeshPositions, triangles: [UInt32], normals: MeshAttribute<SIMD3<Float>>? = nil, coordinates: MeshAttribute<SIMD2<Float>>? = nil, colors: MeshAttribute<SIMD4<Float>>? = nil,
        slots: [UInt32] = [], parts: [UInt32] = [], lines: [SIMD2<UInt32>] = [], values: [Float] = [], isOutlined: Bool = true, on device: any MTLDevice
    ) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        let (origin, places) = positions.local
        let count = triangles.count / 3
        let isPlaced = places.allSatisfy { place in place.x.isFinite && place.y.isFinite && place.z.isFinite }
        let isDrawn =
            (count > 0 || !lines.isEmpty) && triangles.count.isMultiple(of: 3) && triangles.allSatisfy { corner in corner < places.count } && lines.allSatisfy { line in line.max() < places.count }
        func fits(_ attribute: MeshAttribute<some BitwiseCopyable & Sendable>?) -> Bool { attribute?.fits(vertices: places.count, corners: triangles.count) ?? true }
        let isStated = fits(normals) && fits(coordinates) && fits(colors) && (values.isEmpty || values.count == places.count)
        try RenderingError.require(isPlaced && isDrawn && isStated && [slots, parts].allSatisfy { column in column.isEmpty || column.count == count }, .parameters)

        let order = Self.grouping(parts)
        func arranged<Value>(_ column: [Value], width: Int = 1) -> [Value] {
            switch order {
            case let order? where !column.isEmpty: order.flatMap { triangle in column[(width * Int(triangle))..<(width * (Int(triangle) + 1))] }
            case .some, nil: column
            }
        }
        let (corners, slots, parts) = (arranged(triangles, width: 3), arranged(slots), arranged(parts))
        let packed = places.map { place in packed_float3(place) }
        func cornered<Value>(_ attribute: MeshAttribute<Value>) -> [Value] {
            switch attribute {
            case .vertices(let values): corners.map { corner in values[Int(corner)] }
            case .corners(let values): arranged(values, width: 3)
            }
        }
        let net =
            try isOutlined || !lines.isEmpty
            ? Self.edges(
                of: packed, corners: corners, lines: lines, normals: normals.map { normals in cornered(normals).map { normal in packed_float3(normal) } } ?? [], slots: slots, parts: parts) : nil

        let lengths: [Int?] = [
            MemoryLayout<packed_float3>.stride * places.count, MemoryLayout<UInt32>.stride * corners.count, normals.map { _ in MemoryLayout<packed_float3>.stride * corners.count },
            coordinates.map { _ in MemoryLayout<SIMD2<Float>>.stride * corners.count }, slots.isEmpty ? nil : MemoryLayout<UInt32>.stride * count,
            parts.isEmpty ? nil : MemoryLayout<UInt32>.stride * count, colors.map { _ in MemoryLayout<SIMD4<Float16>>.stride * corners.count },
            net.map { net in MemoryLayout<viewport_edge>.stride * net.edges.count }, net.map { net in MemoryLayout<UInt32>.stride * net.sides.count },
            lines.isEmpty ? nil : net.map { net in MemoryLayout<UInt32>.stride * net.edges.count }, values.isEmpty ? nil : MemoryLayout<Float>.stride * values.count
        ]
        let starts = lengths.reductions(0) { start, length in start + ((length ?? 0) + 15) / 16 * 16 }
        let held = zip(lengths, starts).map { length, start in length.map { _ in start } }
        let storage = try device.buffer(of: SIMD4<Float>.self, count: starts[lengths.count] / 16, options: .storageModeShared, label: "Viewport.Mesh")
        func write<Column: Collection>(_ column: Column, at start: Int) where Column.Element: BitwiseCopyable {
            let bytes = column.count * MemoryLayout<Column.Element>.stride
            let destination = unsafe UnsafeMutableRawBufferPointer(start: storage.contents().advanced(by: start), count: bytes)
            _ = unsafe destination.initializeMemory(as: Column.Element.self, fromContentsOf: column)
        }
        func writeCorners<Value, Row: BitwiseCopyable>(_ attribute: MeshAttribute<Value>?, at start: Int, as row: @escaping (Value) -> Row) {
            switch attribute {
            case .vertices(let values)?: write(corners.lazy.map { corner in row(values[Int(corner)]) }, at: start)
            case .corners(let values)?: write(arranged(values, width: 3).lazy.map(row), at: start)
            case nil: ()
            }
        }
        write(packed, at: starts[0])
        write(corners, at: starts[1])
        writeCorners(normals, at: starts[2]) { normal in packed_float3(normal) }
        writeCorners(coordinates, at: starts[3]) { place in place }
        write(slots, at: starts[4])
        write(parts, at: starts[5])
        writeCorners(colors, at: starts[6]) { color in SIMD4<Float16>(color) }
        write(net?.edges ?? [], at: starts[7])
        write(net?.sides ?? [], at: starts[8])
        write(lines.isEmpty ? [] : net?.marks ?? [], at: starts[9])
        write(values, at: starts[10])

        let slotCount = Int(slots.max() ?? 0) + 1
        let faces = MeshFaces(places: places, keys: places.map(MeshFaces.key), corners: corners, slots: slots, slotCount: slotCount)
        let ranges = count == 0 ? [] : parts.isEmpty ? [0..<count] : (0..<count).chunked(by: { first, second in parts[first] == parts[second] })
        let measured = ranges.map { range in faces.part(range, id: parts.isEmpty ? 0 : parts[range.lowerBound], from: origin) }
        (self.origin, self.order, self.storage, self.slotCount) = (origin, order, storage, slotCount)
        (vertexCount, triangleCount, edgeCount, drawnEdgeCount) = (places.count, count, net?.edges.count ?? 0, net?.drawn ?? 0)
        columns = (starts[1], held[2], held[3], held[4], held[5], held[6], held[7], held[8], held[9], held[10])
        self.parts = measured
        let drawn = BoundingBox(lines.lazy.flatMap { line in [line.x, line.y] }.map { vertex in origin + SIMD3<Double>(places[Int(vertex)]) })
        bounds = measured.reduce(drawn) { held, part in held.union(part.bounds) }
    }

    private static func edges(
        of places: [packed_float3], corners: [UInt32], lines: [SIMD2<UInt32>], normals: [packed_float3], slots: [UInt32], parts: [UInt32]
    ) throws(RenderingError) -> (edges: [viewport_edge], drawn: Int, sides: [UInt32], marks: [UInt32]) {
        let (vertices, triangles, room) = (places.count, corners.count / 3, corners.count + lines.count)
        try RenderingError.require(room < Int(UInt32.max), .capacity(room, limit: Int(UInt32.max)))
        let ends = lines.flatMap { line in [line.x, line.y] }
        var (sides, marks, counts) = ([UInt32](repeating: 0, count: corners.count), [UInt32](repeating: 0, count: room), viewport_edge_counts())
        func found<Element>(_ column: [Element], _ body: (UnsafePointer<Element>?) -> Void) { unsafe column.withUnsafeBufferPointer { held in unsafe body(held.isEmpty ? nil : held.baseAddress) } }
        let edges = unsafe [viewport_edge](unsafeUninitializedCapacity: room) { edges, count in
            unsafe found(places) { places in
                unsafe found(corners) { corners in
                    unsafe found(ends) { ends in
                        unsafe found(normals) { normals in
                            unsafe found(slots) { slots in
                                unsafe found(parts) { parts in
                                    switch unsafe (places, edges.baseAddress) {
                                    case (let positions?, let edges?):
                                        let mesh = unsafe viewport_mesh(
                                            positions: positions, triangles: corners, lines: ends, normals: normals, slots: slots, parts: parts, vertex_count: UInt32(vertices),
                                            triangle_count: UInt32(triangles), line_count: UInt32(lines.count), by_vertex: [])
                                        counts = unsafe withUnsafePointer(to: mesh) { mesh in unsafe viewport_edges_write(mesh, edges, &sides, &marks) }
                                    case (nil, _), (_, nil): ()
                                    }
                                }
                            }
                        }
                    }
                }
            }
            count = Int(counts.written)
        }
        try RenderingError.require(!edges.isEmpty, .capacity(room, limit: 0))
        return (edges, Int(counts.drawn), sides, Array(marks.prefix(edges.count)))
    }

    private static func grouping(_ parts: [UInt32]) -> [UInt32]? {
        let runs = parts.chunked(by: ==)
        let isGrouped = Set(runs.lazy.compactMap(\.first)).count == runs.count
        return isGrouped ? nil : (0..<UInt32(parts.count)).sorted { first, second in parts[Int(first)] < parts[Int(second)] }
    }

    public var isClosed: Bool { parts.allSatisfy(\.isClosed) }

    public var hasColors: Bool { columns.colors != nil }

    public var partCount: Int { Int(parts.lazy.map(\.id).max() ?? 0) + 1 }

    // --- [READING]

    var placement: simd_double4x4 { simd_double4x4(SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(origin, 1)) }

    func addresses(from triangle: Int = 0) -> (positions: UInt64, triangles: UInt64, normals: UInt64, slots: UInt64, parts: UInt64, colors: UInt64) {
        func address(_ start: Int?, stride: Int) -> UInt64 { start.map { start in storage.gpuAddress + UInt64(start + triangle * stride) } ?? 0 }
        let index = MemoryLayout<UInt32>.stride
        return (
            storage.gpuAddress, address(columns.triangles, stride: 3 * index), address(columns.normals, stride: 3 * MemoryLayout<packed_float3>.stride), address(columns.slots, stride: index),
            address(columns.parts, stride: index), address(columns.colors, stride: 3 * MemoryLayout<SIMD4<Float16>>.stride)
        )
    }

    func topology(after start: SIMD3<Int>) -> viewport_topology {
        func address(_ start: Int?) -> UInt64 { start.map { start in storage.gpuAddress + UInt64(start) } ?? 0 }
        return viewport_topology(
            edges: address(columns.edges), sides: address(columns.sides), marks: address(columns.marks), attributes: address(columns.values), first_edge: UInt32(clamping: start.x),
            first_triangle: UInt32(clamping: start.y), first_vertex: UInt32(clamping: start.z), drawn_edges: UInt32(clamping: drawnEdgeCount))
    }

    var segments: [(start: SIMD3<Double>, end: SIMD3<Double>)] {
        let edges: UnsafePointer<viewport_edge>? = unsafe column(at: columns.edges)
        let places: UnsafePointer<packed_float3>? = unsafe column(at: 0)
        func place(_ vertex: UInt32, in places: UnsafePointer<packed_float3>) -> SIMD3<Double> {
            let stored = unsafe places[Int(vertex)]
            return origin + SIMD3(Double(stored.x), Double(stored.y), Double(stored.z))
        }
        return switch unsafe (edges, places) {
        case (let edges?, let places?): (0..<edgeCount).map { index in unsafe (place(edges[index].ends.0, in: places), place(edges[index].ends.1, in: places)) }
        case (nil, _), (_, nil): []
        }
    }

    @unsafe public var body: mesh_body {
        unsafe mesh_body(
            positions: column(at: 0), vertex_count: vertexCount, triangles: column(at: columns.triangles), triangle_count: triangleCount, normals: column(at: columns.normals),
            coordinates: column(at: columns.coordinates), slots: column(at: columns.slots), parts: column(at: columns.parts), frame: nil)
    }

    @unsafe private func column<Element>(at start: Int?) -> UnsafePointer<Element>? {
        unsafe start.map { start in unsafe UnsafePointer(storage.contents().advanced(by: start).assumingMemoryBound(to: Element.self)) }
    }
}

// --- [MEASURES] ------------------------------------------------------------------------

struct MeshFaces {
    let places: [SIMD3<Float>]
    let keys: [UInt64]
    let corners: [UInt32]
    let slots: [UInt32]
    let slotCount: Int

    static func key(_ place: SIMD3<Float>) -> UInt64 {
        let lanes = place + .zero
        return mixed(mixed(UInt64(lanes.x.bitPattern) << 32 | UInt64(lanes.y.bitPattern), 0x9E37_79B9_7F4A_7C15), UInt64(lanes.z.bitPattern))
    }

    private static func mixed(_ first: UInt64, _ second: UInt64) -> UInt64 {
        let product = (first ^ 0xA076_1D64_78BD_642F).multipliedFullWidth(by: second ^ 0xE703_7ED1_A0B4_28DB)
        return product.high ^ product.low
    }

    func part(_ triangles: Range<Int>, id: UInt32, from origin: SIMD3<Double>) -> SurfaceMesh.Part {
        let range = (3 * triangles.lowerBound)..<(3 * triangles.upperBound)
        let least = range.reduce(SIMD3<Float>(repeating: .infinity)) { held, corner in simd_min(held, places[Int(corners[corner])]) }
        let most = range.reduce(SIMD3<Float>(repeating: -.infinity)) { held, corner in simd_max(held, places[Int(corners[corner])]) }
        let box = BoundingBox(minimum: origin + SIMD3<Double>(least), maximum: origin + SIMD3<Double>(most))
        return SurfaceMesh.Part(id: id, triangles: triangles, bounds: box, isClosed: encloses(range), slot: slots.isEmpty ? 0 : widestSlot(triangles))
    }

    private func encloses(_ range: Range<Int>) -> Bool {
        range.reduce(UInt64.zero) { sum, corner in
            let from = keys[Int(corners[corner])]
            let to = keys[Int(corners[corner % 3 == 2 ? corner - 2 : corner + 1])]
            return from == to ? sum : from < to ? sum &+ Self.mixed(from, to) : sum &- Self.mixed(to, from)
        } == 0
    }

    private func widestSlot(_ triangles: Range<Int>) -> Int {
        let areas = triangles.reduce(into: [Float](repeating: 0, count: slotCount)) { areas, triangle in
            let (a, b, c) = (places[Int(corners[3 * triangle])], places[Int(corners[3 * triangle + 1])], places[Int(corners[3 * triangle + 2])])
            areas[Int(slots[triangle])] += simd_length(simd_cross(b - a, c - a))
        }
        return areas.indices.max { first, second in areas[first] < areas[second] } ?? 0
    }
}
