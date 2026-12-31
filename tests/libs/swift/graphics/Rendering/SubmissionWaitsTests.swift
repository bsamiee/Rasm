internal import Synchronization
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Link: Hashable {
    case first
    case second

    var next: Self { self == .first ? .second : .first }

    func found() async throws(RenderingError) -> Int {
        try await SubmissionWaits.retrying { waits throws(RenderingError) in try waits.value(for: self) { () async throws(RenderingError) in try await next.found() } }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct SubmissionWaitsTests {
    @Test func equalNumbersOfDifferentTypesResolveIndependently() async throws {
        let values = try await SubmissionWaits.retrying { waits throws(RenderingError) in
            let signed = try waits.value(for: Int(1)) { () async throws(RenderingError) in 7 }
            let unsigned = try waits.value(for: UInt(1)) { () async throws(RenderingError) in 11 }
            return [signed, unsigned]
        }
        #expect(values == [7, 11])
    }

    @Test func workThatMissesAValueRunsOnceMoreWithTheValueFound() async throws {
        let finds = Mutex(0)
        var attempts = 0
        let value = try await SubmissionWaits.retrying { waits throws(RenderingError) in
            attempts += 1
            return try waits.value(for: "blur") { () async throws(RenderingError) in
                finds.withLock { $0 += 1 }
                return 7
            }
        }
        #expect(value == 7)
        #expect(attempts == 2)
        #expect(finds.withLock(\.self) == 1)
    }

    @Test func aFailureNoValueWouldCureEndsTheWorkAtOnce() async {
        var attempts = 0
        await #expect(throws: RenderingError.unmet(.parameters)) {
            try await SubmissionWaits.retrying { waits throws(RenderingError) in
                attempts += 1
                _ = waits.ready(.init("blur", as: Int.self), requiring: .requiredInput) { () async throws(RenderingError) -> Int in throw .metal4Unsupported }
                throw .unmet(.parameters)
            }
        }
        #expect(attempts == 1)
    }

    @Test func aValueThatCannotBeFoundEndsTheWorkWithItsOwnFailure() async {
        await #expect(throws: RenderingError.metal4Unsupported) {
            try await SubmissionWaits.retrying { waits throws(RenderingError) in try waits.value(for: "blur") { () async throws(RenderingError) -> Int in throw .metal4Unsupported } }
        }
    }

    @Test(.timeLimit(.minutes(1))) func aValueThatWaitsForItselfIsRefused() async {
        let refused = await #expect(throws: RenderingError.self) { try await Link.first.found() }
        #expect(refused?.refusal?.reason == .circular)
    }
}
