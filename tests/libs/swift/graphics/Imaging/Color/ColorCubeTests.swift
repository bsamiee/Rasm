internal import CustomDump
internal import Foundation
internal import Imaging
internal import Rendering
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct ColorCubeTests {
    private func read(_ text: String) throws -> ColorCube {
        let url = try TemporaryFolder.current.url.appending(path: "look.cube")
        try Data(text.utf8).write(to: url)
        return try ColorCube(contentsOf: url)
    }

    @Test(.temporaryFolder) func aTableIsReadPastItsTitleAndNotesInTheOrderOfItsRows() throws {
        let samples = (0..<8).map { index in SIMD3<Float>(Float(index), -1, 0.5) }
        let rows = samples.map { sample in "\(sample.x) \(sample.y) \(sample.z)" }.joined(separator: "\n")
        let cube = try read("TITLE \"Look 3 of 1995\"\n# 1 2 3\nLUT_3D_SIZE 2\nDOMAIN_MIN -1 0 0\nDOMAIN_MAX 1 2 4 # stops\n\n\(rows)\n")
        expectNoDifference(cube, try ColorCube(size: 2, samples: samples, minimum: SIMD3(-1, 0, 0), maximum: SIMD3(1, 2, 4)))
    }

    @Test(.temporaryFolder) func oneRangeCountsForEveryChannel() throws {
        let cube = try read("LUT_3D_SIZE 1\nLUT_3D_INPUT_RANGE -0.5 2\n1 1 1")
        expectNoDifference(cube, try ColorCube(size: 1, samples: [.one], minimum: SIMD3(repeating: -0.5), maximum: SIMD3(repeating: 2)))
    }

    @Test(.temporaryFolder, arguments: ["LUT_3D_SIZE 1\nDOMAIN_MIN 0 0 0\nLUT_3D_INPUT_RANGE 0 1\n1 1 1", "LUT_3D_SIZE 1\nLUT_3D_SIZE 1\n1 1 1", "LUT_3D_SIZE 1\n1 1 one", "LUT_1D_SIZE 1\n1 1 1"])
    func aTableThatContradictsItselfIsRefused(text: String) {
        let error = #expect(throws: RenderingError.self) { try read(text) }
        #expect(error?.refusal?.reason == .malformed)
    }

    @Test(.temporaryFolder, arguments: ["LUT_3D_SIZE 1\nDOMAIN_MAX 0 1 1\n1 1 1", "LUT_3D_SIZE 2\n1 1 1"]) func aTableWithAnEmptyDomainOrMissingSamplesIsRefused(text: String) {
        #expect(throws: RenderingError.unmet(.parameters)) { try read(text) }
    }
}
