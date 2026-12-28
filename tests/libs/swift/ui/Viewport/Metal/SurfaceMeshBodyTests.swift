internal import Meshes
internal import TestSupport
internal import Testing
internal import simd

@testable internal import Viewport

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct SurfaceMeshBodyTests {
    private static let site = SIMD3<Double>(10_000, -7_000, 130)

    private static func building() async throws -> (mesh: SurfaceMesh, places: [SIMD3<Double>], triangles: [UInt32], parts: [UInt32]) {
        let faces: [[UInt32]] = [[0, 2, 3, 1], [4, 5, 7, 6], [0, 1, 5, 4], [2, 6, 7, 3], [0, 4, 6, 2], [1, 3, 7, 5]]
        let places = [0.0, 3].flatMap { x in (0..<8).map { corner in site + SIMD3(x + Double(corner & 1), Double(corner >> 1 & 1), Double(corner >> 2 & 1)) * 1.001 } }
        let rows = faces.flatMap { face in [9, 4].map { part in (part: UInt32(part), face: face.map { corner in corner + (part == 9 ? 0 : 8) }) } }.dropLast()
        let triangles = rows.flatMap { row in [0, 1, 2, 0, 2, 3].map { corner in row.face[corner] } }
        let parts = rows.flatMap { row in [row.part, row.part] }
        let slots = rows.enumerated().flatMap { index, row in repeatElement(row.part == 9 ? UInt32(index == 0 ? 0 : 3) : 1, count: 2) }
        return try await (SurfaceMesh(positions: .double(places), triangles: triangles, slots: slots, parts: parts, on: GPU.current.device), places, triangles, parts)
    }

    @Test func partsWhoseTrianglesAlternateStandTogetherAndEachKnowsWhetherItIsClosed() async throws {
        let (mesh, _, triangles, parts) = try await Self.building()
        let order = try #require(mesh.order)
        let (corners, names) = withExtendedLifetime(mesh) {
            let body = unsafe mesh.body
            return unsafe (Array(UnsafeBufferPointer(start: body.triangles, count: 3 * body.triangle_count)), Array(UnsafeBufferPointer(start: body.parts, count: body.triangle_count)))
        }
        #expect(mesh.parts.map(\.id) == [4, 9])
        #expect(mesh.parts.map(\.isClosed) == [false, true])
        #expect(mesh.parts.map(\.slot) == [1, 3])
        #expect(mesh.parts.map { part in Set(names[part.triangles]) } == [[4], [9]])
        #expect(corners == order.flatMap { triangle in triangles[(3 * Int(triangle))..<(3 * Int(triangle) + 3)] })
        #expect(names == order.map { triangle in parts[Int(triangle)] })
    }

    @Test func aSiteTenKilometersOutKeepsItsMicrometers() async throws {
        let (mesh, places, _, _) = try await Self.building()
        let positions = withExtendedLifetime(mesh) {
            let body = unsafe mesh.body
            return unsafe Array(UnsafeBufferPointer(start: body.positions, count: body.vertex_count))
        }
        let strayed = zip(positions, places).filter { position, place in simd_distance(mesh.origin + SIMD3(Double(position.x), Double(position.y), Double(position.z)), place) > 1e-6 }
        #expect(strayed.isEmpty)
        #expect(simd_distance(mesh.bounds.minimum, Self.site) < 1e-6)
    }
}
