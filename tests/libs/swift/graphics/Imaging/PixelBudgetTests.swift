internal import Imaging
internal import Rendering
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private actor Load {
    private var held = 0
    private(set) var most = 0

    func change(by bytes: Int) {
        held += bytes
        most = max(most, held)
    }
}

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

    @Test func picturesDecodedTogetherNeverHoldMoreThanTheBudget() async throws {
        let (budget, load) = (PixelBudget(bytes: 10), Load())
        try await withThrowingTaskGroup(of: Void.self) { group in
            [6, 4, 5, 10, 1, 9, 2].forEach { share in
                group.addTask {
                    try await budget.holding(share) { () async throws(RenderingError) in
                        await load.change(by: share)
                        await Task.yield()
                        await load.change(by: -share)
                    }
                }
            }
            try await group.waitForAll()
        }
        let most = await load.most
        #expect(1...10 ~= most)
    }

    @Test func aShareNobodyCanEverHaveIsRefused() async {
        await #expect(throws: RenderingError.unmet(.capacity(11, limit: 10))) { try await PixelBudget(bytes: 10).holding(11) { () throws(RenderingError) in } }
    }
}
