internal import CustomDump
internal import Fixtures
internal import Rendering
internal import TestSupport
internal import Testing
internal import Vector
internal import VectorLayout

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct VectorContoursTests {
    @Test func morePathsThanTheFirstRequestHoldsAreAllTraced() async throws {
        let (device, side) = (try GPU.current.device, 65)
        let peaks = try device.texture(.r32, 2 * side + 1, 2 * side + 1) { x, y in x % 2 == 1 && y % 2 == 1 ? 1 : 0 }
        let lines = try await VectorContours(levels: [0.5]).traced(in: peaks, on: FrameRing(device: device))
        #expect(lines.count == side * side)
        expectNoDifference(lines.count { level, path in level != 0 || path.verbs.last != .close }, 0)
    }

    @Test func aFieldBelowItsLevelHasNoContour() async throws {
        let device = try GPU.current.device
        let flat = try device.texture(.r32, 8, 8) { _, _ in 0 }
        #expect(try await VectorContours(levels: [0.5]).traced(in: flat, on: FrameRing(device: device)).isEmpty)
    }
}
