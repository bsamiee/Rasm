internal import Concurrency
internal import CustomDump
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Imaging

// --- [TESTS] ---------------------------------------------------------------------------

struct PixelBudgetTests {
    @Test(
        arguments: [
            (100, 50, 4, .success(20_000)), (5_001, 1, 4, .failure(.unmet(.capacity(5_001, limit: 5_000)))), (100, 50, 8, .failure(.unmet(.capacity(5_000, limit: 2_500)))),
            (.max, .max, 4, .failure(.unmet(.capacity(.max, limit: 5_000)))), (1 << 32, 1 << 32, 16, .failure(.unmet(.capacity(.max, limit: 1_250)))), (0, 8, 4, .failure(.unmet(.parameters))),
            (8, 0, 4, .failure(.unmet(.parameters))), (8, 8, 0, .failure(.unmet(.parameters))), (-8, -8, 4, .failure(.unmet(.parameters)))
        ] as [(Int, Int, Int, Result<Int, RenderingError>)]) func admitsThePicturesWhosePixelsAllFit(width: Int, height: Int, bytesPerPixel: Int, expected: Result<Int, RenderingError>)
    {
        let admitted = Result { () throws(RenderingError) in try PixelBudget(bytes: 20_003).admit(width: width, height: height, bytesPerPixel: bytesPerPixel) }
        #expect(admitted == expected)
    }

    @Test(arguments: [-1, 11]) func aShareTheWholeBudgetCannotHoldIsRefused(share: Int) async {
        await #expect(throws: RenderingError.unmet(.capacity(share, limit: 10))) { try await PixelBudget(bytes: 10).reserve(share) }
    }

    @Test func aSmallShareWaitsBehindALargeOneUntilThatLeaves() async throws {
        let (budget, executor) = (PixelBudget(bytes: 10), ManualExecutor())
        defer { executor.release() }
        let held = try await budget.reserve(6)
        defer { extendLifetime(held) }
        let entered = Recorded<Int>()
        let waiting = [5, 4].map { share in Task(executorPreference: executor) { try await budget.holding(share) { () async throws(RenderingError) in entered.append(share) } } }
        executor.runUntilIdle()
        expectNoDifference(entered.elements, [])
        waiting[0].cancel()
        executor.runUntilIdle()
        expectNoDifference(entered.elements, [4])
        await #expect(throws: RenderingError.cancelled) { try await waiting[0].value }
        try await waiting[1].value
    }

    @Test func aCancelledHolderKeepsItsShareUntilItsWorkReturns() async throws {
        let (budget, executor) = (PixelBudget(bytes: 10), ManualExecutor())
        defer { executor.release() }
        let (working, entered) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let holder = Task(executorPreference: executor) { try await budget.holding(6) { () async throws(RenderingError) in _ = await working.wait() } }
        executor.runUntilIdle()
        let next = Task(executorPreference: executor) { try await budget.holding(5) { () async throws(RenderingError) in _ = entered.resolve() } }
        holder.cancel()
        executor.runUntilIdle()
        #expect(!entered.isResolved)
        working.resolve()
        executor.runUntilIdle()
        #expect(entered.isResolved)
        try await holder.value
        try await next.value
    }

    @Test func aShareGrantedToATaskThatLeftComesBackWhole() async throws {
        let (budget, executor) = (PixelBudget(bytes: 10), ManualExecutor())
        defer { executor.release() }
        var held: Reservation? = try await budget.reserve(6)
        let waiting = Task(executorPreference: executor) { try await budget.holding(5) { () async throws(RenderingError) in Issue.record("A cancelled task entered its work") } }
        executor.runUntilIdle()
        extendLifetime(held.take())
        waiting.cancel()
        executor.runUntilIdle()
        await #expect(throws: RenderingError.cancelled) { try await waiting.value }
        let entered = Deferred<Void, Never>()
        let whole = Task(executorPreference: executor) { try await budget.holding(10) { () async throws(RenderingError) in _ = entered.resolve() } }
        executor.runUntilIdle()
        #expect(entered.isResolved)
        try await whole.value
    }
}
