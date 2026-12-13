internal import AppKit
internal import Clocks
internal import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CustomDump
internal import Foundation
internal import Rendering
@unsafe @preconcurrency internal import IOSurface
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import SwiftUI
internal import Synchronization
internal import Testing
internal import TestSupport
internal import Desktop
@testable internal import WindowServer

// --- [DOUBLES] -------------------------------------------------------------------------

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
        var systemMenuCalls: [SystemWindowAction] = []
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
                    case .bool, .number, .text, .date: throw WindowServerError(subject: attribute.rawValue, reason: .invalidValue(value))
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
            }, performRaise: { [self] windowID, _ in state.withLock { current in current.raisedWindows.append(windowID) } },
            performSystemMenuAction: { [self] selectorName, _, _ in state.withLock { current in current.systemMenuCalls.append(selectorName) } })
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
                case nil: throw WindowServerError(subject: "mock SC", reason: .noBackingStore)
                }
            }, markTransient: { [self] _ in state.withLock { current in current.markedTransientCount += 1 } })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite struct AccessibilityAndCaptureTests {
    @Test func circuitBreakerTripsOnUnresponsiveStallsAndRecoversAfterCooldown() async {
        let clock = TestClock()
        let stall = Mutex<Duration?>(.milliseconds(1500))
        let detachedCount = Mutex(0)

        let worker = ProcessAXWorker(
            pid: 500, connectionID: 1,
            policy: AXWorkerPolicy(unresponsiveStallThreshold: .seconds(1), circuitBreakerFailureThreshold: 2, circuitBreakerCooldown: .seconds(5), droppedAttributeRetryCap: 2),
            responsivenessProbe: { _, _ in stall.withLock { $0 } }, startObserver: { _, _, _ in { @Sendable in detachedCount.withLock { count in count += 1 } } }, clock: clock, route: .caller)

        let first = await worker.perform { 1 }
        let second = await worker.perform { 2 }
        let third = await worker.perform { 3 }
        expectNoDifference([first, second, third], [.unresponsive(stall: .milliseconds(1500)), .unresponsive(stall: .milliseconds(1500)), .circuitOpen(retryAfter: .seconds(5))])

        stall.withLock { value in value = nil }
        await clock.advance(by: .seconds(5))
        let recovered = await worker.perform { 42 }
        expectNoDifference(recovered, .success(42))
    }

    @Test func frameWriterAppliesTripleSetTogglesEnhancedUIOnceAndRunsFourStepFocus() async throws {
        let double = TestAXWindowState()
        double.state.withLock { current in current.enhancedByPID[99] = true }
        let accessor = double.makeAccess()
        let target = CGRect(x: 20, y: 40, width: 900, height: 700)

        let result = await FrameWriter(accessor: accessor, policy: FrameWritePolicy(mode: .tripleSet, suspendEnhancedUserInterface: true, verifyReadBack: true)).apply(target, to: 11, pid: 99)
        expectNoDifference(result.outcome, .applied(target))
        #expect(result.restorationFailure == nil)

        let writeAttrs = double.state.withLock(\.writeCalls).map(\.attribute)
        expectNoDifference(writeAttrs, [.size, .position, .size])
        let toggles = double.state.withLock(\.enhancedToggleCalls)
        expectNoDifference(toggles.map(\.enabled), [false, true])

        let clock = TestClock()
        let sequence = Mutex<[String]>([])
        let driver = FocusDriver(
            serial: { pid in pid == 99 ? ProcessSerial(number: 0x99) : nil }, postHandoff: { serial in sequence.withLock { list in list.append("handoff:\(serial.number)") } },
            focusKeyWindow: { serial, windowID, _ in sequence.withLock { list in list.append("focus:\(serial.number):\(windowID)") } })
        let focusTask = Task { try await FrameWriter(accessor: accessor).focus(windowID: 11, pid: 99, handoff: .milliseconds(12), driver: driver, clock: clock) }
        await clock.advance(by: .milliseconds(12))
        try await focusTask.value
        expectNoDifference(sequence.withLock { $0 }, ["handoff:153", "focus:153:11"])
        expectNoDifference(double.state.withLock(\.raisedWindows), [11])

        try accessor.performSystemMenuAction(.leftHalf, 11, 99)
        expectNoDifference(double.state.withLock(\.systemMenuCalls), [.leftHalf])

        let nilReadBackAccess = AXWindowAccess(
            frame: { _, _ in nil }, role: { _, _ in .window }, isSettable: { _, _, _ in true }, writeFrameAttribute: { _, _, _, _ in }, enhancedUserInterface: { _ in false },
            setEnhancedUserInterface: { _, _ in }, performRaise: { _, _ in }, performSystemMenuAction: { _, _, _ in })
        let refused = await FrameWriter(accessor: nilReadBackAccess, policy: FrameWritePolicy(mode: .positionThenSize, suspendEnhancedUserInterface: false, verifyReadBack: true)).apply(
            target, to: 11, pid: 99)
        expectNoDifference(refused.outcome, .failure(WindowServerError(subject: "window 11 frame", reason: .unanswered)))
    }

    @Test func frameMotionRespectsReducedMotionAndBezierCurve() async {
        let from = CGRect(x: 0, y: 0, width: 100, height: 100)
        let to = CGRect(x: 200, y: 100, width: 300, height: 400)
        let instantMotion = FrameMotion(from: from, to: to, policy: .instant)
        expectNoDifference(instantMotion.frame(atProgress: 0.25), to)

        let clock = TestClock()
        let stream = FrameMotion(from: from, to: to, policy: .eased(.easeOut, over: .milliseconds(48), every: .milliseconds(16))).frames(clock: clock)
        async let collected = stream.reduce(into: [CGRect]()) { frames, frame in frames.append(frame) }
        await clock.advance(by: .milliseconds(48))
        let frames = await collected
        expectNoDifference(frames.count, 3)
        expectNoDifference(frames.last, to)
    }

    @Test func frameBatchWriterCoalescesByLaneAndSuspendsEnhancedUIOncePerPID() async {
        let double = TestAXWindowState()
        double.state.withLock { current in current.enhancedByPID[50] = true }
        let writer = FrameWriter(accessor: double.makeAccess(), policy: FrameWritePolicy(mode: .positionThenSize))

        let requests = [
            FrameWriteRequest(windowID: 1, pid: 50, targetFrame: CGRect(x: 0, y: 0, width: 300, height: 300), lane: .ordinary),
            FrameWriteRequest(windowID: 1, pid: 50, targetFrame: CGRect(x: 50, y: 50, width: 500, height: 400), lane: .ordinary),
            FrameWriteRequest(windowID: 2, pid: 50, targetFrame: CGRect(x: 10, y: 20, width: 400, height: 300), lane: .ordinary)
        ]
        writer.enqueue(requests.span)
        expectNoDifference(writer.pendingCount, 2)

        let report = await writer.flush()
        expectNoDifference(report.outcomes, [1: .applied(CGRect(x: 50, y: 50, width: 500, height: 400)), 2: .applied(CGRect(x: 10, y: 20, width: 400, height: 300))])
        #expect(report.restorationFailures.isEmpty)
        expectNoDifference(double.state.withLock(\.enhancedToggleCalls).map(\.enabled), [false, true])
    }

    @Test func captureServicePrefersScreenCaptureKitFallsBackToBackingStoreAndUnionsChildSheets() async throws {
        let transparent = try OffscreenCanvas.makeSolidImage(OffscreenCanvas.Spec(width: 16, height: 16, gamut: .sRGB), red: 0, green: 0, blue: 0, alpha: 0)
        let visible = try OffscreenCanvas.makeSolidImage(OffscreenCanvas.Spec(width: 16, height: 16, gamut: .sRGB), red: 0.2, green: 0.6, blue: 0.9)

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

    @Test func wallpaperPaletteServiceThrottlesExtractionsWithTestClock() async throws {
        let wallpaper = try OffscreenCanvas.makeSolidImage(OffscreenCanvas.Spec(width: 32, height: 32, gamut: .sRGB), red: 0.1, green: 0.4, blue: 0.9)
        let captureCount = Mutex(0)
        let clock = TestClock()
        let service = WallpaperPaletteService(
            captureWallpaper: { _ in
                captureCount.withLock { count in count += 1 }
                return (700, wallpaper)
            }, systemAccent: { ImagePalette.Swatch(linearRGB: SIMD3(0, 0.5, 1), weight: 1) }, imagingQueue: nil, clock: clock, swatchCount: 4)

        let first = try await service.palette(for: .wallpaper, maximumAge: .seconds(2))
        let second = try await service.palette(for: .wallpaper, maximumAge: .seconds(2))
        expectNoDifference(captureCount.withLock { $0 }, 1)
        expectNoDifference(first, second)

        await clock.advance(by: .seconds(3))
        _ = try await service.palette(for: .wallpaper, maximumAge: .seconds(2))
        expectNoDifference(captureCount.withLock { $0 }, 2)
    }

    @Test func menuBarClearanceComputesUnobstructedSpanBetweenLeftMenuAndStatusItems() {
        let clearance = MenuBarClearance(displayID: 1, menuBarHeight: 24, leftOccupiedMaxX: 420, rightOccupiedMinX: 1232)
        expectNoDifference(clearance.clearSpan, 420.0..<1232.0)
        expectNoDifference(clearance.unobstructedWidth, 812)
    }

    @Test func frameWriterSkipsEnhancedUIForAssistiveTechAndRecoversFromElectronCannotComplete() async {
        let target = CGRect(x: 10, y: 20, width: 800, height: 600)
        let assistiveDouble = TestAXWindowState()
        assistiveDouble.state.withLock { current in current.enhancedByPID[99] = true }

        let assistiveResult = await FrameWriter(accessor: assistiveDouble.makeAccess(), isAssistiveTechnologyActive: { true }).apply(target, to: 11, pid: 99)
        expectNoDifference(assistiveResult.outcome, .applied(target))
        #expect(assistiveResult.restorationFailure == nil)
        expectNoDifference(assistiveDouble.state.withLock(\.enhancedToggleCalls).isEmpty, true)

        let electronDouble = TestAXWindowState()
        electronDouble.state.withLock { current in
            current.enhancedByPID[100] = true
            current.enhancedWriteError = WindowServerError(subject: "AXEnhancedUserInterface", reason: .unanswered)
        }
        let electronResult = await FrameWriter(
            accessor: electronDouble.makeAccess(), policy: FrameWritePolicy(mode: .positionThenSize, suspendEnhancedUserInterface: true, verifyReadBack: true), isAssistiveTechnologyActive: { false }
        ).apply(target, to: 12, pid: 100)
        expectNoDifference(electronResult.outcome, .applied(target))
        #expect(electronResult.restorationFailure == nil)
        expectNoDifference(electronDouble.state.withLock(\.writeCalls).map(\.attribute), [.position, .size])

        electronDouble.state.withLock { current in current.readBackError = WindowServerError(subject: "frame readback", reason: .unanswered) }
        let refused = await FrameWriter(accessor: electronDouble.makeAccess(), isAssistiveTechnologyActive: { false }).apply(target, to: 12, pid: 100)
        expectNoDifference(refused.outcome, .failure(WindowServerError(subject: "frame readback", reason: .unanswered)))
    }

    @Test func processAXWorkerShutdownCancelsQueuedWorkWithoutLeakingContinuations() async {
        let worker = ProcessAXWorker(pid: 999, connectionID: 1, responsivenessProbe: { _, _ in nil }, startObserver: { _, _, _ in {} })
        worker.shutdown()
        let outcome = await worker.perform { 42 }
        expectNoDifference(outcome, .failed(WindowServerError(subject: "AXWorker(999)", reason: .cancelled)))
    }

    @Test func captureServiceCompositesChildSheetsOntoRootCanvas() async throws {
        let rootImage = try OffscreenCanvas.makeSolidImage(OffscreenCanvas.Spec(width: 200, height: 100, gamut: .sRGB), red: 1, green: 0, blue: 0)
        let childImage = try OffscreenCanvas.makeSolidImage(OffscreenCanvas.Spec(width: 50, height: 40, gamut: .sRGB), red: 0, green: 0, blue: 1)

        let windows = [
            WindowRecord(id: 10, ownerPID: 50, bounds: CGRect(x: 0, y: 0, width: 200, height: 100)),
            WindowRecord(id: 11, ownerPID: 50, bounds: CGRect(x: 150, y: 60, width: 100, height: 80), parentID: 10)
        ]
        let connection = try ServerConnection(transport: ServerTransport(openConnection: { 10 }, windows: { _, _, _ in windows }))
        let captureDouble = TestCaptureState()
        captureDouble.state.withLock { current in current.backingStoreImages = [rootImage, childImage] }

        let service = CaptureService(connection: connection, method: .backingStore, source: captureDouble.makeSource())
        let captured = try await service.captureWindow(10)
        expectNoDifference(captured.bounds, CGRect(x: 0, y: 0, width: 250, height: 140))
        expectNoDifference(captured.image.width, 250)
        expectNoDifference(captured.image.height, 140)
    }

    @Test func frameMotionCoordinatorPreemptsPriorAnimationOnSameWindow() async {
        let clock = TestClock()
        let coordinator = FrameMotionCoordinator()
        let applied = Mutex<[CGRect]>([])

        let first = coordinator.start(
            windowID: 42,
            motion: FrameMotion(
                from: CGRect(x: 0, y: 0, width: 100, height: 100), to: CGRect(x: 100, y: 0, width: 100, height: 100), policy: .eased(.linear, over: .milliseconds(32), every: .milliseconds(16))),
            clock: clock
        ) { rect in applied.withLock { items in items.append(rect) } }
        await Task.yield()

        let replacement = CGRect(x: 500, y: 500, width: 300, height: 200)
        let second = coordinator.start(windowID: 42, motion: FrameMotion(from: CGRect(x: 100, y: 100, width: 100, height: 100), to: replacement, policy: .instant), clock: clock) { rect in
            applied.withLock { items in items.append(rect) }
        }

        await first.value
        await second.value
        expectNoDifference(applied.withLock { items in items.last }, Optional(replacement))
    }
}
