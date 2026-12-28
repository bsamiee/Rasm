internal import Imaging
internal import Rendering
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct PixelBudgetTests {
    @Test(
        arguments: [
            (100, 50, 4, .success(true)), (5_001, 1, 4, .failure(.unmet(.capacity(5_001, limit: 5_000)))), (100, 50, 8, .failure(.unmet(.capacity(5_000, limit: 2_500)))),
            (.max, .max, 4, .failure(.unmet(.capacity(.max, limit: 5_000)))), (1 << 32, 1 << 32, 16, .failure(.unmet(.capacity(.max, limit: 1_250)))), (0, 8, 4, .failure(.unmet(.parameters))),
            (8, 0, 4, .failure(.unmet(.parameters))), (8, 8, 0, .failure(.unmet(.parameters))), (-8, -8, 4, .failure(.unmet(.parameters)))
        ] as [(Int, Int, Int, Result<Bool, RenderingError>)]) func admitsThePicturesWhosePixelsAllFit(width: Int, height: Int, bytesPerPixel: Int, expected: Result<Bool, RenderingError>)
    {
        let admitted = Result { () throws(RenderingError) in try PixelBudget(bytes: 20_003).admit(width: width, height: height, bytesPerPixel: bytesPerPixel) }
        #expect(admitted.map { _ in true } == expected)
    }
}
