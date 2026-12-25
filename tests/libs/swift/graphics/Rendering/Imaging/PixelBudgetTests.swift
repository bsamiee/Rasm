internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

struct PixelBudgetTests {
    @Test func theLastPixelThatFitsIsAdmittedAndTheNextIsNot() throws {
        let budget = PixelBudget(bytes: 4 * 100 * 50 + 3)
        try budget.admit(width: 100, height: 50, bytesPerPixel: 4)
        #expect(throws: RenderingError.unmet(.capacity(5_001, limit: 5_000))) { try budget.admit(width: 5_001, height: 1, bytesPerPixel: 4) }
        #expect(throws: RenderingError.unmet(.capacity(5_000, limit: 2_500))) { try budget.admit(width: 100, height: 50, bytesPerPixel: 8) }
    }

    @Test(arguments: [(Int.max, Int.max, 4), (Int.max, 2, 1), (1 << 32, 1 << 32, 16), (100_000, 100_000, 4)]) func sizesAFileCanOnlyClaimAreRefused(width: Int, height: Int, bytesPerPixel: Int) {
        #expect(throws: RenderingError.self) { try PixelBudget(bytes: 1 << 34).admit(width: width, height: height, bytesPerPixel: bytesPerPixel) }
    }

    @Test(arguments: [(0, 8, 4), (8, 0, 4), (8, 8, 0), (-8, -8, 4)]) func emptyPicturesAreNoMatterOfSize(width: Int, height: Int, bytesPerPixel: Int) {
        #expect(throws: RenderingError.unmet(.parameters)) { try PixelBudget(bytes: 1_000).admit(width: width, height: height, bytesPerPixel: bytesPerPixel) }
    }
}
