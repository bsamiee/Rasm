internal import Metal
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

struct RendererTests {
    @Test(arguments: [
        (MTLSize(width: 4_294_967_295, height: 1, depth: 1), 1, true), (MTLSize(width: 4_294_967_296, height: 1, depth: 1), 1, false), (MTLSize(width: 1, height: 4_294_967_296, depth: 1), 1, false),
        (MTLSize(width: 1, height: 1, depth: 4_294_967_296), 1, false), (MTLSize(width: 134_217_728, height: 1, depth: 1), 32, false), (MTLSize(width: 0, height: 1, depth: 1), 1, false),
        (MTLSize(width: -1, height: 1, depth: 1), 1, false)
    ]) func refusesAGridMetalWouldCutShort(_ extent: MTLSize, _ group: Int, _ accepted: Bool) { #expect(Renderer.isCountable(extent, by: MTLSize(width: group, height: 1, depth: 1)) == accepted) }
}
