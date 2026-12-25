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
internal import TestSupport
internal import Testing

@testable internal import WindowControl
@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private final class TestEventTapState: Sendable {
    let secureInput = Mutex(false)
    let stoppedCount = Mutex(0)
    let reenabledCount = Mutex(0)
    let reenables = AsyncStream<Int>.makeStream()
    let environment = Mutex(DragEnvironmentSnapshot())
    let reads = Mutex(0)
    let wakes: Deferred<Void, Never>
    private let clock: HeldClock
    private let origin: ContinuousClock.Instant
    private let tap = Mutex<(@Sendable (CGEventType, CGEvent) -> Bool)?>(nil)

    init() {
        let wakes = Deferred<Void, Never>()
        let clock = HeldClock { _ in try await wakes.value(cancelled: CancellationError()) }
        (self.wakes, self.clock, origin) = (wakes, clock, clock.now)
    }

    private var uptime: Duration { origin.duration(to: clock.now) }

    func makeRouter(_ policy: EventTapPolicy, broadcast: Broadcast<InputEvent> = Broadcast()) -> EventTapRouter {
        EventTapRouter(
            broadcast: broadcast, policy: policy,
            environment: { [self] _ in
                reads.withLock { count in count += 1 }
                return environment.withLock { snapshot in snapshot }
            }, clock: clock,
            client: EventTapClient(
                start: { [self] _, _, handler in
                    tap.withLock { installed in installed = handler }
                    return (
                        stop: { @Sendable [self] in stoppedCount.withLock { count in count += 1 } },
                        reenable: { @Sendable [self] in
                            reenables.continuation.yield(
                                reenabledCount.withLock { count in
                                    count += 1
                                    return count
                                })
                        }, replay: { _ in }
                    )
                }, isSecureInputActive: { [self] in secureInput.withLock { value in value } }, uptime: { [self] in uptime }))
    }

    @discardableResult func deliver(_ event: CGEvent, as kind: CGEventType? = nil) -> Bool {
        clock.advance(by: .milliseconds(1))
        event.timestamp = CGEventTimestamp(uptime / .nanoseconds(1))
        return tap.withLock { installed in installed }?(kind ?? event.type, event) == true
    }
}

private func keyboard(_ kind: CGEventType, code: CGKeyCode = Key.unmappedCode, flags: CGEventFlags = [], at location: CGPoint = .zero) throws -> CGEvent {
    let source = try #require(CGEventSource(stateID: .privateState))
    let event = try #require(CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: kind != .keyUp))
    event.type = kind
    event.flags = flags
    event.location = location
    return event
}

private func mouse(_ kind: CGEventType, at location: CGPoint, button: CGMouseButton = .left, flags: CGEventFlags = []) throws -> CGEvent {
    let source = try #require(CGEventSource(stateID: .privateState))
    let event = try #require(CGEvent(mouseEventSource: source, mouseType: kind, mouseCursorPosition: location, mouseButton: button))
    event.flags = flags
    return event
}

// --- [TESTS] ---------------------------------------------------------------------------

struct EventTapAndDragTests {
    private func sample(_ kind: CGEventType, button: CGMouseButton, at point: CGPoint = .zero) throws -> TapEventSample {
        try TapEventSample(kind, mouse(kind, at: point, button: button), trigger: MouseButton(button), deliveredAt: .zero)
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

        let held = try [
            double.deliver(keyboard(.flagsChanged, flags: fn, at: anchor)), double.deliver(keyboard(.keyDown, code: 123, flags: fn)), double.deliver(keyboard(.flagsChanged, at: anchor)),
            double.deliver(keyboard(.flagsChanged, flags: fn, at: anchor))
        ]
        double.secureInput.withLock { secure in secure = true }
        let secured = try double.deliver(keyboard(.keyDown, code: 0))
        double.secureInput.withLock { secure in secure = false }
        let origin = CGPoint(x: 500, y: 500)
        let end = CGPoint(x: 515, y: 500)
        let clicked = try [
            double.deliver(mouse(.otherMouseDown, at: origin, button: .center)), double.deliver(mouse(.otherMouseDragged, at: end, button: .center)),
            double.deliver(mouse(.otherMouseUp, at: end, button: .center))
        ]
        expectNoDifference(held + [secured] + clicked, [false, true, false, false, false, true, true, true])

        let delivered = await Array(stream.prefix(8))
        expectNoDifference(
            delivered,
            [
                .modifierTrigger(ModifierTriggerEvent(modifier: .function, phase: .began, cursorLocation: anchor, activeModifiers: [.function])),
                .keyChord(SystemShortcut(keyCode: 123, modifiers: [.function])), .modifierTrigger(ModifierTriggerEvent(modifier: .function, phase: .ended, cursorLocation: anchor)),
                .modifierTrigger(ModifierTriggerEvent(modifier: .function, phase: .began, isDoubleTap: true, cursorLocation: anchor, activeModifiers: [.function])),
                .modifierTrigger(ModifierTriggerEvent(modifier: .function, phase: .cancelled, cursorLocation: anchor)), .mouseTrigger(MouseTriggerEvent(phase: .began, location: origin)),
                .mouseTrigger(MouseTriggerEvent(phase: .changed, location: end)), .mouseTrigger(MouseTriggerEvent(phase: .ended, location: end))
            ])
        router.stop()
        expectNoDifference(double.stoppedCount.withLock { count in count }, 1)
    }

    @Test(.timeLimit(.minutes(1))) func dragFollowsTapSamplesRefreshesEnvironmentAndCancelsUnderMissionControl() async throws {
        let double = TestEventTapState()
        double.environment.withLock { snapshot in
            snapshot = DragEnvironmentSnapshot(
                displays: [Display(configuration: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900)), usableBounds: CGRect(x: 0, y: 24, width: 1440, height: 876))],
                windows: [WindowRecord(id: 77, ownerPID: 1, bounds: CGRect(x: 100, y: 100, width: 500, height: 400))])
        }
        let events = Broadcast<InputEvent>()
        let router = double.makeRouter(EventTapPolicy(triggerModifier: nil), broadcast: events)
        try router.start()
        double.reads.withLock { count in count = 0 }
        let stream = events.stream()

        expectNoDifference(try double.deliver(mouse(.leftMouseDown, at: CGPoint(x: 101, y: 101))), false)
        try double.deliver(mouse(.leftMouseDragged, at: CGPoint(x: 110, y: 112), flags: .maskShift))
        try double.deliver(mouse(.leftMouseDragged, at: CGPoint(x: 130, y: 140)))
        router.drag(.refresh)
        double.environment.withLock { snapshot in snapshot.missionControlActive = true }
        router.drag(.refresh)
        try double.deliver(mouse(.leftMouseDown, at: CGPoint(x: 101, y: 101)))
        double.environment.withLock { snapshot in snapshot.missionControlActive = false }

        let option = CGEventFlags.maskAlternate
        let optionDrag = try [
            double.deliver(mouse(.leftMouseDown, at: CGPoint(x: 300, y: 300), flags: option)), double.deliver(mouse(.leftMouseDragged, at: CGPoint(x: 330, y: 340), flags: option)),
            double.deliver(mouse(.leftMouseUp, at: CGPoint(x: 330, y: 340)))
        ]
        expectNoDifference(optionDrag, [true, true, true])

        let hovers = await Array(stream.prefix(8)).compactMap { event in event[case: \.dragHover] }
        expectNoDifference(hovers.map(\.phase), [.began, .changed, .changed, .changed, .cancelled, .began, .changed, .ended])
        expectNoDifference(hovers.map(\.dragKind), Array(repeating: .resize(edges: [.left, .up]), count: 5) + Array(repeating: .move, count: 3))
        expectNoDifference(hovers.map(\.isModifierDrag), Array(repeating: false, count: 5) + Array(repeating: true, count: 3))
        expectNoDifference(hovers.map(\.modifiers), [[], [.shift], [], [], [], [.option], [.option], []])
        expectNoDifference(double.reads.withLock { count in count }, 5)
    }

    @Test(.timeLimit(.minutes(1))) func tapRouterEnforcesDisableCascadeBreakerRearmEscapeCancelAndSynthesizedFnFilter() async throws {
        let double = TestEventTapState()
        let router = double.makeRouter(EventTapPolicy(cascadeDisableLimit: 3, cascadeDisableWindow: .milliseconds(250), drag: nil))
        try router.start()

        let routed = try [
            double.deliver(keyboard(.flagsChanged, code: 123, flags: .maskSecondaryFn)), double.deliver(keyboard(.flagsChanged, code: 179, flags: .maskSecondaryFn)),
            double.deliver(keyboard(.keyDown, code: 53, flags: .maskSecondaryFn))
        ]
        expectNoDifference(routed, [false, false, true])

        let source = try #require(CGEventSource(stateID: .privateState))
        let notice = try #require(CGEvent(source: source))
        double.deliver(notice, as: .tapDisabledByTimeout)
        double.deliver(notice, as: .tapDisabledByUserInput)
        expectNoDifference(double.reenabledCount.withLock { count in count }, 2)
        #expect(router.admitsHeldInput)
        double.deliver(notice, as: .tapDisabledByTimeout)
        #expect(!router.admitsHeldInput)
        expectNoDifference(double.reenabledCount.withLock { count in count }, 2)
        double.wakes.resolve()
        _ = await double.reenables.stream.first { count in count == 3 }
        #expect(router.admitsHeldInput)

        var state = TapRouterState(policy: EventTapPolicy(drag: nil))
        let step = { (sample: TapEventSample) in state.step(sample, secureInputActive: false, modalLayerActive: false) { _ in DragEnvironmentSnapshot() } }
        let synthetic = [Key.Special.f4, .f17, .f18, .f19, .f20, .missionControl, .spotlight, .dictation, .doNotDisturb].map(\.codes.key).map { code in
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

    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func dragSpansMultipleZonesAndComputesDropZonePreview(stacks: Bool) async throws {
        let double = TestEventTapState()
        let display = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800)))
        double.environment.withLock { snapshot in
            snapshot = DragEnvironmentSnapshot(
                displays: [display], zonesByDisplay: [1: ZoneLayout(name: "Columns", kind: .columns(count: 2), showSpacing: false, spacing: 0)],
                windows: [WindowRecord(id: 99, ownerPID: 1, bounds: CGRect(x: 150, y: 350, width: 200, height: 200)), WindowRecord(id: 50, ownerPID: 2, bounds: display.bounds)], dropZones: .alongside)
        }
        let events = Broadcast<InputEvent>()
        let policy = DragMonitorPolicy(snapMode: .zones, enableMultiZoneSpanning: true, stackAtCenter: stacks, centerHalfFraction: stacks ? 0.35 : DropZone.centerHalfFraction)
        let router = double.makeRouter(EventTapPolicy(triggerModifier: nil, drag: policy), broadcast: events)
        try router.start()
        let stream = events.stream()

        try double.deliver(mouse(.leftMouseDown, at: CGPoint(x: 200, y: 360)))
        try double.deliver(mouse(.leftMouseDragged, at: CGPoint(x: 200, y: 400)))
        try double.deliver(mouse(.leftMouseDragged, at: CGPoint(x: 800, y: 400)))

        let hovers = await Array(stream.prefix(3)).compactMap { event in event[case: \.dragHover] }
        expectNoDifference(hovers.map { hover in hover.zonePreview?.zoneIndices }, [[0], [0], [0, 1]])
        expectNoDifference(hovers.last?.zonePreview?.frame, display.bounds)
        expectNoDifference(hovers.map(\.dropTarget?.zone), stacks ? [.centerStack, .centerStack, .centerStack] : [.split(edge: .left), .split(edge: .left), .split(edge: .right)])
    }
}
