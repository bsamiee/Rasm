internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import KeyLayout
internal import Synchronization
internal import Testing
internal import WindowLayout

@testable internal import WindowControl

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
        let primary = EdgeSnapState<UInt32>.DisplayTarget(
            displayID: 1,
            bounds: CGRect(x: 0, y: 0, width: 1440, height: 900),
            usableBounds: CGRect(x: 0, y: 24, width: 1440, height: 876),
        )
        let secondary = EdgeSnapState<UInt32>.DisplayTarget(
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

        let frame = CGRect(x: 100, y: 100, width: 500, height: 400)
        let reads = Mutex(0)
        let routedMonitor = DragMonitor(snapshotProvider: { _ in
            reads.withLock { $0 += 1 }
            return DragEnvironmentSnapshot(displays: [primary], draggingWindowID: 77, draggingWindowFrame: frame)
        })
        let router = EventTapRouter(
            client: TestEventTapState().makeClient(),
            policy: EventTapPolicy(triggerModifier: nil),
            dragMonitor: routedMonitor,
        )
        expectNoDifference(router.process(TapEventSample(kind: .leftMouseDown, location: CGPoint(x: 101, y: 101), timestamp: .seconds(4))), false)
        expectNoDifference(routedMonitor.latestSamples.peek(), nil)
        expectNoDifference(router.process(TapEventSample(kind: .leftMouseDragged, location: CGPoint(x: 110, y: 112), modifiers: [.shift], timestamp: .milliseconds(4100))), false)
        expectNoDifference(routedMonitor.latestSamples.peek()?.dragKind, .resize(edges: [.minX, .minY]))
        expectNoDifference(routedMonitor.latestSamples.peek()?.modifiers, [.shift])
        #expect(routedMonitor.isDragging)
        expectNoDifference(router.process(TapEventSample(kind: .leftMouseDragged, location: CGPoint(x: 130, y: 140), timestamp: .milliseconds(4200))), false)
        expectNoDifference(reads.withLock { $0 }, 1)
        routedMonitor.refreshEnvironment()
        expectNoDifference(reads.withLock { $0 }, 2)
        routedMonitor.setMissionControlActive(true)
        #expect(!routedMonitor.isDragging)
        expectNoDifference(router.process(TapEventSample(kind: .leftMouseDown, location: CGPoint(x: 101, y: 101), timestamp: .seconds(5))), false)
        expectNoDifference(reads.withLock { $0 }, 2)

        routedMonitor.setMissionControlActive(false)
        expectNoDifference(router.process(TapEventSample(kind: .leftMouseDown, location: CGPoint(x: 300, y: 300), modifiers: [.option], timestamp: .seconds(6))), true)
        expectNoDifference(router.process(TapEventSample(kind: .leftMouseDragged, location: CGPoint(x: 330, y: 340), modifiers: [.option], timestamp: .milliseconds(6100))), true)
        expectNoDifference(routedMonitor.latestSamples.peek()?.dragKind, .move)
        expectNoDifference(routedMonitor.latestSamples.peek()?.isModifierDrag, true)
        expectNoDifference(router.process(TapEventSample(kind: .leftMouseUp, location: CGPoint(x: 330, y: 340), timestamp: .milliseconds(6200))), true)
        #expect(!routedMonitor.isDragging)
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

        var state = TapRouterState()
        let fn = EventTapPolicy(triggerModifier: .function)
        let syntheticCodes = [Key.Special.f4, .f17, .f18, .f19, .f20].map(\.codes.key) + [0xA0, 0xB0, 0xB1, 0xB2]
        for code in syntheticCodes {
            let change = state.step(
                sample: TapEventSample(kind: .flagsChanged, modifierMask: [.function], keyCode: code),
                policy: fn,
                secureInputActive: false,
            )
            #expect(change.events.isEmpty)
            #expect(!state.isTriggered)
        }
        _ = state.step(
            sample: TapEventSample(kind: .flagsChanged, modifierMask: [.function], keyCode: Key.Special.globe.codes.key),
            policy: fn,
            secureInputActive: false,
        )
        #expect(state.isTriggered)
        #expect(
            state.step(
                sample: TapEventSample(kind: .flagsChanged, keyCode: Key.Special.f20.codes.key),
                policy: fn,
                secureInputActive: false,
            ).events.isEmpty
        )
        #expect(state.isTriggered)
        let keyDown = state.step(
            sample: TapEventSample(kind: .keyDown, modifierMask: [.function], keyCode: Key.Special.left.codes.key),
            policy: fn,
            secureInputActive: false,
        )
        expectNoDifference(keyDown.events.count, 1)
        let repeated = state.step(
            sample: TapEventSample(kind: .keyDown, modifierMask: [.function], keyCode: Key.Special.left.codes.key, isAutoRepeat: true),
            policy: fn,
            secureInputActive: false,
        )
        #expect(repeated.events.isEmpty)
        #expect(repeated.swallow)
        #expect(
            state.step(
                sample: TapEventSample(kind: .keyUp, keyCode: Key.Special.left.codes.key),
                policy: fn,
                secureInputActive: false,
            ).swallow
        )
    }

    @Test
    func dragMonitorSpansMultipleZonesAndComputesDropZonePreview() {
        let display = EdgeSnapState<UInt32>.DisplayTarget(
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
