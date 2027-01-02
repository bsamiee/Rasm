internal import CustomDump
internal import TestSupport
internal import Testing
internal import WindowServer

// --- [TESTS] ---------------------------------------------------------------------------

struct CaptureServiceTests {
    @Test(
        arguments: [
            (.success(3), .success(4), .success(3), [.backingStore]), (.failure(.refused), .success(4), .failure(.refused), [.backingStore]),
            (.failure(.noBackingStore), .success(4), .success(4), [.backingStore, .screenCaptureKit]),
            (.failure(.noBackingStore), .failure(.refused), .failure(.aggregate([.noBackingStore, .refused])), [.backingStore, .screenCaptureKit])
        ] as [(Result<Int, WindowServerError>, Result<Int, WindowServerError>, Result<Int, WindowServerError>, [CaptureMethod])]) func retriesOnlyAMissingBackingStoreAndPreservesBothFailures(
            window: Result<Int, WindowServerError>, screen: Result<Int, WindowServerError>, expected: Result<Int, WindowServerError>, calls: [CaptureMethod]
        ) async
    {
        let requested = Recorded<CaptureMethod>()
        func capture(_ source: CaptureMethod, _ reply: Result<Int, WindowServerError>) throws(WindowServerError) -> Int {
            requested.append(source)
            return try reply.get()
        }
        let result = await Result { () async throws(WindowServerError) in
            try await CaptureService.first(try capture(.backingStore, window), or: try capture(.screenCaptureKit, screen)) { $0 == .noBackingStore }
        }
        expectNoDifference(result, expected)
        expectNoDifference(requested.elements, calls)
    }

    @Test(arguments: [nil, Task.cancelCurrent] as [(@Sendable () -> Void)?]) func cancellationStopsTheAlternateCapture(beforeAttempt: (@Sendable () -> Void)?) async {
        let result = await Task {
            beforeAttempt?()
            func attempt() throws(WindowServerError) -> Int {
                Task.cancelCurrent()
                throw .noBackingStore
            }
            func alternate() -> Int {
                Issue.record("A cancelled capture tried another source")
                return 4
            }
            return await Result { () async throws(WindowServerError) in try await CaptureService.first(try attempt(), or: alternate()) { _ in true } }
        }.value
        expectNoDifference(result, .failure(.noBackingStore))
    }
}
