internal import Containers
internal import CoreGraphics
internal import Rendering
internal import ShadingLayout
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct FieldGridsTests {
    @Test func aGridPastItsRoomIsRefusedBeforeItIsSolved() {
        let frame = EffectFrame(size: CGSize(width: 100, height: 100)).with { frame in frame.grids = FieldGrids() }
        let heights = FieldPicture.made(FieldReading(Waves(), .height, cells: 129), holds: .data)
        #expect(throws: RenderingError.unmet(.capacity(16_641, limit: 16_384))) { try heights.rows(in: frame) }
    }
}
