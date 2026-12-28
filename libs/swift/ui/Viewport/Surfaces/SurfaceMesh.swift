internal import Algorithms
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum MeshNormals: Sendable {
    case flat
    case vertices([SIMD3<Float>])
    case corners([SIMD3<Float>])
}

public struct SurfaceMesh: Sendable {
    public let bounds: BoundingBox
    public let isClosed: Bool
    public let triangleCount: Int
    public let slotCount: Int
    public let partCount: Int
    let storage: any MTLBuffer
    let addresses: (positions: UInt64, triangles: UInt64, normals: UInt64, slots: UInt64, parts: UInt64)

    public init(
        positions: [SIMD3<Float>], triangles: [UInt32], normals: MeshNormals = .flat, slots: [UInt32] = [], parts: [UInt32] = [], isClosed: Bool? = nil, on device: any MTLDevice
    ) throws(RenderingError) {
        let count = triangles.count / 3
        let bounds = BoundingBox(positions)
        let isPlaced = positions.allSatisfy { position in position.x.isFinite && position.y.isFinite && position.z.isFinite }
        try RenderingError.require(count > 0 && triangles.count.isMultiple(of: 3) && isPlaced && triangles.allSatisfy { corner in corner < positions.count }, .parameters)
        try RenderingError.require([slots, parts].allSatisfy { column in column.isEmpty || column.count == count }, .parameters)
        let directions = try Self.directions(normals, positions: positions, triangles: triangles)
        let columns = [
            Self.bytes(of: positions.map(packed_float3.init)), Self.bytes(of: triangles), Self.bytes(of: directions.map(packed_float3.init)), Self.bytes(of: slots), Self.bytes(of: parts)
        ]
        let storage = try device.buffer(copying: columns.flatMap(\.self).span, label: "Viewport.Mesh")
        let addresses = zip(columns, columns.lazy.map(\.count).reductions(0, +)).map { column, offset in column.isEmpty ? 0 : storage.gpuAddress + UInt64(offset) }
        self.storage = storage
        self.addresses = (addresses[0], addresses[1], addresses[2], addresses[3], addresses[4])
        self.bounds = bounds
        self.isClosed = isClosed ?? Self.encloses(positions, triangles)
        triangleCount = count
        slotCount = Int(slots.max() ?? 0) + 1
        partCount = Int(parts.max() ?? 0) + 1
    }

    // --- [COLUMNS]

    private static func directions(_ normals: MeshNormals, positions: [SIMD3<Float>], triangles: [UInt32]) throws(RenderingError) -> [SIMD3<Float>] {
        switch normals {
        case .flat: []
        case .vertices(let vertices) where vertices.count == positions.count: triangles.map { corner in vertices[Int(corner)] }
        case .corners(let corners) where corners.count == triangles.count: corners
        case .vertices, .corners: throw .unmet(.parameters)
        }
    }

    private static func bytes<Element: BitwiseCopyable>(of column: [Element]) -> [UInt8] { column.withUnsafeBytes { bytes in unsafe Array(bytes) } }

    // --- [VOLUME]

    static func encloses(_ positions: [SIMD3<Float>], _ triangles: [UInt32]) -> Bool {
        let places = positions.map(\.hashValue)
        let unpaired = triangles.indices.reduce(0) { sum, corner in
            let from = places[Int(triangles[corner])]
            let to = places[Int(triangles[corner % 3 == 2 ? corner - 2 : corner + 1])]
            let edge = from == to ? 0 : SIMD2(min(from, to), max(from, to)).hashValue
            return from < to ? sum &+ edge : sum &- edge
        }
        return unpaired == 0
    }
}
