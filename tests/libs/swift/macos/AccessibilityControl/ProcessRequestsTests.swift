internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import Concurrency
internal import CustomDump
internal import Foundation
internal import Processes
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

@testable internal import AccessibilityControl

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ProcessRequestsTests {

    // --- [CLIENTS]

    @Test func anApplicationBelongsToOneClientAndOneIncarnationOfItsProcess() async throws {
        let current = try ProcessInstance.current()
        let previous = ProcessInstance(pid: current.pid, started: current.started - 1)
        let peer = AccessibilityClient()
        defer { await peer.finish() }
        let independent = try peer.application(current)
        let application = try await AccessibilityClient.withClient { client async throws(AccessibilityError) in
            let bound = try client.application(current)
            let adopted = try client.element(erased: independent.rawValue)
            let transferred = Element(element: bound.rawValue, client: client, process: current, owner: previous)
            #expect(bound.process == current)
            expectNoDifference(Set([bound, adopted, try client.application(pid: current.pid)]), [bound])
            #expect(bound != independent)
            #expect(bound != transferred)
            let role = NSAccessibility.Role.button.rawValue as CFString
            #expect(throws: AccessibilityError.at(file: #fileID, line: #line, cause: .malformed)) { try client.element(erased: role) }
            #expect(throws: AccessibilityError.at(file: #fileID, line: #line, cause: .noSuchProcess)) { try client.application(previous) }
            await #expect(throws: AccessibilityError.at(file: #fileID, line: #line, cause: .notOpen)) { try await independent.search(.init(start: bound)) }
            await #expect(throws: AccessibilityError.at(file: #fileID, line: #line, cause: .notOpen)) { try await bound.search(.init(start: transferred)) }
            await #expect(throws: AccessibilityError.at(file: #fileID, line: #line, cause: .noSuchProcess)) { try await transferred.title() }
            return bound
        }
        await #expect(throws: AccessibilityError.at(file: #fileID, line: #line, cause: .cancelled)) { try await application.title() }
    }

    // --- [NOTIFICATIONS]

    @Test func invalidatingAnObserverReleasesOnlyItsOwnCallback() async throws {
        let process = try ProcessInstance.current()
        func observe() throws -> (session: AXObserverSession, retained: () -> Bool) {
            let notice = Deferred<Void, Never>()
            return (try AXObserverSession(process: process) { _ in notice.resolve() }, { [weak notice] in notice != nil })
        }
        let first = try observe()
        let second = try observe()
        #expect(first.retained())
        #expect(first.session.invalidate(throwing: .noSuchProcess))
        #expect(!first.session.invalidate())
        #expect(!first.retained())
        #expect(second.retained())
        #expect(throws: AccessibilityError.noSuchProcess) { try first.session.ending?.get() }
        expectNoDifference(first.session.addNotification(.focusedWindowChanged, for: ProcessRequests.system), .invalidUIElementObserver)
        #expect(second.session.invalidate())
        #expect(!second.retained())
        _ = await second.session.detached.outcome()
        #expect(first.session.detached.isResolved)
    }

    // --- [CIRCUIT_BREAKER]

    @Test func opensOnRepeatedStallsAndRecoversAfterCooldown() async throws {
        let clock = HeldClock()
        let policy = AccessibilityClient.Policy(circuitBreakerFailureThreshold: 2)
        let age = Duration.milliseconds(1500)
        let stall = Mutex<Duration?>(age)
        let worker = ProcessRequests(pid: .max, policy: policy, stall: { stall.withLock(\.self) }, currentInstant: { clock.now })
        let failures = (0..<policy.circuitBreakerFailureThreshold).map { index in worker.performSync { index } }
        expectNoDifference(failures, Array(repeating: .failure(.unresponsive(stall: age)), count: policy.circuitBreakerFailureThreshold))
        expectNoDifference(worker.performSync { 3 }, .failure(.circuitOpen(retryAfter: policy.circuitBreakerCooldown)))
        stall.withLock { $0 = nil }
        clock.advance(by: policy.circuitBreakerCooldown - .milliseconds(1))
        await #expect(throws: AccessibilityError.circuitOpen(retryAfter: .milliseconds(1))) { try await worker.perform { 4 } }
        clock.advance(by: .milliseconds(1))
        #expect(try await worker.perform { 42 } == 42)
    }

    @Test(
        arguments: [(AccessibilityCall.read, AccessibilityError.unanswered), (.action, .unansweredMayHaveRun)],
        [
            (Duration.milliseconds(80), Duration.zero, Duration?.none, Duration?.none), (.milliseconds(80), .milliseconds(39), .milliseconds(999), nil),
            (.milliseconds(80), .milliseconds(40), nil, .seconds(5)), (.milliseconds(80), .milliseconds(80), nil, .seconds(5)), (.milliseconds(200), .milliseconds(80), nil, nil),
            (.zero, .seconds(2), nil, nil), (.milliseconds(80), .zero, .seconds(1), .seconds(5)), (.milliseconds(80), .zero, .seconds(2), .seconds(5))
        ]) func unansweredRequestsUseTheirOwnTimeoutOrEvidenceOfAStall(
            request: (call: AccessibilityCall, failure: AccessibilityError), evidence: (timeout: Duration, elapsed: Duration, age: Duration?, retryAfter: Duration?)
        ) async
    {
        let clock = HeldClock()
        let policy = AccessibilityClient.Policy(unresponsiveStallThreshold: .seconds(1), circuitBreakerFailureThreshold: 1)
        let stall = Mutex<Duration?>(nil)
        let worker = ProcessRequests(pid: .max, policy: policy, stall: { stall.withLock(\.self) }, currentInstant: { clock.now })
        await #expect(throws: request.failure) {
            try await worker.perform(call: request.call, timeout: evidence.timeout) { () throws(AccessibilityError) in
                clock.advance(by: evidence.elapsed)
                stall.withLock { $0 = evidence.age }
                try AXError.cannotComplete.check(process: nil, call: request.call)
            }
        }
        stall.withLock { $0 = nil }
        let expected: Result<Int, AccessibilityError> = evidence.retryAfter.map { .failure(.circuitOpen(retryAfter: $0)) } ?? .success(7)
        expectNoDifference(worker.performSync { 7 }, expected)
        worker.resetCircuit()
        expectNoDifference(worker.performSync { 99 }, .success(99))
    }

    // --- [CANCELLATION]

    @Test func boundsConcurrentCallsAndCancelsQueuedWorkImmediately() async {
        let worker = ProcessRequests(pid: .max, policy: .init(messagingTimeout: .zero, maxConcurrentRequests: 2))
        let admission = ManualExecutor()
        let work = ManualExecutor()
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

    @Test(arguments: [AccessibilityCall.read, .action]) func callersCancelledBeforeTheyStartGiveTheirPlaceBack(call: AccessibilityCall) async throws {
        let worker = ProcessRequests(pid: .max, policy: .init(maxConcurrentRequests: 1))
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
        let worker = ProcessRequests(pid: .max, policy: .init(maxConcurrentRequests: 1))
        let started = Deferred<Void, Never>()
        let release = Deferred<Void, Never>()
        let task = Task {
            await confirmation { completed in
                await Result { () async throws(AccessibilityError) in
                    try await worker.perform(call: call) {
                        started.resolve()
                        _ = release.wait()
                        #expect(Task.isCancelled)
                        completed()
                        return 42
                    }
                }
            }
        }
        _ = await started.outcome()
        task.cancel()
        release.resolve()
        let cancelled = await task.value
        expectNoDifference(cancelled, expected)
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
                        unsafe withUnsafeCurrentTask { task in unsafe task?.cancel() }
                    }.count
                }
            }.value
        }
        expectNoDifference(cancelled, .failure(.cancelled))
    }

    // --- [BATCHES]

    @Test func aBatchReplaysEachDistinctOutcomeInPlaceAndCountsSlowFailuresOnce() async {
        let clock = HeldClock()
        let policy = AccessibilityClient.Policy(circuitBreakerFailureThreshold: 2)
        let worker = ProcessRequests(pid: .max, policy: policy, currentInstant: { clock.now })
        let outcomes: [Result<Int, AccessibilityError>] = [.failure(.missing), .success(42)]
        let subjects = [1, 0, 0, 1, 0]
        let reads = await confirmation(expectedCount: outcomes.count) { read in
            await worker.performBatch(of: subjects) { subject throws(AccessibilityError) in
                read()
                return try outcomes[subject].get()
            }
        }
        expectNoDifference(reads, subjects.map { outcomes[$0] })
        let failed = await worker.performBatch(of: [1, 1, 2], maxConcurrent: 1) { _ throws(AccessibilityError) -> Int in
            clock.advance(by: policy.messagingTimeout)
            throw .unanswered
        }
        expectNoDifference(failed, [.failure(.unanswered), .failure(.unanswered), .failure(.unanswered)])
        await #expect(throws: AccessibilityError.circuitOpen(retryAfter: policy.circuitBreakerCooldown)) { try await worker.perform { 42 } }
    }
}
