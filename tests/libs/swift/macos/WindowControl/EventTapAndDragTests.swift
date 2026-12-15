internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Keyboard
internal import Pointer
internal import Synchronization
internal import Tagged
internal import Testing

@testable internal import WindowControl
@testable internal import WindowServer

// --- [DOUBLES] -------------------------------------------------------------------------

private final class TestEventTapState: Sendable {
    let secureInput = Mutex(false)
    let stoppedCount = Mutex(0)
    let reenabledCount = Mutex(0)
    let environment = Mutex(DragEnvironmentSnapshot())
    let reads = Mutex(0)

    func makeRouter(_ policy: EventTapPolicy, broadcast: Broadcast<InputEvent> = Broadcast()) -> EventTapRouter {
        EventTapRouter(
            broadcast: broadcast, policy: policy,
            environment: { [self] _ in
                reads.withLock { count in count += 1 }
                return environment.withLock { snapshot in snapshot }
            },
            client: EventTapClient(
                start: { [self] _, _, _ in
                    (stop: { @Sendable [self] in stoppedCount.withLock { count in count += 1 } }, reenable: { @Sendable [self] in reenabledCount.withLock { count in count += 1 } }, replay: { _ in })
                }, isSecureInputActive: { [self] in secureInput.withLock { value in value } }))
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct EventTapAndDragTests {
    private func sample(_ kind: CGEventType, button: CGMouseButton, at point: CGPoint = .zero) throws -> TapEventSample {
        let event = try #require(CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: point, mouseButton: button))
        return TapEventSample(event.type, event, trigger: MouseButton(button))
    }

    @Test func configuredRightButtonTracksDragsReplaysClicksAndRejectsUnknownButtons() throws {
        let unsupported = try JSONEncoder().encode(CGMouseButton.RawValue.bitWidth)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(MouseButton.self, from: unsupported) }
        let policy = EventTapPolicy(triggerModifier: nil, triggerButton: .right, drag: nil)
        let mask = policy.eventMask(keeping: [])
        let includesRightButton = [CGEventType.rightMouseDown, .rightMouseDragged, .rightMouseUp].allSatisfy { mask & (1 << $0.rawValue) != 0 }
        #expect(includesRightButton)
        var state = TapRouterState(policy: policy)
        func step(_ sample: TapEventSample) -> (events: [InputEvent], routing: TapRouting, replay: [Data]) {
            state.step(sample, secureInputActive: false, modalLayerActive: false) { _ in DragEnvironmentSnapshot() }
        }
        let down = try sample(.rightMouseDown, button: .right)
        let up = try sample(.rightMouseUp, button: .right)
        expectNoDifference(step(down).routing, .swallow)
        let clicks = try step(up).replay.map { packet in try #require(CGEvent(withDataAllocator: nil, data: packet as CFData)) }
        expectNoDifference(clicks.map(\.type), [.rightMouseDown, .rightMouseUp])
        let drag = try sample(.rightMouseDragged, button: .right, at: CGPoint(x: 20, y: 0))
        let moved = [step(down), step(drag), step(up)]
        expectNoDifference(moved.flatMap(\.events).compactMap { $0[case: \.mouseTrigger]?.phase }, [.began, .changed, .ended])
        #expect(moved.flatMap(\.replay).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func tracksModifierHoldDoubleTapMiddleClickAndKeyChordSwallowing() async throws {
        let double = TestEventTapState()
        let events = Broadcast<InputEvent>()
        let router = double.makeRouter(EventTapPolicy(dragThreshold: 5, drag: nil), broadcast: events)
        try router.start()
        #expect(router.isRunning)
        let stream = events.stream()
        let (anchor, fn) = (CGPoint(x: 100, y: 100), CGEventFlags.maskSecondaryFn)

        let held = [
            router.route(TapEventSample(kind: .flagsChanged, location: anchor, flags: fn, timestamp: .milliseconds(100))),
            router.route(TapEventSample(kind: .keyDown, keyCode: 123, flags: fn, timestamp: .milliseconds(120))),
            router.route(TapEventSample(kind: .flagsChanged, location: anchor, timestamp: .milliseconds(200))),
            router.route(TapEventSample(kind: .flagsChanged, location: anchor, flags: fn, timestamp: .milliseconds(320)))
        ]
        double.secureInput.withLock { secure in secure = true }
        let secured = router.route(TapEventSample(kind: .keyDown, keyCode: 0, timestamp: .milliseconds(350)))
        double.secureInput.withLock { secure in secure = false }
        let origin = CGPoint(x: 500, y: 500)
        let end = CGPoint(x: 515, y: 500)
        let click = try [sample(.otherMouseDown, button: .center, at: origin), sample(.otherMouseDragged, button: .center, at: end), sample(.otherMouseUp, button: .center, at: end)]
        let clicked = click.map { router.route($0) }
        expectNoDifference(held + [secured] + clicked, [.passThrough, .swallow, .passThrough, .passThrough, .passThrough, .swallow, .swallow, .swallow])

        let delivered = await Array(stream.prefix(8))
        expectNoDifference(
            delivered,
            [
                .modifierTrigger(ModifierTriggerEvent(modifier: .function, phase: .began, cursorLocation: anchor, activeModifiers: [.function])),
                .keyChord(SystemShortcut(keyCode: 123, modifierMask: .function)), .modifierTrigger(ModifierTriggerEvent(modifier: .function, phase: .ended, cursorLocation: anchor)),
                .modifierTrigger(ModifierTriggerEvent(modifier: .function, phase: .began, isDoubleTap: true, cursorLocation: anchor, activeModifiers: [.function])),
                .modifierTrigger(ModifierTriggerEvent(modifier: .function, phase: .cancelled)), .mouseTrigger(MouseTriggerEvent(phase: .began, location: origin)),
                .mouseTrigger(MouseTriggerEvent(phase: .changed, location: end)), .mouseTrigger(MouseTriggerEvent(phase: .ended, location: end))
            ])
        router.stop()
        expectNoDifference(double.stoppedCount.withLock { count in count }, 1)
    }

    @Test(.timeLimit(.minutes(1))) func dragFollowsTapSamplesRefreshesEnvironmentAndCancelsUnderMissionControl() async {
        let double = TestEventTapState()
        double.environment.withLock { snapshot in
            snapshot = DragEnvironmentSnapshot(
                displays: [DisplayFrame(id: 1, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900), usableBounds: CGRect(x: 0, y: 24, width: 1440, height: 876))],
                windows: [WindowRecord(id: 77, ownerPID: 1, bounds: CGRect(x: 100, y: 100, width: 500, height: 400))])
        }
        let events = Broadcast<InputEvent>()
        let router = double.makeRouter(EventTapPolicy(triggerModifier: nil), broadcast: events)
        let stream = events.stream()

        expectNoDifference(router.route(TapEventSample(kind: .leftMouseDown, location: CGPoint(x: 101, y: 101), timestamp: .seconds(4))), .passThrough)
        router.route(TapEventSample(kind: .leftMouseDragged, location: CGPoint(x: 110, y: 112), flags: .maskShift, timestamp: .milliseconds(4_100)))
        router.route(TapEventSample(kind: .leftMouseDragged, location: CGPoint(x: 130, y: 140), timestamp: .milliseconds(4_200)))
        #expect(router.isDragging)
        router.drag(.refresh)
        double.environment.withLock { snapshot in snapshot.missionControlActive = true }
        router.drag(.refresh)
        #expect(!router.isDragging)
        router.route(TapEventSample(kind: .leftMouseDown, location: CGPoint(x: 101, y: 101), timestamp: .seconds(5)))
        double.environment.withLock { snapshot in snapshot.missionControlActive = false }

        let option = CGEventFlags.maskAlternate
        expectNoDifference(
            [
                router.route(TapEventSample(kind: .leftMouseDown, location: CGPoint(x: 300, y: 300), flags: option, timestamp: .seconds(6))),
                router.route(TapEventSample(kind: .leftMouseDragged, location: CGPoint(x: 330, y: 340), flags: option, timestamp: .milliseconds(6_100))),
                router.route(TapEventSample(kind: .leftMouseUp, location: CGPoint(x: 330, y: 340), timestamp: .milliseconds(6_200)))
            ], [.swallow, .swallow, .swallow])
        #expect(!router.isDragging)

        let hovers = await Array(stream.prefix(8)).compactMap { event in event[case: \.dragHover] }
        expectNoDifference(hovers.map(\.phase), [.began, .changed, .changed, .changed, .cancelled, .began, .changed, .ended])
        expectNoDifference(hovers.map(\.dragKind), Array(repeating: .resize(edges: [.left, .up]), count: 5) + Array(repeating: .move, count: 3))
        expectNoDifference(hovers.map(\.isModifierDrag), Array(repeating: false, count: 5) + Array(repeating: true, count: 3))
        expectNoDifference(hovers.map(\.modifiers), [[], [.shift], [], [], [], [.option], [.option], []])
        expectNoDifference(double.reads.withLock { count in count }, 5)
    }

    @Test func tapRouterEnforcesDisableCascadeBreakerRearmEscapeCancelAndSynthesizedFnFilter() throws {
        let double = TestEventTapState()
        let router = double.makeRouter(EventTapPolicy(cascadeDisableLimit: 3, cascadeDisableWindow: .seconds(2), drag: nil))
        try router.start()

        expectNoDifference(router.route(TapEventSample(kind: .flagsChanged, keyCode: 123, flags: .maskSecondaryFn, timestamp: .milliseconds(10))), .passThrough)
        expectNoDifference(router.route(TapEventSample(kind: .flagsChanged, keyCode: 179, flags: .maskSecondaryFn, timestamp: .milliseconds(20))), .passThrough)
        expectNoDifference(router.route(TapEventSample(kind: .keyDown, keyCode: 53, flags: .maskSecondaryFn, timestamp: .milliseconds(30))), .swallow)

        router.route(TapEventSample(kind: .tapDisabledByTimeout, timestamp: .milliseconds(100)))
        router.route(TapEventSample(kind: .tapDisabledByUserInput, timestamp: .milliseconds(200)))
        expectNoDifference(double.reenabledCount.withLock { count in count }, 2)
        #expect(!router.isCascadeTripped)
        router.route(TapEventSample(kind: .tapDisabledByTimeout, timestamp: .milliseconds(300)))
        #expect(router.isCascadeTripped)
        expectNoDifference(double.reenabledCount.withLock { count in count }, 2)
        router.rearm()
        #expect(!router.isCascadeTripped)
        expectNoDifference(double.reenabledCount.withLock { count in count }, 3)

        var state = TapRouterState(policy: EventTapPolicy(drag: nil))
        let step = { (sample: TapEventSample) in state.step(sample, secureInputActive: false, modalLayerActive: false) { _ in DragEnvironmentSnapshot() } }
        let synthetic = ([Key.Special.f4, .f17, .f18, .f19, .f20].map(\.codes.key) + [0xA0, 0xB0, 0xB1, 0xB2]).map { code in
            step(TapEventSample(kind: .flagsChanged, keyCode: code, flags: .maskSecondaryFn))
        }
        let ignored = synthetic.allSatisfy(\.events.isEmpty)
        #expect(ignored)
        expectNoDifference(step(TapEventSample(kind: .flagsChanged, keyCode: Key.Special.globe.codes.key, flags: .maskSecondaryFn)).events.count, 1)
        #expect(step(TapEventSample(kind: .flagsChanged, keyCode: Key.Special.f20.codes.key)).events.isEmpty)
        expectNoDifference(step(TapEventSample(kind: .keyDown, keyCode: Key.Special.left.codes.key, flags: .maskSecondaryFn)).events.count, 1)
        let repeated = step(TapEventSample(kind: .keyDown, keyCode: Key.Special.left.codes.key, isAutoRepeat: true, flags: .maskSecondaryFn))
        #expect(repeated.events.isEmpty)
        expectNoDifference([repeated.routing, step(TapEventSample(kind: .keyUp, keyCode: Key.Special.left.codes.key)).routing], [.swallow, .swallow])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func dragSpansMultipleZonesAndComputesDropZonePreview(stacks: Bool) async {
        let double = TestEventTapState()
        let display = DisplayFrame(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800))
        double.environment.withLock { snapshot in
            snapshot = DragEnvironmentSnapshot(
                displays: [display], zonesByDisplay: [1: ZoneLayout(name: "Columns", kind: .columns(count: 2), showSpacing: false, spacing: 0)],
                windows: [WindowRecord(id: 99, ownerPID: 1, bounds: CGRect(x: 150, y: 350, width: 200, height: 200)), WindowRecord(id: 50, ownerPID: 2, bounds: display.bounds)], dropZones: .alongside)
        }
        let events = Broadcast<InputEvent>()
        let policy = DragMonitorPolicy(snapMode: .zones, enableMultiZoneSpanning: true, stackAtCenter: stacks, centerHalfFraction: stacks ? 0.35 : DropZone.centerHalfFraction)
        let router = double.makeRouter(EventTapPolicy(triggerModifier: nil, drag: policy), broadcast: events)
        let stream = events.stream()

        router.route(TapEventSample(kind: .leftMouseDown, location: CGPoint(x: 200, y: 360), timestamp: .seconds(1)))
        router.route(TapEventSample(kind: .leftMouseDragged, location: CGPoint(x: 200, y: 400), timestamp: .milliseconds(1_050)))
        router.route(TapEventSample(kind: .leftMouseDragged, location: CGPoint(x: 800, y: 400), timestamp: .milliseconds(1_100)))

        let hovers = await Array(stream.prefix(3)).compactMap { event in event[case: \.dragHover] }
        expectNoDifference(hovers.map { hover in hover.zonePreview?.zoneIndices }, [[0], [0], [0, 1]])
        expectNoDifference(hovers.last?.zonePreview?.frame, display.bounds)
        expectNoDifference(hovers.map(\.dropZone), stacks ? [.centerStack, .centerStack, .centerStack] : [.split(edge: .left), .split(edge: .left), .split(edge: .right)])
        expectNoDifference(router.dropZone, stacks ? .centerStack : .split(edge: .right))
    }
}
