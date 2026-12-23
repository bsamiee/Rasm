internal import AppKit
internal import AsyncAlgorithms
internal import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CustomDump
internal import Desktop
internal import Dispatch
internal import Foundation
@unsafe @preconcurrency internal import IOSurface
internal import Rendering
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import SwiftUI
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessAXWorker {
    fileprivate func outcome<Value: Sendable>(priority: AXCallPriority = .medium, _ operation: @escaping @Sendable () throws(WindowServerError) -> Value) async -> Result<Value, WindowServerError> {
        await Result { () async throws(WindowServerError) in try await perform(priority: priority, operation: operation) }
    }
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
        var raisedWindows: [CGWindowID] = []
    }

    let state = Mutex(State())

    func makeAccess() -> AXWindowAccess {
        AXWindowAccess(
            frame: { [self] windowID, _ throws(WindowServerError) -> CGRect? in
                try state.withLock { current throws(WindowServerError) -> CGRect? in
                    switch current.readBackError {
                    case let failure?: throw failure
                    case nil: current.framesByWindow[windowID]
                    }
                }
            }, role: { _, _ in .window }, isSettable: { _, _, _ in true },
            writeFrameAttribute: { [self] attribute, value, windowID, pid throws(WindowServerError) in
                let rect =
                    switch value {
                    case .rect(let rect): rect
                    case .bool, .number, .text, .date: throw WindowServerError(.invalidValue(value))
                    }
                state.withLock { current in
                    current.writeCalls.append(WriteCall(windowID: windowID, pid: pid, attribute: attribute, frame: rect))
                    current.framesByWindow[windowID] = rect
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
            }, performRaise: { [self] windowID, _ in state.withLock { current in current.raisedWindows.append(windowID) } }, performSystemMenuAction: { _, _, _ in })
    }
}

private final class TestCaptureState: Sendable {
    struct State: Sendable {
        var backingStoreImages: [CGImage] = []
        var scImage: CGImage?
        var markedTransientCount = 0
        var backingStoreCalls = 0
        var backingStoreRequests: [[CGWindowID]] = []
        var scCalls = 0
    }

    let state = Mutex(State())

    func makeSource() -> WindowCaptureSource {
        WindowCaptureSource(
            backingStore: { [self] ids, _, _ in
                state.withLock { current in
                    current.backingStoreCalls += 1
                    current.backingStoreRequests.append(ids)
                    return current.backingStoreImages
                }
            },
            screenCaptureKit: { [self] _, area, shot async throws(WindowServerError) -> (image: CGImage, bounds: CGRect) in
                let image = state.withLock { current -> CGImage? in
                    current.scCalls += 1
                    return current.scImage
                }
                return switch image {
                case let image?: (image, area ?? shot.family.map(\.bounds).reduce(CGRect.null) { joint, bounds in joint.union(bounds) })
                case nil: throw WindowServerError(.noBackingStore)
                }
            }, markTransient: { [self] _ in state.withLock { current in current.markedTransientCount += 1 } })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct AccessibilityAndCaptureTests {

    // --- [ACCESSIBILITY]

    @Test func circuitBreakerTripsOnUnresponsiveStallsAndRecoversAfterCooldown() async {
        let clock = ScheduledClock()
        let policy = AXWorkerPolicy(circuitBreakerFailureThreshold: 2, circuitBreakerCooldown: .seconds(5))
        let stall = Mutex<Duration?>(.milliseconds(1500))

        let worker = ProcessAXWorker(pid: 500, connectionID: 1, policy: policy, responsivenessProbe: { _, _ in stall.withLock { $0 } }, startObserver: { _, _, _ in {} }, currentInstant: { clock.now })

        let first = await worker.outcome { 1 }
        let second = await worker.outcome { 2 }
        let third = await worker.outcome { 3 }
        expectNoDifference(
            [first, second, third],
            [
                .failure(WindowServerError(.unresponsive(stall: .milliseconds(1500)))), .failure(WindowServerError(.unresponsive(stall: .milliseconds(1500)))),
                .failure(WindowServerError(.circuitOpen(retryAfter: policy.circuitBreakerCooldown)))
            ])

        stall.withLock { value in value = nil }
        clock.advance(by: policy.circuitBreakerCooldown)
        let recovered = await worker.outcome { 42 }
        expectNoDifference(recovered, .success(42))
    }

    @Test func circuitBreakerIgnoresFastUnansweredFailuresAndTripsOnTimeouts() async {
        let clock = ScheduledClock()
        let policy = AXWorkerPolicy(messagingTimeout: .seconds(1), unresponsiveStallThreshold: .seconds(1), circuitBreakerFailureThreshold: 2, circuitBreakerCooldown: .seconds(5))
        let stall = Mutex<Duration?>(nil)
        let worker = ProcessAXWorker(pid: 500, connectionID: 1, policy: policy, responsivenessProbe: { _, _ in stall.withLock { $0 } }, startObserver: { _, _, _ in {} }, currentInstant: { clock.now })
        let unanswered = WindowServerError(.unanswered)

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
        expectNoDifference(slowResults + [blockedAfterTimeouts], [.failure(unanswered), .failure(unanswered), .failure(WindowServerError(.circuitOpen(retryAfter: policy.circuitBreakerCooldown)))])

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
        expectNoDifference(stalledResults + [blockedAfterStalled], [.failure(unanswered), .failure(unanswered), .failure(WindowServerError(.circuitOpen(retryAfter: policy.circuitBreakerCooldown)))])
    }

    @Test func processAXWorkerShutdownCancelsQueuedWorkWithoutLeakingContinuations() async {
        let worker = ProcessAXWorker(pid: 999, connectionID: 1, responsivenessProbe: { _, _ in nil }, startObserver: { _, _, _ in {} })
        worker.shutdown()
        let outcome = await worker.outcome { 42 }
        expectNoDifference(outcome, .failure(WindowServerError(.cancelled)))
    }

    @Test(.timeLimit(.minutes(1))) func processAXWorkerExecutesConcurrentCallsInParallel() async {
        let worker = ProcessAXWorker(pid: 500, connectionID: 1, responsivenessProbe: { _, _ in nil }, startObserver: { _, _, _ in {} })
        let firstArrived = DispatchSemaphore(value: 0)
        let secondArrived = DispatchSemaphore(value: 0)
        async let first = worker.outcome {
            firstArrived.signal()
            secondArrived.wait()
            return 1
        }
        async let second = worker.outcome {
            secondArrived.signal()
            firstArrived.wait()
            return 2
        }
        let outcomes = await [first, second]
        expectNoDifference(outcomes, [.success(1), .success(2)])
    }

    @Test(.timeLimit(.minutes(1))) func processAXWorkerBoundsConcurrencyAndCancelsQueuedWorkImmediately() async {
        let limit = 2
        let worker = ProcessAXWorker(pid: 500, connectionID: 1, policy: AXWorkerPolicy(maxConcurrentRequests: limit), responsivenessProbe: { _, _ in nil }, startObserver: { _, _, _ in {} })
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
                    release.wait()
                    state.withLock { current in current.active -= 1 }
                    return index
                }
            }
        }
        let saturated = await started.dropFirst(limit - 1).contains { _ in true }
        #expect(saturated)
        let queued = Task { await worker.outcome { 99 } }
        queued.cancel()
        let cancelled = await queued.value
        expectNoDifference(cancelled, .failure(WindowServerError(.cancelled)))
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

    @Test func performBatchDeduplicatesPreservesOrderAndTripsCircuitOnBatchSlowFailures() async {
        let clock = ScheduledClock()
        let policy = AXWorkerPolicy(messagingTimeout: .seconds(1), circuitBreakerFailureThreshold: 2, circuitBreakerCooldown: .seconds(5))
        let worker = ProcessAXWorker(pid: 500, connectionID: 1, policy: policy, responsivenessProbe: { _, _ in nil }, startObserver: { _, _, _ in {} }, currentInstant: { clock.now })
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
            throw WindowServerError(.unanswered)
        }
        expectNoDifference(failed, [.failure(WindowServerError(.unanswered)), .failure(WindowServerError(.unanswered))])
        let blocked = await worker.outcome { 42 }
        expectNoDifference(blocked, .failure(WindowServerError(.circuitOpen(retryAfter: policy.circuitBreakerCooldown))))
    }

    @Test func axElementRequestDeduplicatesPrunesAndScopesByRole() {
        let deduped = AXElementRequest(attributes: [.role, .title, .role, .value])
        expectNoDifference(deduped.attributes, [.role, .title, .value])

        #expect(!AXElementRequest.tree.attributes.contains(.windows))
        #expect(!AXElementRequest.tree.attributes.contains(.chromeAXNodeId))
        #expect(!AXElementRequest.tree.attributes.contains(.activationPoint))
        #expect(!AXElementRequest.tree.attributes.contains(.editableAncestor))
        #expect(!AXElementRequest.tree.attributes.contains(.allowedValues))
        #expect(!AXElementRequest.tree.attributes.contains(.selectedText))
        #expect(!AXElementRequest.leaf.includeWindowID)
        #expect(!AXElementRequest.leaf.attributes.contains(.closeButton))

        let button = Set(AXElementRequest.tree.attributes(for: .button))
        #expect(button.isSuperset(of: [.role, .title, .value, .edited, .modal, .sortDirection]))
        #expect(button.isDisjoint(with: [.closeButton, .document, .fullScreen, .menuItemCmdChar, .contentSize, .verticalScrollBar, .tabs, .visibleCharacterRange, .disclosedByRow]))

        let window = Set(AXElementRequest.tree.attributes(for: .window))
        #expect(window.isSuperset(of: [.role, .title, .closeButton, .document, .fullScreen, .minimized]))
        #expect(window.isDisjoint(with: [.menuItemCmdChar, .contentSize, .tabs]))

        let menuItem = Set(AXElementRequest.tree.attributes(for: .menuItem))
        #expect(menuItem.isSuperset(of: [.role, .title, .menuItemCmdChar, .menuItemMarkChar]))
        #expect(menuItem.isDisjoint(with: [.closeButton, .contentSize, .visibleCharacterRange]))

        let scrollArea = Set(AXElementRequest.tree.attributes(for: .scrollArea))
        #expect(scrollArea.isSuperset(of: [.role, .contentSize, .horizontalScrollBar, .verticalScrollBar]))
        #expect(scrollArea.isDisjoint(with: [.closeButton, .menuItemCmdChar]))
    }

    // --- [FRAMES]

    @Test func tripleSetRestoresEnhancedAccessibilityAndRejectsMissingReadBack() async {
        let double = TestAXWindowState()
        double.state.withLock { current in current.enhancedByPID[99] = true }
        let accessor = double.makeAccess()
        let target = CGRect(x: 20, y: 40, width: 900, height: 700)

        let writer = FrameWriter(accessor: accessor, policy: FrameWritePolicy(mode: .tripleSet, verifyReadBack: true), isAssistiveTechnologyActive: { false })
        let result = await writer.apply(target, to: 11, pid: 99, workAreas: [])
        expectNoDifference(result.outcome, .applied(target))
        expectNoDifference(result.restorationFailure, nil)

        let writeAttrs = double.state.withLock(\.writeCalls).map(\.attribute)
        expectNoDifference(writeAttrs, [.size, .position, .size])
        let toggles = double.state.withLock(\.enhancedToggleCalls)
        expectNoDifference(toggles.map(\.enabled), [false, true])

        let nilReadBackAccess = AXWindowAccess(
            frame: { _, _ in nil }, role: { _, _ in .window }, isSettable: { _, _, _ in true }, writeFrameAttribute: { _, _, _, _ in }, enhancedUserInterface: { _ in false },
            setEnhancedUserInterface: { _, _ in }, performRaise: { _, _ in }, performSystemMenuAction: { _, _, _ in })
        let refused = await FrameWriter(accessor: nilReadBackAccess, policy: FrameWritePolicy(mode: .positionThenSize, suspendEnhancedUserInterface: false, verifyReadBack: true)).apply(
            target, to: 11, pid: 99, workAreas: [])
        expectNoDifference(refused.outcome, .failure(WindowServerError(.unanswered)))
    }

    @Test func frameWriterSkipsEnhancedUIForAssistiveTechAndRecoversFromElectronCannotComplete() async {
        let target = CGRect(x: 10, y: 20, width: 800, height: 600)
        let assistiveDouble = TestAXWindowState()
        assistiveDouble.state.withLock { current in current.enhancedByPID[99] = true }

        let assistiveResult = await FrameWriter(accessor: assistiveDouble.makeAccess(), isAssistiveTechnologyActive: { true }).apply(target, to: 11, pid: 99, workAreas: [])
        expectNoDifference(assistiveResult.outcome, .applied(target))
        expectNoDifference(assistiveResult.restorationFailure, nil)
        expectNoDifference(assistiveDouble.state.withLock(\.enhancedToggleCalls).isEmpty, true)

        let electronDouble = TestAXWindowState()
        electronDouble.state.withLock { current in
            current.enhancedByPID[100] = true
            current.enhancedWriteError = WindowServerError(.unanswered)
        }
        let electronResult = await FrameWriter(
            accessor: electronDouble.makeAccess(), policy: FrameWritePolicy(mode: .positionThenSize, suspendEnhancedUserInterface: true, verifyReadBack: true), isAssistiveTechnologyActive: { false }
        ).apply(target, to: 12, pid: 100, workAreas: [])
        expectNoDifference(electronResult.outcome, .applied(target))
        expectNoDifference(electronResult.restorationFailure, nil)
        expectNoDifference(electronDouble.state.withLock(\.writeCalls).map(\.attribute), [.position, .size])

        electronDouble.state.withLock { current in current.readBackError = WindowServerError(.unanswered) }
        let refused = await FrameWriter(accessor: electronDouble.makeAccess(), isAssistiveTechnologyActive: { false }).apply(target, to: 12, pid: 100, workAreas: [])
        expectNoDifference(refused.outcome, .failure(WindowServerError(.unanswered)))
    }

    @Test func frameBatchWriterCoalescesByLaneAndSuspendsEnhancedUIOncePerPID() async {
        let double = TestAXWindowState()
        double.state.withLock { current in current.enhancedByPID[50] = true }
        let writer = FrameWriter(accessor: double.makeAccess(), policy: FrameWritePolicy(mode: .positionThenSize), isAssistiveTechnologyActive: { false })

        let requests = [
            FrameWriteRequest(windowID: 1, pid: 50, targetFrame: CGRect(x: 0, y: 0, width: 300, height: 300), lane: .ordinary),
            FrameWriteRequest(windowID: 1, pid: 50, targetFrame: CGRect(x: 50, y: 50, width: 500, height: 400), lane: .ordinary),
            FrameWriteRequest(windowID: 2, pid: 50, targetFrame: CGRect(x: 10, y: 20, width: 400, height: 300), lane: .closing)
        ]
        writer.enqueue(requests.span)
        expectNoDifference(writer.pendingCount, 2)

        let report = await writer.flush(in: [])
        expectNoDifference(report.outcomes, [1: .applied(CGRect(x: 50, y: 50, width: 500, height: 400)), 2: .applied(CGRect(x: 10, y: 20, width: 400, height: 300))])
        #expect(report.restorationFailures.isEmpty)
        expectNoDifference(double.state.withLock(\.writeCalls).map(\.windowID), [2, 2, 1, 1])
        expectNoDifference(double.state.withLock(\.enhancedToggleCalls).map(\.enabled), [false, true])
    }

    @Test func frameMotionRespectsReducedMotionAndBezierCurve() async throws {
        let from = CGRect(x: 0, y: 0, width: 100, height: 100)
        let to = CGRect(x: 200, y: 100, width: 300, height: 400)
        let instantMotion = FrameMotion(from: from, to: to, policy: .instant)
        expectNoDifference(instantMotion.frame(atProgress: 0.25), to)

        let duration = Duration.milliseconds(40)
        let interval = Duration.milliseconds(16)
        let waits = Mutex<[Duration]>([])
        let clock = ScheduledClock { delay in waits.withLock { $0.append(delay) } }
        let motion = FrameMotion(from: from, to: to, policy: .eased(.easeOut, over: duration, every: interval))
        let frames = await Array(motion.frames(clock: clock))
        let remainder = duration - interval - interval
        expectNoDifference(waits.withLock { $0 }, [interval, interval, remainder])
        let first = try #require(frames.first)
        let linearPosition = to.minX * CGFloat(interval / duration)
        #expect(first.minX > linearPosition)
        #expect(first.minX < to.minX)
        expectNoDifference(frames.last, to)
    }

    @Test(.timeLimit(.minutes(1))) func frameMotionCoordinatorPreemptsPriorAnimationOnSameWindow() async throws {
        let (pending, started) = AsyncStream<Void>.makeStream()
        defer { started.finish() }
        let clock = ScheduledClock { _ in
            started.yield(())
            try await Task.waitForCancellation()
        }
        let coordinator = FrameMotionCoordinator()
        let applied = Mutex<[CGRect]>([])

        let first = coordinator.start(
            windowID: 42,
            motion: FrameMotion(
                from: CGRect(x: 0, y: 0, width: 100, height: 100), to: CGRect(x: 100, y: 0, width: 100, height: 100), policy: .eased(.linear, over: .milliseconds(32), every: .milliseconds(16))),
            clock: clock
        ) { rect in applied.withLock { items in items.append(rect) } }
        _ = await pending.first { _ in true }

        let replacement = CGRect(x: 500, y: 500, width: 300, height: 200)
        let second = coordinator.start(windowID: 42, motion: FrameMotion(from: CGRect(x: 100, y: 100, width: 100, height: 100), to: replacement, policy: .instant), clock: clock) { rect in
            applied.withLock { items in items.append(rect) }
        }

        defer {
            first.cancel()
            second.cancel()
        }
        try #require(first.isCancelled)
        await first.value
        await second.value
        expectNoDifference(applied.withLock { $0 }, [replacement])
    }

    // --- [FOCUS]

    @Test func focusTransfersToTheOwnerBeforeRaisingItsWindow() async throws {
        let double = TestAXWindowState()
        let owner = ProcessSerial(number: 153)
        let handedOff = Mutex<ProcessSerial?>(nil)
        let driver = FocusDriver(
            serial: { $0 == 99 ? owner : nil }, postHandoff: { serial in handedOff.withLock { $0 = serial } },
            focusKeyWindow: { serial, windowID, options in
                expectNoDifference(handedOff.withLock { $0 }, .some(owner))
                expectNoDifference(serial, owner)
                expectNoDifference(windowID, 11)
                expectNoDifference(options, .causedByUser)
                expectNoDifference(double.state.withLock(\.raisedWindows), [])
            })
        let settle = Duration.milliseconds(12)
        let clock = ScheduledClock { delay in
            expectNoDifference(handedOff.withLock { $0 }, .some(owner))
            expectNoDifference(delay, settle)
        }
        let start = clock.now
        try await FrameWriter(accessor: double.makeAccess()).focus(windowID: 11, pid: 99, handoff: settle, driver: driver, clock: clock)
        expectNoDifference(start.duration(to: clock.now), settle)
        expectNoDifference(double.state.withLock(\.raisedWindows), [11])
    }

    @Test func processSerialFrontOptionsMatchSkyLightBitmask() {
        expectNoDifference(ProcessSerial.FrontOptions.allWindows.rawValue, 0x100)
        expectNoDifference(ProcessSerial.FrontOptions.causedByUser.rawValue, 0x200)
        expectNoDifference(ProcessSerial.FrontOptions.noWindows.rawValue, 0x400)
        expectNoDifference(ProcessSerial.FrontOptions.dontUnhide.rawValue, 0x800)
        expectNoDifference(ProcessSerial.FrontOptions([.allWindows, .causedByUser]).rawValue, 0x300)
    }

    // --- [CAPTURE]

    @Test(.tags(.metal)) func captureServicePrefersScreenCaptureKitFallsBackToBackingStoreAndUnionsChildSheets() async throws {
        let transparent = try CGImage.bitmap(width: 16, height: 16)
        let visible = try CGImage.bitmap(width: 16, height: 16, fill: CGColor(srgbRed: 0.2, green: 0.6, blue: 0.9, alpha: 1))

        let windows = [
            WindowRecord(id: 10, ownerPID: 50, bounds: CGRect(x: 100, y: 100, width: 600, height: 400)),
            WindowRecord(id: 11, ownerPID: 50, bounds: CGRect(x: 150, y: 80, width: 400, height: 500), parentID: 10)
        ]
        let connection = try ServerConnection(transport: ServerTransport(openConnection: { 10 }, windows: { _, _, _ in windows }))
        let captureDouble = TestCaptureState()
        captureDouble.state.withLock { current in
            current.backingStoreImages = [transparent]
            current.scImage = visible
        }

        let service = CaptureService(connection: connection, source: captureDouble.makeSource())
        let captured = try await service.captureWindow(10)

        expectNoDifference(captureDouble.state.withLock(\.scCalls), 1)
        expectNoDifference(captureDouble.state.withLock(\.backingStoreCalls), 0)
        expectNoDifference(captureDouble.state.withLock(\.markedTransientCount), 1)
        expectNoDifference(captured.children, [11])
        expectNoDifference(captured.bounds, CGRect(x: 100, y: 80, width: 600, height: 500))

        captureDouble.state.withLock { current in
            current.scImage = nil
            current.backingStoreImages = [visible]
        }
        let fallbackCaptured = try await service.captureWindow(10)
        expectNoDifference(captureDouble.state.withLock(\.scCalls), 2)
        expectNoDifference(captureDouble.state.withLock(\.backingStoreCalls), 3)
        expectNoDifference(captureDouble.state.withLock(\.backingStoreRequests), [[10, 11], [10], [11]])
        expectNoDifference(fallbackCaptured.children, [11])

        captureDouble.state.withLock { current in current.backingStoreImages = [transparent] }
        let failure = await #expect(throws: WindowServerError.self) { _ = try await service.captureWindow(10) }
        let attemptCount: Int? =
            switch failure?.reason {
            case .attempts(let attempts): attempts.count
            default: nil
            }
        expectNoDifference(attemptCount, 2)
    }

    @Test(.tags(.metal)) func capturePreservesChildStackingAndQuartzCoordinates() async throws {
        let rootImage = try CGImage.bitmap(width: 200, height: 100, fill: CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        let childImage = try CGImage.bitmap(width: 50, height: 40, fill: CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        let behind = try CGImage.bitmap(width: 40, height: 40, fill: CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))

        let windows = [
            WindowRecord(id: 11, ownerPID: 50, bounds: CGRect(x: 150, y: 60, width: 100, height: 80), parentID: 10),
            WindowRecord(id: 12, ownerPID: 50, bounds: CGRect(x: 125, y: 50, width: 80, height: 80), parentID: 10),
            WindowRecord(id: 10, ownerPID: 50, bounds: CGRect(x: 0, y: 0, width: 200, height: 100))
        ]
        let connection = try ServerConnection(transport: ServerTransport(openConnection: { 10 }, windows: { _, _, _ in windows }))
        let captureDouble = TestCaptureState()
        captureDouble.state.withLock { current in current.backingStoreImages = [rootImage, childImage, behind] }

        let service = CaptureService(connection: connection, method: .backingStore, source: captureDouble.makeSource())
        let captured = try await service.captureWindow(10)
        expectNoDifference(captured.bounds, CGRect(x: 0, y: 0, width: 250, height: 140))
        try #require(captured.image.width == 250 && captured.image.height == 140)
        let pixels = try captured.image.premultipliedRGBA8(in: CGColorSpace.sRGB)
        expectNoDifference(pixels[175, 80], SIMD4(0, 0, 255, 255))
        expectNoDifference(pixels[135, 80], SIMD4(0, 255, 0, 255))
        expectNoDifference(pixels[175, 20], SIMD4(255, 0, 0, 255))
        expectNoDifference(pixels[235, 20], .zero)
    }

    @Test func wallpaperPaletteExpiresAtItsMaximumAge() async throws {
        let wallpaper = try CGImage.bitmap(width: 32, height: 32, fill: CGColor(srgbRed: 0.1, green: 0.4, blue: 0.9, alpha: 1))
        let captureCount = Mutex(0)
        let clock = ScheduledClock()
        let maximumAge = Duration.seconds(2)
        let service = WallpaperPaletteService(
            captureWallpaper: { _ in
                captureCount.withLock { count in count += 1 }
                return (700, wallpaper)
            }, systemAccent: { ImagePalette.Swatch(linearRGB: SIMD3(0, 0.5, 1), weight: 1) }, imagingQueue: nil, currentInstant: { clock.now }, swatchCount: 4)

        let first = try await service.palette(for: .wallpaper, maximumAge: maximumAge)
        let second = try await service.palette(for: .wallpaper, maximumAge: maximumAge)
        expectNoDifference(captureCount.withLock { $0 }, 1)
        expectNoDifference(first, second)

        clock.advance(by: maximumAge)
        _ = try await service.palette(for: .wallpaper, maximumAge: maximumAge)
        expectNoDifference(captureCount.withLock { $0 }, 2)
    }
}
