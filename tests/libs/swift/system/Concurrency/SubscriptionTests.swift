internal import CustomDump
internal import TestSupport
internal import Testing

@testable internal import Concurrency

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Step: Equatable, Sendable {
    case began(String, Int)
    case ended(String, Int)
    case removed(String)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct SubscriptionTests {
    private let steps = Recorded<Step>()

    private func follow(_ value: Int, key: String = "", until release: Deferred<Void, Never>? = nil, entering entered: Deferred<Void, Never>? = nil) async {
        steps.append(.began(key, value))
        entered?.resolve()
        _ = await release?.outcome()
        steps.append(.ended(key, value))
    }

    // --- [LATEST]

    @Test func aNewerValueBeginsOnlyAfterTheOlderBodyHasLeft() async throws {
        let (values, input) = AsyncStream<Int>.makeStream()
        let entered = [0, 1].map { _ in Deferred<Void, Never>() }
        let following = Task { await values.forEachLatest { value in await follow(value, until: value == 0 ? Deferred() : nil, entering: entered[value]) } }
        input.yield(0)
        try await entered[0].value()
        input.yield(1)
        try await entered[1].value()
        input.finish()
        await following.value
        expectNoDifference(steps.elements, [.began("", 0), .ended("", 0), .began("", 1), .ended("", 1)])
    }

    @Test func theLastBodyFinishesAfterItsSourceEnds() async throws {
        let (values, input) = AsyncStream<Int>.makeStream()
        let (entered, release) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let following = Task { await values.forEachLatest { value in await follow(value, until: release, entering: entered) } }
        input.yield(0)
        try await entered.value()
        input.finish()
        release.resolve()
        await following.value
        expectNoDifference(steps.elements, [.began("", 0), .ended("", 0)])
    }

    @Test func cancellingTheCallerEndsTheBodyBeforeTheCallReturns() async throws {
        let (values, input) = AsyncStream<Int>.makeStream()
        let entered = Deferred<Void, Never>()
        let following = Task {
            await values.forEachLatest { value in await follow(value, until: Deferred(), entering: entered) }
            return steps.elements
        }
        input.yield(0)
        try await entered.value()
        following.cancel()
        let log = await following.value
        expectNoDifference(log, [.began("", 0), .ended("", 0)])
    }

    @Test func aFailingSourceCancelsTheBodyAndThrowsItsFailure() async throws {
        let (values, input) = ThrowingStream<Int, CancellationError>.makeStream()
        let entered = Deferred<Void, Never>()
        let following = Task { try await values.forEachLatest { value in await follow(value, until: Deferred(), entering: entered) } }
        input.yield(0)
        try await entered.value()
        input.finish(throwing: CancellationError())
        await #expect(throws: CancellationError.self) { try await following.value }
        expectNoDifference(steps.elements, [.began("", 0), .ended("", 0)])
    }

    // --- [KEYED]

    @Test func onlyChangedKeysRestartAndEachDepartedKeyIsRemovedOnce() async throws {
        let (snapshots, input) = AsyncStream<[String: Int]>.makeStream()
        let entered = ["a0", "b0", "b1", "c0"].reduce(into: [String: Deferred<Void, Never>]()) { signals, name in signals[name] = Deferred() }
        let following = Task {
            await snapshots.forEachKeyed(removed: { key in steps.append(.removed(key)) }) { key, value in await follow(value, key: key, until: Deferred(), entering: entered["\(key)\(value)"]) }
        }
        input.yield(["a": 0])
        try await entered["a0"]?.value()
        input.yield(["a": 0, "b": 0])
        try await entered["b0"]?.value()
        input.yield(["a": 0, "b": 1])
        try await entered["b1"]?.value()
        input.yield(["b": 1, "c": 0])
        try await entered["c0"]?.value()
        following.cancel()
        await following.value
        let log = steps.elements
        expectNoDifference(Array(log.prefix(7)), [.began("a", 0), .began("b", 0), .ended("b", 0), .began("b", 1), .ended("a", 0), .removed("a"), .began("c", 0)])
        expectNoDifference(["b", "c"].map { key in log.count { step in step == .removed(key) } }, [1, 1])
        #expect(log.count == 11)
    }

    @Test func cancellingDuringReplacementRemovesTheRetiringKeyOnce() async throws {
        let (snapshots, input) = AsyncStream<[String: Int]>.makeStream()
        let (entered, retiring, leave) = (Deferred<Void, Never>(), Deferred<Void, Never>(), Deferred<Void, Never>())
        let following = Task {
            await snapshots.forEachKeyed(removed: { key in steps.append(.removed(key)) }) { key, value in
                steps.append(.began(key, value))
                entered.resolve()
                _ = await Deferred<Void, Never>().outcome()
                retiring.resolve()
                _ = await leave.wait()
                steps.append(.ended(key, value))
            }
        }
        input.yield(["a": 0])
        try await entered.value()
        input.yield(["a": 1])
        try await retiring.value()
        following.cancel()
        leave.resolve()
        await following.value
        expectNoDifference(steps.elements, [.began("a", 0), .ended("a", 0), .removed("a")])
    }

    @Test func finishingAKeyedSourceRetiresItsLastLiveSubscription() async throws {
        let (snapshots, input) = AsyncStream<[String: Int]>.makeStream()
        let entered = Deferred<Void, Never>()
        let following = Task { await snapshots.forEachKeyed(removed: { key in steps.append(.removed(key)) }) { key, value in await follow(value, key: key, until: Deferred(), entering: entered) } }
        input.yield(["a": 0])
        try await entered.value()
        input.finish()
        await following.value
        expectNoDifference(steps.elements, [.began("a", 0), .ended("a", 0), .removed("a")])
    }

    @Test func aReturnedBodyRunsAgainWithTheNextSnapshotHoldingItsKey() async {
        let executor = ManualExecutor()
        let (snapshots, input) = AsyncStream<[String: Int]>.makeStream()
        let following = Task(executorPreference: executor) { await snapshots.forEachKeyed { key, value in await follow(value, key: key) } }
        (0..<2).forEach { _ in
            input.yield(["a": 0])
            executor.runUntilIdle()
        }
        input.finish()
        executor.release()
        await following.value
        expectNoDifference(steps.elements, [.began("a", 0), .ended("a", 0), .began("a", 0), .ended("a", 0)])
    }
}
