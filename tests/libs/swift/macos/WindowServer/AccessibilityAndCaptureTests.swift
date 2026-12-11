internal import AppKit
internal import Clocks
internal import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CustomDump
internal import Errors
internal import Foundation
internal import Imaging
@unsafe @preconcurrency internal import IOSurface
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import Synchronization
internal import Testing
internal import TestSupport
internal import WindowLayout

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
        var enhancedWriteError: DomainError<WindowServerReason>?
        var readBackError: DomainError<WindowServerReason>?
        var framesByWindow: [CGWindowID: CGRect] = [:]
        var writeCalls: [WriteCall] = []
        var enhancedToggleCalls: [(pid: pid_t, enabled: Bool)] = []
        var raisedWindows: [CGWindowID] = []
        var systemMenuCalls: [SystemWindowAction] = []
    }

    let state = Mutex(State())

    func makeAccess() -> AXWindowAccess {
        AXWindowAccess(
            frame: { [self] windowID, _ throws(DomainError<WindowServerReason>) -> CGRect? in
                if let readBackError = state.withLock({ current in current.readBackError }) {
                    throw readBackError
                }
                return state.withLock { current in current.framesByWindow[windowID] }
            },
            role: { _, _ in .window },
            isSettable: { _, _, _ in true },
            writeFrameAttribute: { [self] attribute, value, windowID, pid throws(DomainError<WindowServerReason>) in
                guard case .rect(let rect) = value else {
                    throw DomainError<WindowServerReason>(subject: attribute.rawValue, reason: .invalidValue(value))
                }
                state.withLock { current in
                    current.writeCalls.append(WriteCall(windowID: windowID, pid: pid, attribute: attribute, frame: rect))
                    current.framesByWindow[windowID] = rect
                }
            },
            enhancedUserInterface: { [self] pid in
                state.withLock { current in current.enhancedByPID[pid] ?? false }
            },
            setEnhancedUserInterface: { [self] enabled, pid throws(DomainError<WindowServerReason>) in
                if let writeError = state.withLock({ current in current.enhancedWriteError }) {
                    throw writeError
                }
                state.withLock { current in
                    current.enhancedToggleCalls.append((pid, enabled))
                    current.enhancedByPID[pid] = enabled
                }
            },
            performRaise: { [self] windowID, _ in
                state.withLock { current in
                    current.raisedWindows.append(windowID)
                }
            },
            performSystemMenuAction: { [self] selectorName, _, _ in
                state.withLock { current in
                    current.systemMenuCalls.append(selectorName)
                }
            },
        )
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
            captureBackingStore: { [self] ids, _, _ in
                state.withLock { current in
                    current.backingStoreCalls += 1
                    current.backingStoreRequests.append(ids)
                    return current.backingStoreImages
                }
            },
            captureViaScreenCaptureKit: { [self] _, _, _, _ async throws(DomainError<WindowServerReason>) -> CGImage in
                let image = state.withLock { current -> CGImage? in
                    current.scCalls += 1
                    return current.scImage
                }
                guard let image else {
                    throw DomainError<WindowServerReason>(subject: "mock SC", reason: .noBackingStore)
                }
                return image
            },
            markTransient: { [self] _ in
                state.withLock { current in current.markedTransientCount += 1 }
            },
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func makeSolidImage(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat, width: Int = 16, height: Int = 16) throws -> CGImage {
    let space = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
    let rawContext = unsafe CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: bitmapInfo)
    let context = try #require(rawContext)
    context.setFillColor(red: red * alpha, green: green * alpha, blue: blue * alpha, alpha: alpha)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(context.makeImage())
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite
struct AccessibilityAndCaptureTests {
    @Test
    func circuitBreakerTripsOnUnresponsiveStallsAndRecoversAfterCooldown() async {
        let clock = TestClock()
        let stallSeconds = Mutex<Double?>(1.5)
        let detachedCount = Mutex(0)

        let worker = ProcessAXWorker(
            pid: 500,
            connectionID: 1,
            policy: AXWorkerPolicy(
                unresponsiveStallThreshold: .seconds(1),
                circuitBreakerFailureThreshold: 2,
                circuitBreakerCooldown: .seconds(5),
                droppedAttributeRetryCap: 2,
            ),
            responsivenessProbe: { _, _ in stallSeconds.withLock { $0 } },
            startObserver: { _, _, _ in
                { @Sendable in
                    detachedCount.withLock { count in count += 1 }
                }
            },
            clock: clock,
            spawnDedicatedThread: false,
        )

        let first = await worker.perform { 1 }
        let second = await worker.perform { 2 }
        let third = await worker.perform { 3 }

        guard case .unresponsive(let s1) = first else { Issue.record("Expected unresponsive"); return }
        expectNoDifference(s1, 1.5)
        guard case .unresponsive = second else { Issue.record("Expected second unresponsive"); return }
        guard case .circuitOpen(let remaining) = third else { Issue.record("Expected circuit open"); return }
        expectNoDifference(remaining, .seconds(5))

        stallSeconds.withLock { value in value = nil }
        await clock.advance(by: .seconds(5))
        let recovered = await worker.perform { 42 }
        guard case .success(let value) = recovered else { Issue.record("Expected success after cooldown"); return }
        expectNoDifference(value, 42)

        expectNoDifference(worker.consumeRetryBudget(for: .enhancedUserInterface), true)
        expectNoDifference(worker.consumeRetryBudget(for: .enhancedUserInterface), true)
        expectNoDifference(worker.consumeRetryBudget(for: .enhancedUserInterface), false)
    }

    @Test
    func frameWriterAppliesTripleSetTogglesEnhancedUIOnceAndRunsFourStepFocus() async throws {
        let double = TestAXWindowState()
        double.state.withLock { current in current.enhancedByPID[99] = true }
        let accessor = double.makeAccess()
        let target = CGRect(x: 20, y: 40, width: 900, height: 700)

        let result = try await FrameWriter.apply(
            target,
            to: 11,
            pid: 99,
            accessor: accessor,
            policy: FrameWritePolicy(mode: .tripleSet, suspendEnhancedUserInterface: true, verifyReadBack: true),
        )
        expectNoDifference(result, target)

        let writeAttrs = double.state.withLock(\.writeCalls).map(\.attribute)
        expectNoDifference(writeAttrs, [.size, .position, .size])
        let toggles = double.state.withLock(\.enhancedToggleCalls)
        expectNoDifference(toggles.map(\.enabled), [false, true])

        let clock = TestClock()
        let sequence = Mutex<[String]>([])
        let driver = FocusDriver(
            processSerialNumber: { pid in pid == 99 ? 0x99 : nil },
            postHandoff: { psn in
                sequence.withLock { list in list.append("handoff:\(psn)") }
            },
            focusKeyWindow: { psn, windowID, options in
                sequence.withLock { list in list.append("focus:\(psn):\(windowID):\(options)") }
            },
        )
        let focusTask = Task {
            try await FrameWriter.focusWindow(
                windowID: 11,
                pid: 99,
                accessor: accessor,
                sameAppHandoff: true,
                driver: driver,
                policy: FrameWritePolicy(focusStepDelay: .milliseconds(12)),
                clock: clock,
            )
        }
        await clock.advance(by: .milliseconds(12))
        try await focusTask.value
        expectNoDifference(sequence.withLock { $0 }, ["handoff:153", "focus:153:11:2"])
        expectNoDifference(double.state.withLock(\.raisedWindows), [11])

        try FrameWriter.invokeSystemTilingMenu(.leftHalf, windowID: 11, pid: 99, accessor: accessor)
        expectNoDifference(double.state.withLock(\.systemMenuCalls), [.leftHalf])

        let nilReadBackAccess = AXWindowAccess(
            frame: { _, _ in nil },
            role: { _, _ in .window },
            isSettable: { _, _, _ in true },
            writeFrameAttribute: { _, _, _, _ in },
            enhancedUserInterface: { _ in false },
            setEnhancedUserInterface: { _, _ in },
            performRaise: { _, _ in },
            performSystemMenuAction: { _, _, _ in },
        )
        await #expect(throws: DomainError<WindowServerReason>(subject: "window 11 frame", reason: .unanswered)) {
            _ = try await FrameWriter.apply(
                target,
                to: 11,
                pid: 99,
                accessor: nilReadBackAccess,
                policy: FrameWritePolicy(mode: .positionThenSize, suspendEnhancedUserInterface: false, verifyReadBack: true),
            )
        }
    }

    @Test
    func frameMotionRespectsReducedMotionAndBezierCurve() async {
        let from = CGRect(x: 0, y: 0, width: 100, height: 100)
        let to = CGRect(x: 200, y: 100, width: 300, height: 400)
        let instantMotion = FrameMotion(from: from, to: to, policy: .instant)
        expectNoDifference(instantMotion.frame(atProgress: 0.25), to)

        let clock = TestClock()
        let motion = FrameMotion(
            from: from,
            to: to,
            policy: MotionPolicy(duration: .milliseconds(48), stepInterval: .milliseconds(16), curve: .easeOut),
        )
        let stream = motion.frames(clock: clock)
        var iterator = stream.makeAsyncIterator()
        var frames: [CGRect] = []
        for _ in 0..<3 {
            await clock.advance(by: .milliseconds(16))
            if let frame = await iterator.next() { frames.append(frame) }
        }
        expectNoDifference(frames.count, 3)
        expectNoDifference(frames.last, to)
    }

    @Test
    func frameBatchWriterCoalescesByLaneAndSuspendsEnhancedUIOncePerPID() async {
        let double = TestAXWindowState()
        double.state.withLock { current in current.enhancedByPID[50] = true }
        let writer = FrameBatchWriter(accessor: double.makeAccess(), policy: FrameWritePolicy(mode: .positionThenSize))

        let requests = [
            FrameWriteRequest(windowID: 1, pid: 50, targetFrame: CGRect(x: 0, y: 0, width: 300, height: 300), lane: .ordinary),
            FrameWriteRequest(windowID: 1, pid: 50, targetFrame: CGRect(x: 50, y: 50, width: 500, height: 400), lane: .ordinary),
            FrameWriteRequest(windowID: 2, pid: 50, targetFrame: CGRect(x: 10, y: 20, width: 400, height: 300), lane: .ordinary),
        ]
        writer.enqueue(requests.span)
        expectNoDifference(writer.pendingCount, 2)

        let report = await writer.flush()
        expectNoDifference(report.applied.count, 2)
        expectNoDifference(report.applied[1], CGRect(x: 50, y: 50, width: 500, height: 400))
        expectNoDifference(double.state.withLock(\.enhancedToggleCalls).map(\.enabled), [false, true])
    }

    @Test
    func captureServicePrefersScreenCaptureKitFallsBackToBackingStoreAndUnionsChildSheets() async throws {
        let transparent = try makeSolidImage(red: 0, green: 0, blue: 0, alpha: 0)
        let visible = try makeSolidImage(red: 0.2, green: 0.6, blue: 0.9, alpha: 1)

        let connection = try ServerConnection(transport: ServerTransport(openConnection: { 10 }))
        let windows = [
            WindowRecord(id: 10, ownerPID: 50, bounds: CGRect(x: 100, y: 100, width: 600, height: 400)),
            WindowRecord(id: 11, ownerPID: 50, bounds: CGRect(x: 150, y: 80, width: 400, height: 500), parentID: 10),
        ]
        let catalog = WindowCatalog(connection: connection, source: .snapshot(windows))
        let captureDouble = TestCaptureState()
        captureDouble.state.withLock { current in
            current.backingStoreImages = [transparent]
            current.scImage = visible
        }

        let service = CaptureService(connection: connection, catalog: catalog, source: captureDouble.makeSource())
        let captured = try await service.captureWindow(10)

        expectNoDifference(captureDouble.state.withLock(\.scCalls), 1)
        expectNoDifference(captureDouble.state.withLock(\.backingStoreCalls), 0)
        expectNoDifference(captureDouble.state.withLock(\.markedTransientCount), 1)
        expectNoDifference(captured.childWindowIDs, [11])
        expectNoDifference(captured.capturedBounds, CGRect(x: 100, y: 80, width: 600, height: 500))

        captureDouble.state.withLock { current in
            current.scImage = nil
            current.backingStoreImages = [visible]
        }
        let fallbackCaptured = try await service.captureWindow(10)
        expectNoDifference(captureDouble.state.withLock(\.scCalls), 2)
        expectNoDifference(captureDouble.state.withLock(\.backingStoreCalls), 3)
        expectNoDifference(captureDouble.state.withLock(\.backingStoreRequests), [[10, 11], [10], [11]])
        expectNoDifference(fallbackCaptured.childWindowIDs, [11])

        captureDouble.state.withLock { current in
            current.backingStoreImages = [transparent]
        }
        let failure = await #expect(throws: DomainError<WindowServerReason>.self) {
            _ = try await service.captureWindow(10)
        }
        let attemptCount: Int? =
            switch failure?.reason {
                case .attempts(let attempts): attempts.count
                default: nil
            }
        expectNoDifference(attemptCount, 2)
    }

    @Test
    func wallpaperPaletteServiceThrottlesExtractionsWithTestClock() async throws {
        let wallpaper = try makeSolidImage(red: 0.1, green: 0.4, blue: 0.9, alpha: 1.0, width: 32, height: 32)
        let captureCount = Mutex(0)
        let clock = TestClock()
        let service = WallpaperPaletteService(
            captureWallpaperImage: { _ in
                captureCount.withLock { count in count += 1 }
                return (700, wallpaper)
            },
            systemAccentSwatch: {
                ImagePalette.Swatch(linearRGB: SIMD3(0, 0.5, 1), weight: 1)
            },
            clock: clock,
            policy: WallpaperPalettePolicy(throttleInterval: .seconds(2), swatchCount: 4),
        )

        let first = try await service.resolvePalette(mode: .wallpaper)
        let second = try await service.resolvePalette(mode: .wallpaper)
        expectNoDifference(captureCount.withLock { $0 }, 1)
        expectNoDifference(first, second)

        await clock.advance(by: .seconds(3))
        _ = try await service.resolvePalette(mode: .wallpaper)
        expectNoDifference(captureCount.withLock { $0 }, 2)
    }

    @Test
    func menuBarClearanceComputesUnobstructedSpanBetweenLeftMenuAndStatusItems() async {
        let clock = TestClock()
        let monitor = MenuBarClearanceMonitor(
            sampler: { displayID, displayBounds, menuBarHeight, _ in
                MenuBarClearance(
                    displayID: displayID,
                    menuBarHeight: menuBarHeight,
                    leftOccupiedMaxX: displayBounds.minX + 420,
                    rightOccupiedMinX: displayBounds.maxX - 280,
                )
            },
            clock: clock,
        )
        let clearance = await monitor.refresh(
            displayID: 1,
            displayBounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
            menuBarHeight: 24,
            frontmostPID: 42,
        )
        expectNoDifference(clearance.clearSpan, 420.0...1232.0)
        expectNoDifference(clearance.unobstructedWidth, 812)
    }

    @Test
    func frameWriterSkipsEnhancedUIForAssistiveTechAndRecoversFromElectronCannotComplete() async throws {
        let target = CGRect(x: 10, y: 20, width: 800, height: 600)
        let assistiveDouble = TestAXWindowState()
        assistiveDouble.state.withLock { current in current.enhancedByPID[99] = true }

        let assistiveResult = try await FrameWriter.apply(
            target,
            to: 11,
            pid: 99,
            accessor: assistiveDouble.makeAccess(),
            isAssistiveTechnologyActive: { true },
        )
        expectNoDifference(assistiveResult, target)
        expectNoDifference(assistiveDouble.state.withLock(\.enhancedToggleCalls).isEmpty, true)

        let electronDouble = TestAXWindowState()
        electronDouble.state.withLock { current in
            current.enhancedByPID[100] = true
            current.enhancedWriteError = DomainError<WindowServerReason>(subject: "AXEnhancedUserInterface", reason: .unanswered)
        }
        let electronResult = try await FrameWriter.apply(
            target,
            to: 12,
            pid: 100,
            accessor: electronDouble.makeAccess(),
            policy: FrameWritePolicy(mode: .positionThenSize, suspendEnhancedUserInterface: true, verifyReadBack: true),
            isAssistiveTechnologyActive: { false },
        )
        expectNoDifference(electronResult, target)
        expectNoDifference(electronDouble.state.withLock(\.writeCalls).map(\.attribute), [.position, .size])

        electronDouble.state.withLock { current in
            current.readBackError = DomainError<WindowServerReason>(subject: "frame readback", reason: .unanswered)
        }
        await #expect(throws: DomainError<WindowServerReason>(subject: "frame readback", reason: .unanswered)) {
            _ = try await FrameWriter.apply(
                target,
                to: 12,
                pid: 100,
                accessor: electronDouble.makeAccess(),
                isAssistiveTechnologyActive: { false },
            )
        }
    }

    @Test
    func processAXWorkerShutdownCancelsQueuedWorkWithoutLeakingContinuations() async {
        let worker = ProcessAXWorker(
            pid: 999,
            connectionID: 1,
            responsivenessProbe: { _, _ in nil },
            startObserver: { _, _, _ in {} },
            spawnDedicatedThread: true,
        )
        worker.shutdown()
        let outcome = await worker.perform { 42 }
        guard case .failed(let error) = outcome else {
            Issue.record("Expected cancelled outcome after shutdown")
            return
        }
        expectNoDifference(error.reason, .cancelled)
    }

    @Test
    func captureServiceCompositesChildSheetsOntoRootCanvas() async throws {
        let rootImage = try makeSolidImage(red: 1, green: 0, blue: 0, alpha: 1, width: 200, height: 100)
        let childImage = try makeSolidImage(red: 0, green: 0, blue: 1, alpha: 1, width: 50, height: 40)

        let connection = try ServerConnection(transport: ServerTransport(openConnection: { 10 }))
        let windows = [
            WindowRecord(id: 10, ownerPID: 50, bounds: CGRect(x: 0, y: 0, width: 200, height: 100)),
            WindowRecord(id: 11, ownerPID: 50, bounds: CGRect(x: 150, y: 60, width: 100, height: 80), parentID: 10),
        ]
        let catalog = WindowCatalog(connection: connection, source: .snapshot(windows))
        let captureDouble = TestCaptureState()
        captureDouble.state.withLock { current in
            current.backingStoreImages = [rootImage, childImage]
        }

        let service = CaptureService(
            connection: connection,
            catalog: catalog,
            source: captureDouble.makeSource(),
            policy: CapturePolicy(source: .backingStore, includeChildSheets: true, markTransientCache: true),
        )
        let captured = try await service.captureWindow(10)
        expectNoDifference(captured.capturedBounds, CGRect(x: 0, y: 0, width: 250, height: 140))
        expectNoDifference(captured.image.width, 250)
        expectNoDifference(captured.image.height, 140)
    }

    @Test
    func frameMotionCoordinatorPreemptsPriorAnimationOnSameWindow() async {
        let clock = TestClock()
        let coordinator = FrameMotionCoordinator()
        let applied = Mutex<[CGRect]>([])

        let first = coordinator.start(
            windowID: 42,
            motion: FrameMotion(
                from: CGRect(x: 0, y: 0, width: 100, height: 100),
                to: CGRect(x: 100, y: 0, width: 100, height: 100),
                policy: MotionPolicy(duration: .milliseconds(32), stepInterval: .milliseconds(16), curve: .linear),
            ),
            clock: clock,
        ) { rect in
            applied.withLock { items in items.append(rect) }
        }
        await Task.yield()

        let replacement = CGRect(x: 500, y: 500, width: 300, height: 200)
        let second = coordinator.start(
            windowID: 42,
            motion: FrameMotion(
                from: CGRect(x: 100, y: 100, width: 100, height: 100),
                to: replacement,
                policy: .instant,
            ),
            clock: clock,
        ) { rect in
            applied.withLock { items in items.append(rect) }
        }

        await first.value
        await second.value
        expectNoDifference(applied.withLock { items in items.last }, Optional(replacement))
    }
}
