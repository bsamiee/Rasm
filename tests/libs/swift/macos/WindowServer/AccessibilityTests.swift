internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Dispatch
internal import Foundation
internal import SwiftUI
internal import Synchronization
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessAXWorker {
    fileprivate func outcome<Value: Sendable>(
        priority: AccessibilityService.Priority = .medium, _ operation: @escaping @Sendable () throws(WindowServerError) -> Value
    ) async -> Result<Value, WindowServerError> { await Result { () async throws(WindowServerError) in try await perform(priority: priority, operation: operation) } }
}

// --- [FIXTURES] ------------------------------------------------------------------------

private final class TestAXWindowState: Sendable {
    struct WriteCall: Equatable, Sendable {
        let windowID: CGWindowID
        let pid: pid_t
        let attribute: NSAccessibility.Attribute
        let frame: CGRect
    }

    struct State: Sendable {
        var enhancedByPID: [pid_t: Bool] = [:]
        var enhancedWriteError: WindowServerError?
        var readBackError: WindowServerError?
        var framesByWindow: [CGWindowID: CGRect] = [:]
        var writeCalls: [WriteCall] = []
        var enhancedToggleCalls: [(pid: pid_t, enabled: Bool)] = []
        var frameReads = 0
        var heldSizes: [CGWindowID: CGSize] = [:]
        var refusedAt: [CGWindowID: CGPoint] = [:]
    }

    let state = Mutex(State())

    func makeAccess(raise: @escaping @Sendable (CGWindowID, pid_t) -> Void = { _, _ in }) -> AXWindowAccess {
        AXWindowAccess(
            frame: { [self] windowID, _ throws(WindowServerError) -> CGRect? in
                try state.withLock { current throws(WindowServerError) -> CGRect? in
                    switch current.readBackError {
                    case let failure?: throw failure
                    case nil:
                        current.frameReads += 1
                        return current.framesByWindow[windowID]
                    }
                }
            }, role: { _, _ in .window }, isSettable: { _, _, _ in true },
            writeFrameAttribute: { [self] attribute, value, windowID, pid throws(WindowServerError) in
                let rect =
                    switch value {
                    case .rect(let rect): rect
                    case .bool, .number, .text, .date: throw WindowServerError.invalidValue(value)
                    }
                state.withLock { current in
                    current.writeCalls.append(WriteCall(windowID: windowID, pid: pid, attribute: attribute, frame: rect))
                    let held = current.framesByWindow[windowID] ?? rect
                    let taken = current.heldSizes[windowID] ?? (current.refusedAt[windowID] == held.origin ? held.size : rect.size)
                    current.framesByWindow[windowID] = attribute == .position ? CGRect(origin: rect.origin, size: held.size) : CGRect(origin: held.origin, size: taken)
                }
            }, enhancedUserInterface: { [self] pid in state.withLock { current in current.enhancedByPID[pid] ?? false } },
            setEnhancedUserInterface: { [self] enabled, pid throws(WindowServerError) in
                try state.withLock { current throws(WindowServerError) in
                    switch current.enhancedWriteError {
                    case let failure?: throw failure
                    case nil:
                        current.enhancedToggleCalls.append((pid, enabled))
                        current.enhancedByPID[pid] = enabled
                    }
                }
            }, performRaise: raise, performSystemMenuAction: { _, _, _ in })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct AccessibilityTests {

    // --- [WORKERS]

    @Test func circuitBreakerTripsOnUnresponsiveStallsAndRecoversAfterCooldown() async {
        let clock = HeldClock()
        let policy = AccessibilityService.Policy(circuitBreakerFailureThreshold: 2, circuitBreakerCooldown: .seconds(5))
        let stall = Mutex<Duration?>(.milliseconds(1500))

        let worker = ProcessAXWorker(pid: 500, connectionID: 1, policy: policy, stall: { stall.withLock { $0 } }, currentInstant: { clock.now })

        let first = await worker.outcome { 1 }
        let second = await worker.outcome { 2 }
        let third = await worker.outcome { 3 }
        expectNoDifference(
            [first, second, third],
            [
                .failure(WindowServerError.unresponsive(stall: .milliseconds(1500))), .failure(WindowServerError.unresponsive(stall: .milliseconds(1500))),
                .failure(WindowServerError.circuitOpen(retryAfter: policy.circuitBreakerCooldown))
            ])

        stall.withLock { value in value = nil }
        clock.advance(by: policy.circuitBreakerCooldown)
        let recovered = await worker.outcome { 42 }
        expectNoDifference(recovered, .success(42))
    }

    @Test func circuitBreakerIgnoresFastUnansweredFailuresAndTripsOnTimeouts() async {
        let clock = HeldClock()
        let policy = AccessibilityService.Policy(messagingTimeout: .seconds(1), unresponsiveStallThreshold: .seconds(1), circuitBreakerFailureThreshold: 2, circuitBreakerCooldown: .seconds(5))
        let stall = Mutex<Duration?>(nil)
        let worker = ProcessAXWorker(pid: 500, connectionID: 1, policy: policy, stall: { stall.withLock { $0 } }, currentInstant: { clock.now })
        let unanswered = WindowServerError.unanswered

        let fastResults = await Array(
            [1, 2, 3].async.map { _ in
                await worker.outcome { () throws(WindowServerError) -> Int in
                    clock.advance(by: .milliseconds(1))
                    throw unanswered
                }
            })
        let afterFast = await worker.outcome { 7 }
        expectNoDifference(fastResults + [afterFast], [.failure(unanswered), .failure(unanswered), .failure(unanswered), .success(7)])

        let slowResults = await Array(
            [1, 2].async.map { _ in
                await worker.outcome { () throws(WindowServerError) -> Int in
                    clock.advance(by: policy.messagingTimeout)
                    throw unanswered
                }
            })
        let blockedAfterTimeouts = await worker.outcome { 99 }
        expectNoDifference(slowResults + [blockedAfterTimeouts], [.failure(unanswered), .failure(unanswered), .failure(WindowServerError.circuitOpen(retryAfter: policy.circuitBreakerCooldown))])

        worker.resetCircuit()
        let cleared = await worker.outcome { 99 }
        expectNoDifference(cleared, .success(99))

        let stalledResults = await Array(
            [1, 2].async.map { _ -> Result<Int, WindowServerError> in
                let outcome = await worker.outcome { () throws(WindowServerError) -> Int in
                    stall.withLock { value in value = .milliseconds(1500) }
                    throw unanswered
                }
                stall.withLock { value in value = nil }
                return outcome
            })
        let blockedAfterStalled = await worker.outcome { 100 }
        expectNoDifference(stalledResults + [blockedAfterStalled], [.failure(unanswered), .failure(unanswered), .failure(WindowServerError.circuitOpen(retryAfter: policy.circuitBreakerCooldown))])
    }

    @Test func processAXWorkerShutdownCancelsQueuedWorkWithoutLeakingContinuations() async {
        let worker = ProcessAXWorker(pid: 999, connectionID: 1, stall: { nil })
        worker.shutdown()
        let outcome = await worker.outcome { 42 }
        expectNoDifference(outcome, .failure(WindowServerError.cancelled))
    }

    @Test(.timeLimit(.minutes(1))) func processAXWorkerExecutesConcurrentCallsInParallel() async {
        let worker = ProcessAXWorker(pid: 500, connectionID: 1, stall: { nil })
        let firstArrived = DispatchSemaphore(value: 0)
        let secondArrived = DispatchSemaphore(value: 0)
        async let first = worker.outcome {
            firstArrived.signal()
            return secondArrived.wait(timeout: .now() + 30) == .success
        }
        async let second = worker.outcome {
            secondArrived.signal()
            return firstArrived.wait(timeout: .now() + 30) == .success
        }
        let outcomes = await [first, second]
        expectNoDifference(outcomes, [.success(true), .success(true)])
    }

    @Test(.timeLimit(.minutes(1))) func processAXWorkerBoundsConcurrencyAndCancelsQueuedWorkImmediately() async {
        let limit = 2
        let worker = ProcessAXWorker(pid: 500, connectionID: 1, policy: AccessibilityService.Policy(maxConcurrentRequests: limit), stall: { nil })
        let state = Mutex<(active: Int, peak: Int)>((0, 0))
        let (started, entered) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let blocked = (0..<limit).map { index in
            Task {
                await worker.outcome(priority: .low) {
                    state.withLock { current in
                        current.active += 1
                        current.peak = max(current.peak, current.active)
                    }
                    entered.yield(())
                    let released = release.wait(timeout: .now() + 30) == .success
                    state.withLock { current in current.active -= 1 }
                    return released ? index : -1
                }
            }
        }
        let saturated = await started.dropFirst(limit - 1).contains { _ in true }
        #expect(saturated)
        let queued = Task { await worker.outcome { 99 } }
        queued.cancel()
        let cancelled = await queued.value
        expectNoDifference(cancelled, .failure(WindowServerError.cancelled))
        let overflow = (limit..<(limit + 4)).map { index in
            Task {
                await worker.outcome {
                    state.withLock { current in
                        current.active += 1
                        current.peak = max(current.peak, current.active)
                    }
                    state.withLock { current in current.active -= 1 }
                    return index
                }
            }
        }
        (0..<limit).forEach { _ in release.signal() }
        let results = await Array((blocked + overflow).async.map { task in await task.value })
        expectNoDifference(results, (0..<(limit + 4)).map(Result<Int, WindowServerError>.success))
        expectNoDifference(state.withLock(\.peak), limit)
    }

    @Test(.timeLimit(.minutes(1))) func callersCancelledBeforeTheyStartGiveTheirPlaceBack() async {
        let limit = 2
        let worker = ProcessAXWorker(pid: 500, connectionID: 1, policy: AccessibilityService.Policy(maxConcurrentRequests: limit), stall: { nil })
        let cancelled = await Array(
            (0..<limit).async.map { index in
                await Task {
                    unsafe withUnsafeCurrentTask { task in unsafe task?.cancel() }
                    return await worker.outcome { index }
                }.value
            })
        expectNoDifference(cancelled, Array(repeating: .failure(WindowServerError.cancelled), count: limit))
        let later = await worker.outcome { 42 }
        expectNoDifference(later, .success(42))
    }

    @Test(.timeLimit(.minutes(1))) func aCancelledCallEndsWithItsWorkWhichSeesTheCancellation() async {
        let worker = ProcessAXWorker(pid: 500, connectionID: 1, stall: { nil })
        let (started, entered) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let ended = Mutex(false)
        let call = Task {
            let outcome = await worker.outcome {
                entered.yield(())
                let released = release.wait(timeout: .now() + 30) == .success
                ended.withLock { value in value = true }
                return released && Task.isCancelled
            }
            return (outcome: outcome, ended: ended.withLock { $0 })
        }
        _ = await started.contains { _ in true }
        call.cancel()
        release.signal()
        let settled = await call.value
        expectNoDifference(settled.outcome, .success(true))
        #expect(settled.ended)
    }

    @Test func aCancelledReadStopsBeforeTheNextElement() async {
        let worker = ProcessAXWorker(pid: 500, connectionID: 1, stall: { nil })
        let visited = Mutex(0)
        let call = Task {
            try await worker.perform { () throws(WindowServerError) in
                try worker.visit(Array(repeating: worker.application, count: 20)) { _ in
                    visited.withLock { count in count += 1 }
                    unsafe withUnsafeCurrentTask { task in unsafe task?.cancel() }
                }.count
            }
        }
        await #expect(throws: WindowServerError.cancelled) { try await call.value }
        expectNoDifference(visited.withLock { count in count }, 1)
    }

    @Test func performBatchDeduplicatesPreservesOrderAndTripsCircuitOnBatchSlowFailures() async {
        let clock = HeldClock()
        let policy = AccessibilityService.Policy(messagingTimeout: .seconds(1), circuitBreakerFailureThreshold: 2, circuitBreakerCooldown: .seconds(5))
        let worker = ProcessAXWorker(pid: 500, connectionID: 1, policy: policy, stall: { nil }, currentInstant: { clock.now })
        let subjects = [1, 2]
        let calls = Mutex(0)
        let requested = subjects + subjects.prefix(1)
        let reads = await worker.performBatch(of: requested) { subject in
            calls.withLock { count in count += 1 }
            return subject
        }
        expectNoDifference(calls.withLock { $0 }, subjects.count)
        expectNoDifference(reads, requested.map(Result<Int, WindowServerError>.success))

        let failed = await worker.performBatch(of: subjects, maxConcurrent: 1) { _ throws(WindowServerError) -> Int in
            clock.advance(by: policy.messagingTimeout)
            throw WindowServerError.unanswered
        }
        expectNoDifference(failed, [.failure(WindowServerError.unanswered), .failure(WindowServerError.unanswered)])
        let blocked = await worker.outcome { 42 }
        expectNoDifference(blocked, .failure(WindowServerError.circuitOpen(retryAfter: policy.circuitBreakerCooldown)))
    }

    @Test func refusesValuesNoNumberCanState() {
        let refused: [CFTypeRef?] = [
            Double.nan as NSNumber, Float.infinity as NSNumber, AXValue.encode(CGPoint(x: CGFloat.infinity, y: 4)), AXValue.encode(CGSize(width: 10, height: CGFloat.nan)), AXValue.encode(CGRect.null)
        ]
        expectNoDifference(refused.map { value in value.map { value in AttributeValue.decode(value) } }, [.some(nil), .some(nil), .some(nil), .some(nil), .some(nil)])
        expectNoDifference(AXValue.encode(CGRect.zero).flatMap { value in AttributeValue.decode(value) }, .rect(value: .zero))
        expectNoDifference(AttributeValue.decode([1.5, Double.nan, 2] as CFArray), .list(values: [.real(value: 1.5), .real(value: 2)]))
    }

    // --- [ELEMENTS]

    @Test func anAnswerNamesTheElementsItHoldsAndNoPlaceInAList() {
        let (first, second) = (ProcessAXWorker(pid: 11, connectionID: 1, stall: { nil }).application, ProcessAXWorker(pid: 12, connectionID: 1, stall: { nil }).application)
        let answer = [first, ["SectionObject": second]] as [Any] as CFArray
        let decoded = AttributeValue.decode(answer)
        expectNoDifference(decoded?.elements.map(\.element), [first])
        expectNoDifference(decoded?.list?.compactMap(\.record).first?["SectionObject"]?.element?.element, second)
        let numbered = decoded?.compactMap { handle in handle.element == first ? 11 : nil }
        expectNoDifference(numbered, .list(values: [.element(id: 11), .record(fields: [:])]))
    }

    @Test(
        arguments: [
            ([.subrole: .value(.text(value: NSAccessibility.Subrole.secureTextField.rawValue))], .success(true)),
            ([.subrole: .refused(.noValue), .containsProtectedContent: .value(.bool(value: true))], .success(true)),
            ([.subrole: .refused(.noValue), .containsProtectedContent: .refused(.attributeUnsupported)], .success(false)), ([.subrole: .unanswered], .failure(.unanswered)),
            ([.subrole: .refused(.invalidUIElement)], .failure(.notOpen)), ([.subrole: .refused(.noValue), .containsProtectedContent: .unanswered], .failure(.unanswered))
        ] as [([NSAccessibility.Attribute: AXUIElement.Observation], Result<Bool, WindowServerError>)]) func aFieldWhoseProtectionCouldNotBeReadIsNoOpenField(
            observations: [NSAccessibility.Attribute: AXUIElement.Observation], expected: Result<Bool, WindowServerError>
        )
    {
        let read = AXUIElement.Attributes(answer: .success, observations: observations, process: nil)
        expectNoDifference(Result { () throws(WindowServerError) in try read.isProtected() }, expected)
    }

    // --- [TABS]

    @Test func tabsShownInTurnUnderOneBarAreOneGroupUntilOneIsTornOff() {
        var tabs = TabGroups<String>(capacity: 8)
        let shown = [1, 2, 3].map { (id: CGWindowID) in tabs.settle([id: .shown("first")], of: [id]) }
        expectNoDifference(shown, [[[1]], [[1, 2]], [[1, 2, 3]]])
        expectNoDifference(tabs.settle([1: .shown("first"), 3: .absent], of: [1, 3]), [[1, 2]])
        expectNoDifference(Set(tabs.settle([1: .shown("first"), 2: .shown("second")], of: [1, 2])), [[1], [2]])
    }

    @Test func windowsOfAnAppAreAskedForTheirTabsAgainOnlyOnceItListsOthers() {
        var tabs = TabGroups<String>(capacity: 8)
        _ = tabs.settle([1: .shown("first")], of: [1, 2])
        expectNoDifference(tabs.bars(of: [1, 2]), [1: .shown("first")])
        expectNoDifference(tabs.bars(of: [1, 3]), [:])
    }

    @Test(
        arguments: [
            ([[1]], [], ["a": [1, 2]], [[1, 2]]), ([[1], [2]], [], ["a": [1, 2]], [[1], [2]]), ([[1], [2]], [], ["a": [1, 2, 3]], [[1], [2], [3]]), ([], [1], ["a": [1, 2, 3]], [[2, 3]]),
            ([[1, 3]], [], ["a": [1], "b": [2, 3]], [[1, 2, 3]]), ([[1, 3], [2]], [], ["a": [1], "b": [2, 3]], [[1, 3], [2]]), ([[1, 9]], [], [:], [[1]])
        ] as [([Set<CGWindowID>], Set<CGWindowID>, [String: Set<CGWindowID>], Set<Set<CGWindowID>>)]) func aBarAWindowShowsWinsOverTheGroupItWasLastSeenIn(
            shown: [Set<CGWindowID>], separate: Set<CGWindowID>, prior: [String: Set<CGWindowID>], expected: Set<Set<CGWindowID>>
        )
    {
        let retained = Dictionary(uniqueKeysWithValues: prior.flatMap { key, windows in windows.map { window in (window, key) } })
        let keys = TabGroups<String>.keys(of: shown, apart: separate, in: [1, 2, 3], retaining: retained)
        expectNoDifference(Set(Dictionary(grouping: keys.keys) { window in keys[window] }.values.map { windows in Set(windows) }), expected)
    }

    // --- [HIDDEN_WINDOWS]

    private static let elements: [UInt64: HiddenWindows.Answer] = [2: .window(70), 5: .window(71), 6: .part, 9: .window(72)]

    @Test func aSearchForAWindowTheAppDoesNotListGoesOnWhereItLastAnswered() throws {
        let asked = Mutex<[UInt64]>([])
        var hidden = HiddenWindows(capacity: 8)
        let (now, retry) = (ContinuousClock.now, ContinuousClock.now.advanced(by: .seconds(5)))
        let search = { (id: CGWindowID, first: UInt64, limit: Int) throws(WindowServerError) in
            try HiddenWindows.walk(for: id, from: first, limit: limit) { number, _ in
                asked.withLock { asked in asked.append(number) }
                return Self.elements[number] ?? .nothing
            }
        }
        expectNoDifference(hidden.lookup(71, at: now), .unknown(from: 0))
        hidden.record(try search(71, 0, 100), for: 71, retryingAt: retry)
        expectNoDifference([70, 71, 72].map { id in hidden.lookup(id, at: now) }, [.known(2), .known(5), .unknown(from: 6)])
        hidden.record(try search(72, 6, 2), for: 72, retryingAt: retry)
        expectNoDifference([now, retry].map { instant in hidden.lookup(72, at: instant) }, [.resting, .unknown(from: 7)])
        hidden.record(try search(72, 7, 100), for: 72, retryingAt: retry)
        expectNoDifference(hidden.lookup(72, at: now), .known(9))
        expectNoDifference(asked.withLock { asked in asked }, [0, 1, 2, 3, 4, 5, 6, 7, 7, 8, 9])
    }

    @Test func anAppThatStopsAnsweringEndsTheSearch() throws {
        let walked = try HiddenWindows.walk(for: 71, from: 0, limit: .max) { number, _ in number == 3 ? .silence : Self.elements[number] ?? .nothing }
        expectNoDifference(walked.found, [70: 2])
        expectNoDifference(walked.next, 3)
    }

    // --- [FRAMES]

    struct WriteCase: Sendable {
        let policy: FrameWritePolicy
        var enhanced = true
        var assistive = false
        var enhancedWriteError: WindowServerError?
        var readBackError: WindowServerError?
        let written: [NSAccessibility.Attribute]
        var toggles: [Bool] = []
        var failure: WindowServerError?
    }

    private static let writeCases: [WriteCase] = [
        WriteCase(policy: FrameWritePolicy(mode: .tripleSet), written: [.size, .position, .size], toggles: [false, true]),
        WriteCase(policy: FrameWritePolicy(mode: .positionThenSize), enhanced: false, written: [.position, .size]),
        WriteCase(policy: FrameWritePolicy(mode: .sizeThenPosition), assistive: true, written: [.size, .position]),
        WriteCase(policy: FrameWritePolicy(mode: .positionThenSize, enhancedUserInterface: .kept), written: [.position, .size]),
        WriteCase(policy: FrameWritePolicy(mode: .positionThenSize, enhancedUserInterface: .disabled), written: [.position, .size], toggles: [false]),
        WriteCase(policy: FrameWritePolicy(mode: .positionThenSize), enhancedWriteError: WindowServerError.unanswered, written: [.position, .size]),
        WriteCase(
            policy: FrameWritePolicy(mode: .positionThenSize), readBackError: WindowServerError.unanswered, written: [.position, .size], toggles: [false, true], failure: WindowServerError.unanswered),
        WriteCase(policy: FrameWritePolicy(mode: .positionThenSize), enhancedWriteError: WindowServerError.refused, written: [], failure: WindowServerError.refused)
    ]

    @Test(arguments: Self.writeCases) func writesSuspendAndRestoreTheEnhancedInterfaceAroundTheirAttributes(row: WriteCase) async {
        let double = TestAXWindowState()
        double.state.withLock { current in
            current.enhancedByPID[99] = row.enhanced
            (current.enhancedWriteError, current.readBackError) = (row.enhancedWriteError, row.readBackError)
        }
        let target = CGRect(x: 20, y: 40, width: 900, height: 700)
        let writer = FrameWriter(accessor: double.makeAccess(), isAssistiveTechnologyActive: { row.assistive })
        let report = await writer.write([FrameWriteRequest(windowID: 11, pid: 99, targetFrame: target)], policy: row.policy, displays: [])
        expectNoDifference(report.outcomes, [11: row.failure.map(FrameWriteOutcome.failure) ?? .applied(target)])
        expectNoDifference(double.state.withLock(\.writeCalls).map(\.attribute), row.written)
        expectNoDifference(double.state.withLock(\.enhancedToggleCalls).map(\.enabled), row.toggles)
    }

    @Test func batchWritesTheLastFrameOfEachWindowInTheOrderGiven() async {
        let double = TestAXWindowState()
        double.state.withLock { current in current.enhancedByPID[50] = true }
        let writer = FrameWriter(accessor: double.makeAccess(), isAssistiveTechnologyActive: { false })
        let requests = [
            FrameWriteRequest(windowID: 1, pid: 50, targetFrame: CGRect(x: 0, y: 0, width: 300, height: 300)),
            FrameWriteRequest(windowID: 2, pid: 50, targetFrame: CGRect(x: 10, y: 20, width: 400, height: 300)),
            FrameWriteRequest(windowID: 1, pid: 50, targetFrame: CGRect(x: 50, y: 50, width: 500, height: 400))
        ]
        let report = await writer.write(requests, policy: FrameWritePolicy(mode: .positionThenSize), displays: [])
        expectNoDifference(report.outcomes, [1: .applied(CGRect(x: 50, y: 50, width: 500, height: 400)), 2: .applied(CGRect(x: 10, y: 20, width: 400, height: 300))])
        expectNoDifference(report.restorationFailures, [:])
        expectNoDifference(double.state.withLock(\.writeCalls).map(\.windowID), [1, 1, 2, 2])
        expectNoDifference(double.state.withLock(\.enhancedToggleCalls).map(\.enabled), [false, true])
    }

    @Test(arguments: [
        (FrameMotion.instant, [Double]()), (.eased(.easeOut, over: .milliseconds(40), every: .milliseconds(16)), [0.571, 0.938]), (.eased(over: .nanoseconds(5), every: .zero), []),
        (.eased(over: .zero), [])
    ]) func motionStepsAlongThePublishedCurve(motion: FrameMotion, expected: [Double]) async {
        let steps = await Array(motion.steps(clock: HeldClock()))
        expectNoDifference(steps.map { step in (step * 1_000).rounded() / 1_000 }, expected)
    }

    @Test(arguments: [(Duration.zero, 0.0), (.milliseconds(45), 0.25), (.milliseconds(180), 1), (.seconds(9), 1), (.milliseconds(-5), 0)]) func aMotionIsAtOneOnceItsTimeHasPassed(
        elapsed: Duration, expected: Double
    ) {
        expectNoDifference(FrameMotion.eased(.linear).progress(after: elapsed), expected)
        expectNoDifference(FrameMotion.instant.progress(after: elapsed), 1)
    }

    @Test(.timeLimit(.minutes(1))) func aMotionPacedByTheDisplayEndsWithItsTimeWhateverTheDisplayDoes() async {
        let steps = await Array(FrameMotion.eased(.linear, over: .milliseconds(40)).steps(clock: HeldClock()))
        #expect(steps.allSatisfy { step in (0..<1).contains(step) })
    }

    @Test func anAnimatedWindowStepsToItsTargetAndIsReadBackOnlyThere() async {
        let double = TestAXWindowState()
        let (start, target) = (CGRect(x: 0, y: 0, width: 100, height: 100), CGRect(x: 200, y: 0, width: 100, height: 100))
        let report = await FrameWriter(accessor: double.makeAccess(), isAssistiveTechnologyActive: { false }).write(
            [FrameWriteRequest(windowID: 1, pid: 50, targetFrame: target)], from: [1: start], motion: .eased(.linear, over: .milliseconds(40), every: .milliseconds(10)),
            policy: FrameWritePolicy(mode: .positionThenSize), displays: [], clock: HeldClock())
        expectNoDifference(report.outcomes, [1: .applied(target)])
        let positions = double.state.withLock(\.writeCalls).filter { call in call.attribute == .position }
        expectNoDifference(positions.map { call in call.frame.minX.rounded() }, [50, 100, 150, 200])
        expectNoDifference(double.state.withLock(\.frameReads), 1)
    }

    @Test func aWindowWithNoKnownStartLandsBeforeTheOthersMove() async {
        let double = TestAXWindowState()
        let target = CGRect(x: 200, y: 0, width: 100, height: 100)
        _ = await FrameWriter(accessor: double.makeAccess(), isAssistiveTechnologyActive: { false }).write(
            [1, 2].map { id in FrameWriteRequest(windowID: id, pid: 50, targetFrame: target) }, from: [1: CGRect(x: 0, y: 0, width: 100, height: 100)],
            motion: .eased(.linear, over: .milliseconds(40), every: .milliseconds(10)), policy: FrameWritePolicy(mode: .positionThenSize), displays: [], clock: HeldClock())
        let calls = double.state.withLock(\.writeCalls)
        expectNoDifference(calls.prefix { call in call.windowID == 2 }.map(\.frame), [target, target])
        expectNoDifference(calls.count { call in call.windowID == 2 }, 2)
    }

    private static let lateSizes: [(delays: [Duration], released: Int, writes: Int, pauses: Int, isApplied: Bool)] = [
        ([.milliseconds(150), .milliseconds(150)], 1, 1, 1, true), ([.milliseconds(150), .milliseconds(150)], 2, 2, 2, true), ([.milliseconds(150), .milliseconds(150)], 9, 2, 2, false),
        ([], 1, 1, 0, false)
    ]

    @Test(arguments: Self.lateSizes) func anAppThatAppliesItsSizeLateIsAskedAgainBeforeItCountsAsRefusing(row: (delays: [Duration], released: Int, writes: Int, pauses: Int, isApplied: Bool)) async {
        let double = TestAXWindowState()
        let (start, target) = (CGRect(x: 0, y: 0, width: 100, height: 100), CGRect(x: 200, y: 0, width: 300, height: 100))
        double.state.withLock { current in (current.framesByWindow, current.heldSizes) = ([1: start], [1: start.size]) }
        let pauses = Mutex(0)
        let clock = HeldClock { _ in
            let pause = pauses.withLock { count in
                count += 1
                return count
            }
            double.state.withLock { current in (current.heldSizes, current.framesByWindow) = pause == row.released ? ([:], [1: target]) : (current.heldSizes, current.framesByWindow) }
        }
        let report = await FrameWriter(accessor: double.makeAccess(), isAssistiveTechnologyActive: { false }).write(
            [FrameWriteRequest(windowID: 1, pid: 50, targetFrame: target)], from: [1: start], policy: FrameWritePolicy(mode: .positionThenSize, settlingDelays: row.delays), displays: [], clock: clock)
        expectNoDifference(report.outcomes, [1: row.isApplied ? .applied(target) : .failure(.readBack(.rect(CGRect(origin: target.origin, size: start.size))))])
        expectNoDifference(double.state.withLock(\.writeCalls).count { call in call.attribute == .size }, row.writes)
        expectNoDifference(pauses.withLock { count in count }, row.pauses)
    }

    @Test func aWindowThatTookAnotherSizeAnswersAtOnce() async {
        let double = TestAXWindowState()
        double.state.withLock { current in current.heldSizes = [1: CGSize(width: 292, height: 100)] }
        let pauses = Mutex(0)
        let clock = HeldClock { _ in pauses.withLock { count in count += 1 } }
        let target = CGRect(x: 200, y: 0, width: 300, height: 100)
        let report = await FrameWriter(accessor: double.makeAccess(), isAssistiveTechnologyActive: { false }).write(
            [FrameWriteRequest(windowID: 1, pid: 50, targetFrame: target)], from: [1: CGRect(x: 0, y: 0, width: 100, height: 100)], policy: FrameWritePolicy(mode: .positionThenSize), displays: [],
            clock: clock)
        expectNoDifference(report.outcomes, [1: .failure(.readBack(.rect(CGRect(x: 200, y: 0, width: 292, height: 100))))])
        expectNoDifference(pauses.withLock { count in count }, 0)
    }

    @Test(arguments: [(CGFloat(4), true), (0, false)]) func aWindowKeptTooWideBesideADockTakesItsWidthFromAPlaceAside(offset: CGFloat, isApplied: Bool) async {
        let double = TestAXWindowState()
        let display = Display(configuration: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900)), usableBounds: CGRect(x: 0, y: 24, width: 1380, height: 876))
        let (start, target) = (CGRect(x: 690, y: 24, width: 750, height: 876), CGRect(x: 690, y: 24, width: 690, height: 876))
        double.state.withLock { current in (current.framesByWindow, current.refusedAt) = ([1: start], [1: target.origin]) }
        let report = await FrameWriter(accessor: double.makeAccess(), isAssistiveTechnologyActive: { false }).write(
            [FrameWriteRequest(windowID: 1, pid: 50, targetFrame: target)], from: [1: start], policy: FrameWritePolicy(settlingDelays: [], dockRetryOffset: offset), displays: [display])
        expectNoDifference(report.outcomes, [1: isApplied ? .applied(target) : .failure(.readBack(.rect(start)))])
    }

    @Test func anAppThatStallsDuringAnAnimationGetsItsEnhancedInterfaceBack() async {
        let double = TestAXWindowState()
        double.state.withLock { current in current.enhancedByPID[50] = true }
        let stall = Mutex<Duration?>(nil)
        let worker = ProcessAXWorker(pid: 50, connectionID: 1, stall: { stall.withLock { $0 } })
        var access = double.makeAccess()
        access.workers = { _ in worker }
        let writer = FrameWriter(accessor: access, isAssistiveTechnologyActive: { false })
        let clock = HeldClock { _ in stall.withLock { value in value = .seconds(2) } }
        let report = await writer.write(
            [FrameWriteRequest(windowID: 1, pid: 50, targetFrame: CGRect(x: 200, y: 0, width: 100, height: 100))], from: [1: CGRect(x: 0, y: 0, width: 100, height: 100)],
            motion: .eased(.linear, over: .milliseconds(40), every: .milliseconds(10)), displays: [], clock: clock)
        expectNoDifference(report.outcomes, [1: .failure(.unresponsive(stall: .seconds(2)))])
        expectNoDifference(report.restorationFailures, [:])
        expectNoDifference(double.state.withLock(\.enhancedToggleCalls).map(\.enabled), [false, true])
    }

    @Test(.timeLimit(.minutes(1))) func aWriteToAnotherWindowOfTheAppLandsBetweenTheStepsOfAnAnimation() async throws {
        let double = TestAXWindowState()
        double.state.withLock { current in current.enhancedByPID[50] = true }
        let writer = FrameWriter(accessor: double.makeAccess(), isAssistiveTechnologyActive: { false })
        let other = Mutex<Task<FrameWriteReport, Never>?>(nil)
        let clock = HeldClock { _ in
            let write = other.withLock { held in
                held = held ?? Task { await writer.write([FrameWriteRequest(windowID: 2, pid: 50, targetFrame: CGRect(x: 7, y: 7, width: 70, height: 70))], displays: []) }
                return held
            }
            await withTaskCancellationHandler {
                _ = await write?.value
            } onCancel: {
                write?.cancel()
            }
        }
        _ = await writer.write(
            [FrameWriteRequest(windowID: 1, pid: 50, targetFrame: CGRect(x: 200, y: 0, width: 100, height: 100))], from: [1: CGRect(x: 0, y: 0, width: 100, height: 100)],
            motion: .eased(.linear, over: .milliseconds(40), every: .milliseconds(10)), displays: [], clock: clock)
        let windows = double.state.withLock(\.writeCalls).map(\.windowID)
        let landed = try #require(windows.firstIndex(of: 2))
        #expect(windows.suffix(from: landed).contains(1))
        expectNoDifference(double.state.withLock(\.enhancedToggleCalls).map(\.enabled), [false, true])
    }

    @Test func anAppThatAnswersIsReportedWhileAnotherStillHangs() async {
        let released = DispatchSemaphore(value: 0)
        let hung = ProcessAXWorker(
            pid: 50, connectionID: 1,
            stall: {
                defer { released.signal() }
                return released.wait(timeout: .now() + 1) == .success ? nil : .seconds(2)
            })
        let ready = ProcessAXWorker(pid: 99, connectionID: 1, stall: { nil })
        var access = TestAXWindowState().makeAccess()
        access.workers = { pid in pid == hung.pid ? hung : ready }
        let writer = FrameWriter(accessor: access, isAssistiveTechnologyActive: { false })
        let target = CGRect(x: 20, y: 40, width: 900, height: 700)
        let report = await writer.write([FrameWriteRequest(windowID: 1, pid: hung.pid, targetFrame: target), FrameWriteRequest(windowID: 2, pid: ready.pid, targetFrame: target)], displays: []) {
            settled in settled.outcomes[2].map { _ in _ = released.signal() }
        }
        expectNoDifference(report.outcomes, [1: .applied(target), 2: .applied(target)])
    }

    @Test func aLaterWriteTakesTheWindowFromAnAnimationInProgress() async throws {
        let double = TestAXWindowState()
        let writer = FrameWriter(accessor: double.makeAccess(), isAssistiveTechnologyActive: { false })
        let replacement = CGRect(x: 500, y: 500, width: 300, height: 200)
        let later = Mutex<Task<FrameWriteReport, Never>?>(nil)
        let clock = HeldClock { _ in later.withLock { held in held = held ?? Task.immediate { await writer.write([FrameWriteRequest(windowID: 42, pid: 50, targetFrame: replacement)], displays: []) } }
        }
        let animated = await writer.write(
            [FrameWriteRequest(windowID: 42, pid: 50, targetFrame: CGRect(x: 100, y: 0, width: 100, height: 100))], from: [42: CGRect(x: 0, y: 0, width: 100, height: 100)],
            motion: .eased(.linear, over: .milliseconds(32), every: .milliseconds(16)), displays: [], clock: clock)
        let replaced = try #require(later.withLock { held in held })
        let landed = await replaced.value
        expectNoDifference(animated.outcomes, [42: .superseded])
        expectNoDifference(landed.outcomes, [42: .applied(replacement)])
        expectNoDifference(Set(double.state.withLock(\.writeCalls).map(\.frame)), [replacement])
    }

    // --- [ACTIONS]

    @Test(
        arguments: [
            ("Name:Mark as Read\nTarget:0x600\nSelector:(null)", "Mark as Read"), ("Name:\nTarget:0x600\nSelector:open:", ""), ("AXPress", nil), ("Name:Mark as Read", nil),
            ("Name:Two\nLines\nTarget:0x600\nSelector:open:", nil)
        ] as [(String, String?)]) func aCustomActionIsNamedByItsOwnText(text: String, expected: String?)
    { expectNoDifference(NSAccessibility.Action(rawValue: text).customName, expected) }

    // --- [FOCUS]

    @Test(
        arguments: [
            ("/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/bin/wine64-preloader", nil, true), ("/private/tmp/winetemp-41/Game.exe", nil, true),
            ("/Applications/Safari.app/Contents/MacOS/Safari", "Wine Cellar", false), (nil, "Wine", true), (nil, "Safari", false), (nil, nil, false)
        ] as [(String?, String?, Bool)]) func anAppRunningThroughWineIsToldByItsFileAndByItsNameOnlyWithoutOne(path: String?, name: String?, isWine: Bool)
    { expectNoDifference(ApplicationSigns.wine.match(executable: path.map { path in URL(filePath: path) }, name: name), isWine) }

    enum FocusStep: Equatable, Sendable {
        case keyFocus(ProcessSerial, CGWindowID, isGained: Bool)
        case wait(Duration)
        case front(ProcessSerial, CGWindowID)
        case raise(CGWindowID, pid_t)
    }

    private static let owner = ProcessSerial(number: 153)
    private static let handoffs: [(handoff: Duration?, steps: [FocusStep])] = [
        (.milliseconds(12), [.keyFocus(owner, 7, isGained: false), .wait(.milliseconds(12)), .keyFocus(owner, 11, isGained: true), .front(owner, 11), .raise(11, 99)]),
        (nil, [.front(owner, 11), .raise(11, 99)])
    ]

    @Test(arguments: Self.handoffs) func theKeyboardIsHandedOverBeforeTheWindowComesForward(handoff: Duration?, steps: [FocusStep]) async throws {
        let taken = Mutex<[FocusStep]>([])
        let take: @Sendable (FocusStep) -> Void = { step in taken.withLock { steps in steps.append(step) } }
        let driver = FocusDriver(
            serial: { pid in pid == 99 ? Self.owner : nil }, postKeyFocus: { serial, windowID, isGained in take(.keyFocus(serial, windowID, isGained: isGained)) },
            focusKeyWindow: { serial, windowID, _, _ in take(.front(serial, windowID)) })
        let access = TestAXWindowState().makeAccess { windowID, pid in take(.raise(windowID, pid)) }
        try await driver.focus(11, of: 99, through: access, replacing: 7, handoff: handoff, clock: HeldClock { delay in take(.wait(delay)) })
        expectNoDifference(taken.withLock(\.self), steps)
    }
}
