internal import Testing
internal import simd

@testable internal import Viewport

// --- [TESTS] ---------------------------------------------------------------------------

struct SurfaceMeshTests {
    private static let corners = (0..<8).map { corner in SIMD3<Float>(Float(corner & 1), Float(corner >> 1 & 1), Float(corner >> 2 & 1)) }
    private static let faces: [[Int]] = [[0, 2, 3, 1], [4, 5, 7, 6], [0, 1, 5, 4], [2, 6, 7, 3], [0, 4, 6, 2], [1, 3, 7, 5]]

    private static func box(_ faces: some Collection<[Int]>) -> (positions: [SIMD3<Float>], triangles: [UInt32]) {
        (faces.flatMap { face in face.map { corners[$0] } }, faces.indices.enumerated().flatMap { index, _ in [0, 1, 2, 0, 2, 3].map { UInt32(4 * index + $0) } })
    }

    @Test func aBoxWhoseFacesShareNoVertexEnclosesAVolume() {
        let (positions, triangles) = Self.box(Self.faces)
        #expect(SurfaceMesh.encloses(positions, triangles))
    }

    @Test(arguments: 0..<6) func aBoxWithoutOneFaceIsOpen(_ missing: Int) {
        let (positions, triangles) = Self.box(Self.faces.enumerated().filter { $0.offset != missing }.map(\.element))
        #expect(!SurfaceMesh.encloses(positions, triangles))
    }

    @Test func aBoxWithOneFaceTurnedInsideOutEnclosesNothing() {
        let (positions, triangles) = Self.box(Self.faces.enumerated().map { index, face in index == 3 ? face.reversed() : face })
        #expect(!SurfaceMesh.encloses(positions, triangles))
    }
}
