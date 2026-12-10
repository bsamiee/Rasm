import CoreGraphics
import CustomDump
import Foundation
import KeyLayout
import Synchronization
import Testing
import WindowLayout

@testable import DesktopInput

// --- [DOUBLES] -------------------------------------------------------------------------

private final class TestEventTapState: Sendable {
    let secureInput = Mutex(false)
    let startedCount = Mutex(0)
    let stoppedCount = Mutex(0)
    let reenabledCount = Mutex(0)

    func makeClient() -> EventTapClient {
        EventTapClient(
            start: { [self] _, _, _ in
                startedCount.withLock { count in count += 1 }
                return { @Sendable [self] in
                    stoppedCount.withLock { count in count += 1 }
                }
            },
            isSecureInputActive: { [self] in
                secureInput.withLock { value in value }
            },
            reenable: { [self] in
                reenabledCount.withLock { count in count += 1 }
            },
        )
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite
struct EventTapAndDragTests {
    @Test
    func tracksModifierHoldDoubleTapMiddleClickAndKeyChordSwallowing() async throws {
        let double = TestEventTapState()
        let router = EventTapRouter(
            client: double.makeClient(),
            policy: EventTapPolicy(triggerModifier: .function, middleClickButtonNumber: 2, doubleTapInterval: .milliseconds(250), dragThreshold: 5),
        )
        try router.start()
        expectNoDifference(router.isRunning, true)

        let events = Mutex<[InputEvent]>([])
        let stream = router.events()
        let reader = Task {
            for await event in stream {
                events.withLock { items in items.append(event) }
                if events.withLock({ items in items.count }) == 7 {
                    break
                }
            }
        }
        await Task.yield()

        expectNoDifference(router.process(TapEventSample(kind: .flagsChanged, location: CGPoint(x: 100, y: 100), modifiers: [.function], timestamp: .milliseconds(100))), false)
        expectNoDifference(router.process(TapEventSample(kind: .keyDown, keyCode: 123, modifiers: [.function], timestamp: .milliseconds(120))), true)
        expectNoDifference(router.process(TapEventSample(kind: .flagsChanged, location: CGPoint(x: 100, y: 100), modifiers: [], timestamp: .milliseconds(200))), false)
        expectNoDifference(router.process(TapEventSample(kind: .flagsChanged, location: CGPoint(x: 100, y: 100), modifiers: [.function], timestamp: .milliseconds(320))), false)

        double.secureInput.withLock { $0 = true }
        expectNoDifference(router.process(TapEventSample(kind: .keyDown, keyCode: 0, modifiers: [], timestamp: .milliseconds(350))), false)
        double.secureInput.withLock { $0 = false }

        expectNoDifference(router.process(TapEventSample(kind: .otherMouseDown, location: CGPoint(x: 500, y: 500), buttonNumber: 2, timestamp: .milliseconds(400))), true)
        expectNoDifference(router.process(TapEventSample(kind: .otherMouseDragged, location: CGPoint(x: 515, y: 500), buttonNumber: 2, timestamp: .milliseconds(416))), true)
        expectNoDifference(router.process(TapEventSample(kind: .otherMouseUp, location: CGPoint(x: 515, y: 500), buttonNumber: 2, timestamp: .milliseconds(432))), true)

        await reader.value
        let recorded = events.withLock { $0 }

        expectNoDifference(
            recorded.map { event -> String in
                switch event {
                    case .modifierTrigger(let m): "mod:\(m.phase):\(m.isDoubleTap)"
                    case .keyChord(let s): "chord:\(s.keyCode)"
                    case .secureInputChanged(let e): "secure:\(e)"
                    case .mouseTrigger(let m): "mouse:\(m.phase)"
                    default: "other"
                }
            },
            [
                "mod:began:false",
                "chord:123",
                "mod:ended:false",
                "mod:began:true",
                "secure:true",
                "mod:cancelled:false",
                "secure:false",
            ],
        )
        router.stop()
        expectNoDifference(double.stoppedCount.withLock { $0 }, 1)
    }

    @Test
    func dragMonitorDetectsEdgeSnapZoneHoverAndSeamCrossingGuard() {
        let primary = EdgeSnapState<DisplayID>.DisplayTarget(
            displayID: 1,
            bounds: CGRect(x: 0, y: 0, width: 1440, height: 900),
            usableBounds: CGRect(x: 0, y: 24, width: 1440, height: 876),
        )
        let secondary = EdgeSnapState<DisplayID>.DisplayTarget(
            displayID: 2,
            bounds: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
            usableBounds: CGRect(x: 1440, y: 24, width: 1920, height: 1056),
        )
        let zones = ZoneLayout(name: "Columns", kind: .columns(count: 2, spacing: 10), showSpacing: true, spacing: 10)
        let snapshot = DragEnvironmentSnapshot(displays: [primary, secondary], zonesByDisplay: [1: zones], draggingWindowID: 77)
        let monitor = DragMonitor(snapshotProvider: { _ in snapshot })

        let begin = monitor.process(DragSample(phase: .began, cursor: CGPoint(x: 400, y: 400), timestampSeconds: 1.0, environment: snapshot))
        expectNoDifference(begin?.windowID, 77)
        expectNoDifference(begin?.zonePreview?.zoneIndices, [0])

        let fastCross = monitor.process(DragSample(phase: .changed, cursor: CGPoint(x: 1439, y: 400), timestampSeconds: 1.1, environment: snapshot))
        expectNoDifference(fastCross?.snapPreview, nil)

        let slowLeft1 = monitor.process(DragSample(phase: .changed, cursor: CGPoint(x: 10, y: 450), timestampSeconds: 2.0, environment: snapshot))
        let slowLeft2 = monitor.process(DragSample(phase: .changed, cursor: CGPoint(x: 1, y: 450), timestampSeconds: 3.0, environment: snapshot))
        _ = slowLeft1
        expectNoDifference(slowLeft2?.snapPreview?.action, .snapRegion(rect: WindowPlacement.leftHalf))
        expectNoDifference(monitor.latestSamples.take()?.cursor, CGPoint(x: 1, y: 450))
        expectNoDifference(monitor.latestSamples.take(), nil)
    }

    @Test
    func tapRouterEnforcesDisableCascadeBreakerRearmEscapeCancelAndSynthesizedFnFilter() throws {
        let double = TestEventTapState()
        let router = EventTapRouter(
            client: double.makeClient(),
            policy: EventTapPolicy(
                triggerModifier: .function,
                escapeCancelsTrigger: true,
                cascadeDisableLimit: 3,
                cascadeDisableWindow: .seconds(2),
            ),
        )
        try router.start()

        expectNoDifference(router.process(TapEventSample(kind: .flagsChanged, keyCode: 123, modifiers: [.function], timestamp: .milliseconds(10))), false)
        expectNoDifference(router.process(TapEventSample(kind: .flagsChanged, keyCode: 179, modifiers: [.function], timestamp: .milliseconds(20))), false)
        expectNoDifference(router.process(TapEventSample(kind: .keyDown, keyCode: 53, modifiers: [.function], timestamp: .milliseconds(30))), true)

        _ = router.process(TapEventSample(kind: .tapDisabledByTimeout, timestamp: .milliseconds(100)))
        expectNoDifference(double.reenabledCount.withLock { $0 }, 1)
        expectNoDifference(router.isCascadeTripped, false)

        _ = router.process(TapEventSample(kind: .tapDisabledByUserInput, timestamp: .milliseconds(200)))
        expectNoDifference(double.reenabledCount.withLock { $0 }, 2)

        _ = router.process(TapEventSample(kind: .tapDisabledByTimeout, timestamp: .milliseconds(300)))
        expectNoDifference(router.isCascadeTripped, true)
        expectNoDifference(double.reenabledCount.withLock { $0 }, 2)

        router.rearm()
        expectNoDifference(router.isCascadeTripped, false)
        expectNoDifference(double.reenabledCount.withLock { $0 }, 3)
    }

    @Test
    func dragMonitorSpansMultipleZonesAndComputesDropZonePreview() {
        let display = EdgeSnapState<DisplayID>.DisplayTarget(
            displayID: 1,
            bounds: CGRect(x: 0, y: 0, width: 1000, height: 800),
            usableBounds: CGRect(x: 0, y: 0, width: 1000, height: 800),
        )
        let zones = ZoneLayout(name: "Columns", kind: .columns(count: 2, spacing: 0), showSpacing: false, spacing: 0)
        let snapshot = DragEnvironmentSnapshot(
            displays: [display],
            zonesByDisplay: [1: zones],
            draggingWindowID: 99,
            activeWindowFrame: CGRect(x: 0, y: 0, width: 1000, height: 800),
        )

        let monitor = DragMonitor(
            snapshotProvider: { _ in snapshot },
            policy: DragMonitorPolicy(enableEdgeSnap: false, enableZoneSnap: true, enableMultiZoneSpanning: true),
        )
        let began = monitor.process(DragSample(phase: .began, cursor: CGPoint(x: 200, y: 400), timestampSeconds: 1.0, environment: snapshot, preferDropZones: true))
        expectNoDifference(began?.zonePreview?.zoneIndices, [0])
        expectNoDifference(began?.dropZone, .split(edge: .minX))

        let spanned = monitor.process(DragSample(phase: .changed, cursor: CGPoint(x: 800, y: 400), timestampSeconds: 1.1, environment: snapshot, preferDropZones: true))
        expectNoDifference(spanned?.zonePreview?.zoneIndices, [0, 1])
        expectNoDifference(spanned?.zonePreview?.frame, CGRect(x: 0, y: 0, width: 1000, height: 800))
        expectNoDifference(spanned?.dropZone, .split(edge: .maxX))
        expectNoDifference(monitor.currentDropZone(), .split(edge: .maxX))
    }
}
