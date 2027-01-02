internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
internal import CustomDump
internal import Foundation
internal import Processes
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

@testable internal import AccessibilityControl

// --- [FIXTURES] ------------------------------------------------------------------------

private let refusals: [(status: AXError, call: AccessibilityCall, expected: AccessibilityError)] = [
    (.apiDisabled, .read, .accessibility(AccessibilityStatus(.apiDisabled))), (.invalidUIElement, .read, .notOpen), (.cannotComplete, .read, .unanswered),
    (.cannotComplete, .action, .unansweredMayHaveRun)
]

private let silences: [(timeout: Duration, elapsed: Duration, age: Duration?, retryAfter: Duration?)] = [
    (.milliseconds(80), .zero, nil, nil), (.milliseconds(80), .milliseconds(39), .milliseconds(999), nil), (.milliseconds(80), .milliseconds(40), nil, .seconds(5)),
    (.milliseconds(80), .milliseconds(80), nil, .seconds(5)), (.milliseconds(200), .milliseconds(80), nil, nil), (.zero, .seconds(2), nil, nil), (.milliseconds(80), .zero, .seconds(1), .seconds(5))
]

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ProcessRequestsTests {
    private let process = ProcessInstance(pid: 701, started: 100)

    // --- [CLIENTS]

    @Test func anElementBelongsToOneClientReceiverAndOwnerIncarnation() async throws {
        let (current, previous, host) = (ProcessInstance(pid: 501, started: 100), ProcessInstance(pid: 501, started: 99), ProcessInstance(pid: 502, started: 100))
        let hostedRaw = ProcessRequests(pid: 503).application
        var calls = HostCalls.synthetic(current, host)
        calls.processes = { element in (element == hostedRaw ? host.pid : current.pid, current.pid) }
        let (peer, client) = (AccessibilityClient(clock: HeldClock.stopped, calls: calls), AccessibilityClient(clock: HeldClock.stopped, calls: calls))
        defer {
            await peer.finish()
            await client.finish()
        }
        let independent = try peer.application(current)
        let bound = try client.application(current)
        let hosted = try client.element(hostedRaw)
        let transferred = Element(element: bound.rawValue, client: client, process: current, owner: previous)
        expectNoDifference([bound.process, hosted.process, hosted.applicationProcess], [current, current, host])
        expectNoDifference(Set([bound, try client.element(bound.rawValue), try client.application(pid: current.pid)]), [bound])
        expectNoDifference(Set([bound, independent, transferred]).count, 3)
        #expect(throws: AccessibilityError.noSuchProcess) { try client.application(previous) }
        await #expect(throws: AccessibilityError.notOpen) { try await bound.uiElementsForSearchPredicate(.init(start: independent)) }
        await #expect(throws: AccessibilityError.noSuchProcess) { try await transferred.title() }
        await client.finish()
        await #expect(throws: AccessibilityError.cancelled) { try await bound.title() }
    }

    @Test(arguments: refusals) func aRefusalKeepsWhetherItsRequestCouldHaveRun(status: AXError, call: AccessibilityCall, expected: AccessibilityError) {
        expectNoDifference(AccessibilityError(status, call: call), expected)
    }

    // --- [CIRCUIT_BREAKER]

    @Test func opensOnRepeatedStallsAndRecoversAfterCooldown() async throws {
        let clock = HeldClock.stopped
        let policy = AccessibilityClient.Policy(unresponsiveStallThreshold: .seconds(1), circuitBreakerFailureThreshold: 2, circuitBreakerCooldown: .seconds(5))
        let stall = Mutex<Duration?>(.milliseconds(1_500))
        let worker = ProcessRequests(pid: .max, policy: policy, stall: { stall.withLock(\.self) }, clock: clock)
        let answers = (0..<3).map { index in worker.performSync { index } }
        expectNoDifference(
            answers, [.failure(.unresponsive(stall: .milliseconds(1_500))), .failure(.unresponsive(stall: .milliseconds(1_500))), .failure(.circuitOpen(retryAfter: policy.circuitBreakerCooldown))])
        stall.withLock { $0 = nil }
        clock.advance(by: policy.circuitBreakerCooldown - .milliseconds(1))
        await #expect(throws: AccessibilityError.circuitOpen(retryAfter: .milliseconds(1))) { try await worker.perform { 4 } }
        clock.advance(by: .milliseconds(1))
        #expect(try await worker.perform { 42 } == 42)
    }

    @Test(arguments: [(AccessibilityCall.read, AccessibilityError.unanswered), (.action, .unansweredMayHaveRun)], silences) func onlyALongSilenceOrAMeasuredStallOpensTheCircuit(
        request: (call: AccessibilityCall, failure: AccessibilityError), silence: (timeout: Duration, elapsed: Duration, age: Duration?, retryAfter: Duration?)
    ) async {
        let clock = HeldClock.stopped
        let stall = Mutex<Duration?>(nil)
        let worker = ProcessRequests(
            pid: .max, policy: .init(unresponsiveStallThreshold: .seconds(1), circuitBreakerFailureThreshold: 1, circuitBreakerCooldown: .seconds(5)), stall: { stall.withLock(\.self) }, clock: clock)
        await #expect(throws: request.failure) {
            try await worker.perform(call: request.call, timeout: silence.timeout) { () throws(AccessibilityError) in
                clock.advance(by: silence.elapsed)
                stall.withLock { $0 = silence.age }
                try AXError.cannotComplete.check(call: request.call)
            }
        }
        stall.withLock { $0 = nil }
        expectNoDifference(worker.performSync { 7 }, silence.retryAfter.map { .failure(.circuitOpen(retryAfter: $0)) } ?? .success(7))
        worker.resetCircuit()
        expectNoDifference(worker.performSync { 99 }, .success(99))
    }

    @Test func anOlderSuccessCannotClearANewerFailure() async throws(any Error) {
        var policy = AccessibilityClient.Policy(maxConcurrentRequests: 2)
        policy.messagingTimeout = .zero
        policy.unresponsiveStallThreshold = .seconds(1)
        policy.circuitBreakerFailureThreshold = 2
        policy.circuitBreakerCooldown = .seconds(5)
        let stall = Mutex<Duration?>(nil)
        let worker = ProcessRequests(pid: .max, policy: policy, stall: { stall.withLock(\.self) }, clock: HeldClock.stopped)
        let (entered, release) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let older = Task {
            try await worker.perform {
                entered.resolve()
                _ = release.wait()
                ProcessRequests.replied(.success, slow: false)
                return 42
            }
        }
        _ = await entered.outcome()
        let age = policy.unresponsiveStallThreshold + .seconds(1)
        stall.withLock { $0 = age }
        expectNoDifference(worker.performSync { 1 }, .failure(.unresponsive(stall: age)))
        release.resolve()
        let answer = try await older.value
        expectNoDifference(answer, 42)
        expectNoDifference(worker.performSync { 2 }, .failure(.unresponsive(stall: age)))
        stall.withLock { $0 = nil }
        expectNoDifference(worker.performSync { 3 }, .failure(.circuitOpen(retryAfter: policy.circuitBreakerCooldown)))
    }

    // --- [ADMISSION]

    @Test func aLaterUrgentRequestRaisesTheOneQueuedBeforeIt() async throws(any Error) {
        let worker = ProcessRequests(pid: .max, policy: .init(messagingTimeout: .zero, maxConcurrentRequests: 1), clock: HeldClock.stopped)
        let (admission, work) = (ManualExecutor(), ManualExecutor())
        let order = Recorded<Int>()
        let priorities: [TaskPriority] = [.medium, .low, .high, .high]
        let calls = priorities.enumerated().map { index, priority in Task(executorPreference: admission) { try await worker.perform(priority: priority, executor: work) { order.append(index) } } }
        admission.runUntilIdle()
        calls.forEach { _ in
            work.runUntilIdle()
            admission.runUntilIdle()
        }
        work.release()
        admission.release()
        try await calls.async.forEach { try await $0.value }
        expectNoDifference(order.elements, [0, 2, 1, 3])
    }

    @Test func anExpiredRequestGivesItsPlaceBackAndNeverRuns() async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        let worker = ProcessRequests(pid: .max, policy: .init(maxConcurrentRequests: 1), clock: HeldClock(pause: pause))
        let work = ManualExecutor()
        defer { work.release() }
        try await confirmation(expectedCount: 0) { ran in
            let expiring = Task {
                try await worker.perform(timeout: .milliseconds(80), executor: work) {
                    ran()
                    return 7
                }
            }
            let timer = try await pauses.requireFirst()
            #expect(timer.input == .milliseconds(80))
            timer.answer()
            await #expect(throws: AccessibilityError.system(.timedOut)) { try await expiring.value }
            let answer = try await worker.perform(timeout: .zero) { 42 }
            expectNoDifference(answer, 42)
            work.runUntilIdle()
        }
    }

    @Test func boundsConcurrentCallsAndCancelsQueuedWorkImmediately() async {
        let worker = ProcessRequests(pid: .max, policy: .init(messagingTimeout: .zero, maxConcurrentRequests: 2))
        let (admission, work) = (ManualExecutor(), ManualExecutor())
        let settled = Mutex<[Int: Result<Int, AccessibilityError>]>([:])
        let calls = (0..<4).map { index in
            Task(executorPreference: admission) {
                let answer = await Result { () async throws(AccessibilityError) in try await worker.perform(executor: work) { index } }
                settled.withLock { $0[index] = answer }
            }
        }
        admission.runUntilIdle()
        expectNoDifference(worker.performSync { 99 }, .failure(.system(.wouldBlock)))
        calls[2].cancel()
        admission.runUntilIdle()
        expectNoDifference(settled.withLock(\.self), [2: .failure(.cancelled)])
        work.runUntilIdle()
        admission.runUntilIdle()
        expectNoDifference(settled.withLock(\.self), [0: .success(0), 1: .success(1), 2: .failure(.cancelled)])
        work.release()
        admission.release()
        await calls.async.forEach { await $0.value }
        expectNoDifference(settled.withLock { $0[3] }, .success(3))
    }

    @Test(arguments: [(pid_t(701), Result<Bool, AccessibilityError>.success(true)), (0, .success(false)), (702, .failure(.unresponsive(stall: .seconds(9))))])
    func onlyAnotherProcessIsAskedAboutAStall(pid: pid_t, expected: Result<Bool, AccessibilityError>) async {
        var calls = HostCalls.synthetic(process)
        calls.localPID = 701
        let worker = ProcessRequests(pid: pid, policy: .init(unresponsiveStallThreshold: .seconds(1)), stall: { .seconds(9) }, clock: HeldClock.stopped, identity: nil, calls: calls)
        let ranOnMain = await Result { () async throws(AccessibilityError) in try await worker.perform { Thread.isMainThread } }
        expectNoDifference(ranOnMain, expected)
    }

    // --- [CANCELLATION]

    @Test(arguments: [AccessibilityCall.read, .action]) func callersCancelledBeforeTheyStartGiveTheirPlaceBack(call: AccessibilityCall) async throws {
        let worker = ProcessRequests(pid: .max, policy: .init(maxConcurrentRequests: 1), clock: HeldClock.stopped)
        let admission = ManualExecutor()
        await confirmation(expectedCount: 0) { executed in
            let task = Task(executorPreference: admission) { await #expect(throws: AccessibilityError.cancelled) { try await worker.perform(call: call) { executed() } } }
            task.cancel()
            admission.release()
            _ = await task.value
        }
        #expect(try await worker.perform { 42 } == 42)
    }

    @Test(arguments: [(AccessibilityCall.read, Result<Int, AccessibilityError>.failure(.cancelled)), (.action, .success(42))]) func cancellationAndShutdownDiscardActiveReadsAndKeepExecutedActions(
        call: AccessibilityCall, expected: Result<Int, AccessibilityError>
    ) async {
        let worker = ProcessRequests(pid: .max, policy: .init(maxConcurrentRequests: 1), clock: HeldClock.stopped)
        let (started, release) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let task = Task {
            await Result { () async throws(AccessibilityError) in
                try await worker.perform(call: call) {
                    started.resolve()
                    _ = release.wait()
                    return Task.isCancelled ? 42 : 0
                }
            }
        }
        _ = await started.outcome()
        task.cancel()
        release.resolve()
        let outcome = await task.value
        expectNoDifference(outcome, expected)
        expectNoDifference(worker.performSync { 7 }, .success(7))
        let closed = worker.performSync(call: call) {
            worker.shutdown()
            return 42
        }
        expectNoDifference(closed, expected)
        await #expect(throws: AccessibilityError.cancelled) { try await worker.perform { 7 } }
    }

    @Test func aCancelledReadStopsBeforeTheNextElement() async {
        let worker = ProcessRequests(pid: 0)
        let cancelled = await confirmation { visited in
            await Task {
                worker.performSync { () throws(AccessibilityError) in
                    try worker.visit(Array(repeating: worker.application, count: 2)) { _ in
                        visited()
                        Task.cancelCurrent()
                    }.count
                }
            }.value
        }
        expectNoDifference(cancelled, .failure(.cancelled))
    }

    // --- [BATCHES_LEASES_AND_ROLES]

    @Test func aBatchReadsEachDistinctRequestOnceAndAnswersEveryPosition() async throws {
        let reads = Recorded<[NSAccessibility.Attribute]>()
        let calls = HostCalls.synthetic(process) { _, names in
            reads.append(names)
            return names.map { name in name.rawValue as NSString }
        }
        let client = AccessibilityClient(clock: HeldClock.stopped, calls: calls)
        defer { await client.finish() }
        let element = try client.application(process)
        let (title, role) = (ElementSnapshotRequest(attributes: [.title]), ElementSnapshotRequest(attributes: [.role]))
        let answers = await client.snapshots(
            binding: [(.success(element), title), (.failure(.notOpen), title), (.success(element), role), (.success(element), title)], maxConcurrent: 1, startingAt: client.currentInstant())
        expectNoDifference(reads.elements, [[.title], [.role]])
        let names = answers.map { answer in answer.map { snapshot in Array(snapshot.values.keys) } }
        expectNoDifference(names, [.success([.title]), .failure(.notOpen), .success([.role]), .success([.title])])
    }

    @Test func aBatchSpendsTheTimeItsBindingTook() async throws {
        let clock = HeldClock.stopped
        let timeouts = Recorded<Float>()
        var calls = HostCalls.synthetic(process) { _, names in names.map { name in name.rawValue as NSString } }
        calls.setTimeout = { _, seconds in
            timeouts.append(seconds)
            return .success
        }
        let client = AccessibilityClient(clock: clock, calls: calls)
        defer { await client.finish() }
        let element = try client.application(process)
        let request = ElementSnapshotRequest(attributes: [.role])
        let asked = client.currentInstant()
        clock.advance(by: .milliseconds(80))
        let limits = [Duration.milliseconds(80), .milliseconds(100)].map { limit in (Result<Element, AccessibilityError>.success(element.requesting(timeout: limit)), request) }
        let answers = await client.snapshots(binding: limits, maxConcurrent: 1, startingAt: asked)
        expectNoDifference(answers.map { answer in answer.map(\.values) }, [.failure(.system(.timedOut)), .success([.role: .text(value: NSAccessibility.Attribute.role.rawValue)])])
        expectNoDifference(timeouts.elements, [0.02, 0])
    }

    @Test func aRequestCannotBorrowAnElementAnotherRequestHolds() async throws {
        let client = AccessibilityClient(policy: .init(maxConcurrentRequests: 2), clock: HeldClock.stopped, calls: .synthetic(process))
        defer { await client.finish() }
        let worker = try client.worker(for: process)
        let (first, second) = (ProcessRequests(pid: 701).application, ProcessRequests(pid: 702).application)
        let (entered, release) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let holder = Task {
            try await worker.access(first) { _ in
                entered.resolve()
                _ = release.wait()
                return 1
            }
        }
        _ = await entered.outcome()
        let borrower: @Sendable (AXUIElement) throws(AccessibilityError) -> Int = { _ throws(AccessibilityError) in
            _ = try worker.timed(first)
            return 2
        }
        await #expect(throws: AccessibilityError.system(.wouldBlock)) { try await worker.access(second, borrower) }
        release.resolve()
        let held = try await holder.value
        expectNoDifference(held, 1)
        let borrowed = try await worker.access(second, borrower)
        expectNoDifference(borrowed, 2)
    }

    @Test func aRoleReadBeforeAWriteCannotNarrowTheReadAfterIt() async throws(any Error) {
        let (entered, release) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let reads = Recorded<[NSAccessibility.Attribute]>()
        let calls = HostCalls.synthetic(process) { _, names in
            let opening = reads.elements.isEmpty
            reads.append(names)
            entered.resolve()
            _ = release.wait()
            let role: NSAccessibility.Role = opening ? .button : .textField
            return names.map { name in (name == .role ? role.rawValue : "typed") as NSString }
        }
        let client = AccessibilityClient(policy: .init(roleCacheCapacity: 1), clock: HeldClock.stopped, calls: calls)
        defer { await client.finish() }
        let worker = try client.worker(for: process)
        let element = try client.application(process)
        let request = ElementSnapshotRequest(attributes: [.role, .selectedText], rolesByAttribute: [.selectedText: [.textField]])
        let older = Task { try await element.snapshot(request) }
        _ = await entered.outcome()
        worker.forget([element.element])
        release.resolve()
        _ = try await older.value
        let fresh = try await element.snapshot(request)
        expectNoDifference(fresh.values[.selectedText], .text(value: "typed"))
        expectNoDifference(reads.elements, [[.role, .selectedText], [.role, .selectedText]])
    }
}
