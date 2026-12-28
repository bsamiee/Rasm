internal import Testing
internal import simd

@testable internal import Viewport

// --- [TESTS] ---------------------------------------------------------------------------

struct SurfaceMeshTests {
    private static let corners = (0..<8).map { corner in SIMD3<Float>(Float(corner & 1), Float(corner >> 1 & 1), Float(corner >> 2 & 1)) }
    private static let faces: [[Int]] = [[0, 2, 3, 1], [4, 5, 7, 6], [0, 1, 5, 4], [2, 6, 7, 3], [0, 4, 6, 2], [1, 3, 7, 5]]

    private static func box(_ faces: [[Int]]) -> (measured: MeshFaces, triangles: Range<Int>) {
        let places = faces.flatMap { face in face.map { corner in corners[corner] } }
        let triangles = faces.indices.flatMap { index in [0, 1, 2, 0, 2, 3].map { corner in UInt32(4 * index + corner) } }
        return (MeshFaces(places: places, keys: places.map(MeshFaces.key), corners: triangles, slots: [], slotCount: 1), 0..<(2 * faces.count))
    }

    private static func isClosed(_ faces: [[Int]]) -> Bool {
        let (measured, triangles) = box(faces)
        return measured.part(triangles, id: 0, from: .zero).isClosed
    }

    @Test func aBoxWhoseFacesShareNoVertexIsClosed() { #expect(Self.isClosed(Self.faces)) }

    @Test(arguments: 0..<6) func aBoxWithoutOneFaceIsOpen(_ missing: Int) { #expect(!Self.isClosed(Self.faces.enumerated().filter { face in face.offset != missing }.map(\.element))) }

    @Test func aBoxWithOneFaceTurnedInsideOutIsOpen() { #expect(!Self.isClosed(Self.faces.enumerated().map { index, face in index == 3 ? face.reversed() : face })) }
}
