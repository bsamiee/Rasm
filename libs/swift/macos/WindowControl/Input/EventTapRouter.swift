internal import Algorithms
internal import CasePaths
internal import Concurrency
public import CoreGraphics
internal import Errors
internal import Foundation
public import KeyLayout
internal import Synchronization
internal import WindowLayout
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum TapRouting: Sendable {
    case passThrough
    case reenable
    case swallow
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let dockControlSubtypes: Set<Int64> = [110, 123, 124, 129, 132, 134]
private let replayableKinds: [CGEventType?] = [.otherMouseDown, .otherMouseUp, .dockControl]
private let synthesizedFnKeyCodes: Set<CGKeyCode> = Set(
    [
        Key.Special.f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13, .f14, .f15, .f16, .f17, .f18, .f19, .f20, .home, .pageUp, .forwardDelete, .end, .pageDown, .left, .right, .down,
        .up
    ].map(\.codes.key) + [0xA0, 0xB0, 0xB1, 0xB2])

// --- [MODELS] --------------------------------------------------------------------------

public struct EventTapPolicy: Equatable, Sendable {
    // --- [SETTINGS]

    public static let `default` = Self()
    public static let maxDoubleTapInterval: Duration = .milliseconds(400)

    public var tapLocation = CGEventTapLocation.cgSessionEventTap
    public var triggerModifier: Modifier? = .function
    public var triggerButton: Int64? = 2
    public var doubleTapInterval: Duration = .milliseconds(250)
    public var triggerDelay: Duration = .zero
    public var triggerKeyTimeout: Duration?
    public var bypassTriggerKey = true
    public var dragThreshold = 6.0
    public var interceptKeyChordsWhileTriggered = true
    public var escapeCancelsTrigger = true
    public var trackPointerMovement = true
    public var cascadeDisableLimit = 5
    public var cascadeDisableWindow: Duration = .seconds(2)
    public var systemGestureHoldDuration: Duration = .milliseconds(40)
    public var drag: DragMonitorPolicy? = .default

    // --- [EVENTS]

    var eventMask: CGEventMask {
        let (usesModifier, usesButton, tracksDrags) = (triggerModifier != nil, triggerButton != nil, drag != nil)
        let groups: [(isEnabled: Bool, kinds: [CGEventType?])] = [
            (usesModifier || usesButton || tracksDrags && escapeCancelsTrigger, [.keyDown, .keyUp]), (usesModifier || usesButton || tracksDrags, [.leftMouseDown, .leftMouseDragged, .leftMouseUp]),
            (usesModifier || tracksDrags, [.flagsChanged]), (usesButton || tracksDrags, [.otherMouseDown, .otherMouseDragged, .otherMouseUp]), (trackPointerMovement, [.mouseMoved]),
            (systemGestureHoldDuration > .zero, [CGEventType.dockControl])
        ]
        return groups.filter(\.isEnabled).flatMap(\.kinds).compactMap(\.self).reduce(0) { mask, kind in mask | 1 << kind.rawValue }
    }
}

struct TapEventSample: Sendable {
    let kind: CGEventType
    var location = CGPoint.zero
    var delta = CGVector.zero
    var keyCode = Key.unmappedCode
    var isAutoRepeat = false
    var buttonNumber: Int64 = 0
    var flags: CGEventFlags = []
    var subtype: Int64 = 0
    var timestamp = Duration.zero
    var data: Data?

    var modifierMask: ModifierMask { ModifierMask(flags: flags) }

    func mouseTrigger(_ phase: InputTriggerPhase) -> InputEvent {
        .mouseTrigger(MouseTriggerEvent(buttonNumber: buttonNumber, phase: phase, location: location, delta: delta, modifiers: modifierMask.modifiers))
    }
}

extension TapEventSample {
    init(_ kind: CGEventType, _ event: CGEvent) {
        self.init(
            kind: kind, location: event.location, delta: CGVector(dx: event.getDoubleValueField(.mouseEventDeltaX), dy: event.getDoubleValueField(.mouseEventDeltaY)),
            keyCode: CGKeyCode(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)), isAutoRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
            buttonNumber: event.getIntegerValueField(.mouseEventButtonNumber), flags: event.flags, subtype: CGEventField.compoundSubtype.map(event.getIntegerValueField) ?? 0,
            timestamp: .nanoseconds(event.timestamp), data: replayableKinds.contains(kind) ? event.data.map { data in data as Data } : nil)
    }
}

struct TapRouterState: Sendable {
    // --- [STATE]

    @CasePathable fileprivate enum ModifierTrigger: Sendable {
        case released(lastAt: Duration?)
        case pending(Modifier, isDoubleTap: Bool, active: Set<Modifier>, until: Duration)
        case held(Modifier, until: Duration?)
        case blockedUntilRelease
    }

    private enum ButtonTrigger: Sendable {
        case pressed(origin: CGPoint, click: Data?)
        case dragging
    }

    let policy: EventTapPolicy
    private(set) var pointer = CGPoint.zero
    private(set) var dragMonitor = DragMonitor()
    private var modifier = ModifierTrigger.released(lastAt: nil)
    private var button: ButtonTrigger?
    private var held: [(data: Data, at: Duration)] = []
    private var appGesture: ClosedRange<Duration>?
    private var recentDisables: [Duration]? = []
    private var capturedKeys: Set<CGKeyCode> = []
    private var capturedButtons: Set<Int64> = []

    init(policy: EventTapPolicy) { self.policy = policy }

    var isCascadeTripped: Bool { recentDisables == nil }
    private var isTriggered: Bool { modifier.is(\.held) || button != nil }

    private var deadline: Duration? {
        let trigger: Duration? =
            switch modifier {
            case .pending(_, _, _, let deadline): deadline
            case .held(_, let deadline): deadline
            case .released, .blockedUntilRelease: nil
            }
        return [trigger, held.first.map { gesture in gesture.at + policy.systemGestureHoldDuration }].compactMap(\.self).min()
    }

    // --- [TRANSITIONS]

    mutating func rearm() { recentDisables = [] }

    mutating func recordAppGesture(at timestamp: Duration) {
        let hold = max(.zero, policy.systemGestureHoldDuration)
        let window = (timestamp - hold)...(timestamp + hold)
        (appGesture, held) = (window, held.filter { gesture in !window.contains(gesture.at) })
    }

    mutating func step(
        _ sample: TapEventSample, secureInputActive: Bool, modalLayerActive: Bool, in environment: (CGPoint) -> DragEnvironmentSnapshot
    ) -> (events: [InputEvent], routing: TapRouting, replay: [Data], wake: Duration?) {
        let (armed, trigger, dragPolicy) = (deadline, policy.triggerModifier, policy.drag)
        let isCaptured =
            switch sample.kind {
            case .keyDown: sample.isAutoRepeat && capturedKeys.contains(sample.keyCode)
            case .keyUp: capturedKeys.remove(sample.keyCode) != nil
            case .leftMouseDragged, .otherMouseDown, .otherMouseDragged: capturedButtons.contains(sample.buttonNumber)
            case .leftMouseUp, .otherMouseUp: capturedButtons.remove(sample.buttonNumber) != nil
            default: false
            }
        let unclaimed: TapRouting = isCaptured ? .swallow : .passThrough
        let isBlocked = secureInputActive || modalLayerActive || isCascadeTripped || sample.kind == .tapDisabledByTimeout || sample.kind == .tapDisabledByUserInput
        let isTriggerButton = sample.buttonNumber == policy.triggerButton && !(dragPolicy.map { drag in dragMonitor.capturesSpanButton(sample, policy: drag) } ?? false)
        let isEscape = policy.escapeCancelsTrigger && sample.kind == .keyDown && sample.keyCode == Key.Special.escape.codes.key
        pointer = sample.location
        let due = isBlocked ? [] : elapse(to: sample)
        let (events, routing, clicks): ([InputEvent], TapRouting, [Data]) =
            switch sample.kind {
            case .tapDisabledByTimeout, .tapDisabledByUserInput: (reset(at: sample.location), recordDisable(at: sample.timestamp), [])
            case _ where secureInputActive: (suspend(at: sample.location), .passThrough, [])
            case _ where isBlocked: (cancel(at: sample.location), unclaimed, [])
            case .flagsChanged where trigger != .function || !synthesizedFnKeyCodes.contains(sample.keyCode): (trigger.map { trackModifier($0, in: sample) } ?? [], unclaimed, [])
            case .mouseMoved where policy.trackPointerMovement: ([.pointerMoved(location: sample.location, timestamp: sample.timestamp)], unclaimed, [])
            case .leftMouseDown where isTriggered: ([sample.mouseTrigger(.began)], .swallow, [])
            case .otherMouseDown where isTriggerButton, .otherMouseDragged where isTriggerButton, .otherMouseUp where isTriggerButton: trackButton(sample, unclaimed: unclaimed)
            case .keyDown where policy.bypassTriggerKey && modifier.is(\.pending): (enter(.blockedUntilRelease), unclaimed, [])
            case .keyDown where isEscape && isTriggered: (cancel(at: sample.location), .swallow, [])
            case .keyDown where policy.interceptKeyChordsWhileTriggered && isTriggered:
                (sample.isAutoRepeat ? [] : [.keyChord(SystemShortcut(keyCode: sample.keyCode, modifierMask: sample.modifierMask))], .swallow, [])
            case _ where policy.systemGestureHoldDuration > .zero && sample.kind == CGEventType.dockControl && dockControlSubtypes.contains(sample.subtype): ([], hold(sample), [])
            default: ([], unclaimed, [])
            }
        capturedKeys.formUnion(sample.kind == .keyDown && routing == .swallow ? [sample.keyCode] : [])
        capturedButtons.formUnion((sample.kind == .leftMouseDown || sample.kind == .otherMouseDown) && routing == .swallow ? [sample.buttonNumber] : [])
        let dragged = drag(isBlocked || isTriggered || isEscape ? .cancel : .tap(sample), in: environment)
        let released = release(at: sample.timestamp)
        return (due + events + dragged.events, dragged.swallow ? .swallow : routing, clicks + released, deadline == armed ? nil : deadline)
    }

    mutating func drag(_ input: DragInput, in environment: (CGPoint) -> DragEnvironmentSnapshot) -> (events: [InputEvent], swallow: Bool) {
        let configured = policy.drag
        let advanced = configured.map { drag in dragMonitor.advance(input, policy: drag, in: environment) }
        return (advanced?.events.map(InputEvent.dragHover) ?? [], advanced?.swallow ?? false)
    }

    private mutating func enter(_ next: ModifierTrigger, emitting events: [InputEvent] = []) -> [InputEvent] {
        modifier = next
        return events
    }

    private mutating func elapse(to sample: TapEventSample) -> [InputEvent] {
        switch modifier {
        case .pending(let trigger, let isDoubleTap, let active, let deadline) where sample.timestamp >= deadline:
            enter(
                .held(trigger, until: policy.triggerKeyTimeout.flatMap { timeout in timeout > .zero ? deadline + timeout : nil }),
                emitting: [.modifierTrigger(ModifierTriggerEvent(modifier: trigger, phase: .began, isDoubleTap: isDoubleTap, cursorLocation: sample.location, activeModifiers: active))])
        case .held(_, let deadline?) where sample.timestamp >= deadline: cancel(at: sample.location)
        case .pending, .held, .released, .blockedUntilRelease: []
        }
    }

    private mutating func trackModifier(_ trigger: Modifier, in sample: TapEventSample) -> [InputEvent] {
        switch (modifier, sample.flags.contains(trigger.key.logicalFlag)) {
        case (.released(let last), true):
            enter(
                .pending(
                    trigger, isDoubleTap: last.map { last in sample.timestamp >= last && sample.timestamp - last <= min(policy.doubleTapInterval, EventTapPolicy.maxDoubleTapInterval) } ?? false,
                    active: sample.modifierMask.modifiers, until: sample.timestamp + policy.triggerDelay)) + elapse(to: sample)
        case (.held, false):
            enter(
                .released(lastAt: sample.timestamp),
                emitting: [.modifierTrigger(ModifierTriggerEvent(modifier: trigger, phase: .ended, cursorLocation: sample.location, activeModifiers: sample.modifierMask.modifiers))])
        case (.pending, false): enter(.released(lastAt: sample.timestamp))
        case (.blockedUntilRelease, false): enter(.released(lastAt: nil))
        case (.released, false), (.held, true), (.pending, true), (.blockedUntilRelease, true): []
        }
    }

    private mutating func trackButton(_ sample: TapEventSample, unclaimed: TapRouting) -> ([InputEvent], TapRouting, [Data]) {
        let (next, phase, routing, clicks): (ButtonTrigger?, InputTriggerPhase?, TapRouting, [Data]) =
            switch (button, sample.kind) {
            case (nil, .otherMouseDown): (.pressed(origin: sample.location, click: sample.data), .began, sample.data == nil ? unclaimed : .swallow, [])
            case (.pressed(let origin, _), .otherMouseDragged) where hypot(sample.location.x - origin.x, sample.location.y - origin.y) >= policy.dragThreshold: (.dragging, .changed, .swallow, [])
            case (.dragging, .otherMouseDragged): (.dragging, .changed, .swallow, [])
            case (.pressed(_, let click?), .otherMouseUp): (nil, .cancelled, .swallow, [click, sample.data].compactMap(\.self))
            case (.pressed(_, nil), .otherMouseUp): (nil, .cancelled, unclaimed, [])
            case (.dragging, .otherMouseUp): (nil, .ended, .swallow, [])
            default: (button, nil, unclaimed, [])
            }
        button = next
        return (phase.map { phase in [sample.mouseTrigger(phase)] } ?? [], routing, clicks)
    }

    private mutating func hold(_ sample: TapEventSample) -> TapRouting {
        held += (appGesture?.contains(sample.timestamp) == true ? nil : sample.data).map { data in [(data: data, at: sample.timestamp)] } ?? []
        return sample.data == nil ? .passThrough : .swallow
    }

    private mutating func release(at timestamp: Duration) -> [Data] {
        let (waiting, ready) = held.partitioned { gesture in gesture.at + policy.systemGestureHoldDuration <= timestamp }
        held = waiting
        return ready.map(\.data)
    }

    private mutating func cancel(at location: CGPoint) -> [InputEvent] {
        let (next, modifierEvent): (ModifierTrigger, InputEvent?) =
            switch modifier {
            case .held(let trigger, _): (.blockedUntilRelease, .modifierTrigger(ModifierTriggerEvent(modifier: trigger, phase: .cancelled, cursorLocation: location)))
            case .pending: (.blockedUntilRelease, nil)
            case .released, .blockedUntilRelease: (modifier, nil)
            }
        modifier = next
        let buttonEvent = button.take().flatMap { _ in policy.triggerButton }.map { number in InputEvent.mouseTrigger(MouseTriggerEvent(buttonNumber: number, phase: .cancelled, location: location)) }
        return [modifierEvent, buttonEvent].compactMap(\.self)
    }

    private mutating func reset(at location: CGPoint) -> [InputEvent] {
        (capturedKeys, capturedButtons) = ([], [])
        return cancel(at: location)
    }

    private mutating func suspend(at location: CGPoint) -> [InputEvent] {
        held = []
        return reset(at: location)
    }

    private mutating func recordDisable(at timestamp: Duration) -> TapRouting {
        let recent = recentDisables.map { times in times.filter { time in time >= timestamp - policy.cascadeDisableWindow } + [timestamp] }
        recentDisables = recent.flatMap { times in times.count < policy.cascadeDisableLimit ? times : nil }
        return isCascadeTripped ? .passThrough : .reenable
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

struct EventTapClient: Sendable {
    var start:
        @Sendable (CGEventTapLocation, CGEventMask, @escaping @Sendable (TapEventSample) -> Bool) throws(DomainError<DesktopInputReason>) -> (
            stop: @Sendable () -> Void, reenable: @Sendable () -> Void, replay: @Sendable (Data) -> Void
        )
    var isSecureInputActive: @Sendable () -> Bool = { false }

    static let live = Self(
        start: { location, mask, handler throws(DomainError<DesktopInputReason>) in
            let marker = Int64.random(in: .min ... .max)
            let tap = try DomainError<DesktopInputReason>.catching(as: DesktopInputReason.windowServer) { () throws(DomainError<WindowServerReason>) in
                try EventTap(location: location, eventsOfInterest: mask, thread: DedicatedRunLoopThread(name: "rasm.desktopinput.eventtap", qualityOfService: .userInteractive)) { kind, event in
                    event.getIntegerValueField(.eventSourceUserData) == marker || !handler(TapEventSample(kind, event)) ? event : nil
                }
            }
            return (
                stop: { tap.invalidate() }, reenable: { tap.isEnabled = true },
                replay: { data in
                    _ = (isSecureInputEnabled() ? nil : CGEvent(withDataAllocator: nil, data: data as CFData)).map { event in
                        event.setIntegerValueField(.eventSourceUserData, value: marker)
                        event.post(tap: location)
                    }
                }
            )
        }, isSecureInputActive: isSecureInputEnabled)
}

final class EventTapRouter: Sendable {
    // --- [PROPERTIES]

    private let client: EventTapClient
    private let broadcast: Broadcast<InputEvent>
    private let environment: @Sendable (CGPoint) -> DragEnvironmentSnapshot
    private let isModalLayerActive: @Sendable () -> Bool
    private let clock: any Clock<Duration>
    private let state: Mutex<(machine: TapRouterState, tap: (stop: @Sendable () -> Void, reenable: @Sendable () -> Void, replay: @Sendable (Data) -> Void)?, timer: Task<Void, any Error>?)>

    var isRunning: Bool { state.withLock { current in current.tap != nil } }
    var isCascadeTripped: Bool { state.withLock { current in current.machine.isCascadeTripped } }
    var isDragging: Bool { state.withLock { current in current.machine.dragMonitor.isDragging } }
    var dropZone: DropZone? { state.withLock { current in current.machine.dragMonitor.dropZone } }

    // --- [LIFECYCLE]

    init(
        broadcast: Broadcast<InputEvent>, policy: EventTapPolicy = .default, environment: @escaping @Sendable (CGPoint) -> DragEnvironmentSnapshot = { _ in DragEnvironmentSnapshot() },
        isModalLayerActive: @escaping @Sendable () -> Bool = { false }, clock: any Clock<Duration> = ContinuousClock(), client: EventTapClient = .live
    ) {
        self.client = client
        self.broadcast = broadcast
        self.environment = environment
        self.isModalLayerActive = isModalLayerActive
        self.clock = clock
        state = Mutex((TapRouterState(policy: policy), nil, nil))
    }

    deinit { stop() }

    func start() throws(DomainError<DesktopInputReason>) {
        let handler: @Sendable (TapEventSample) -> Bool = { [weak self] sample in self?.route(sample) == .swallow }
        try state.withLock { current throws(DomainError<DesktopInputReason>) in
            current.tap =
                switch current.tap {
                case let tap?: tap
                case nil: try client.start(current.machine.policy.tapLocation, current.machine.policy.eventMask, handler)
                }
        }
    }

    func stop() {
        let (former, cancelled) = state.withLock { current in
            let cancelled = current.machine.drag(.cancel, in: environment).events
            return (exchange(&current, with: (TapRouterState(policy: current.machine.policy), nil, nil)), cancelled)
        }
        former.timer?.cancel()
        former.tap?.stop()
        cancelled.forEach(broadcast.yield)
    }

    func rearm() {
        let reenable = state.withLock { current in
            current.machine.rearm()
            return current.tap?.reenable
        }
        reenable?()
    }

    func recordAppGesture(at timestamp: Duration) { state.withLock { current in current.machine.recordAppGesture(at: timestamp) } }

    // --- [ROUTING]

    func drag(_ input: DragInput) { state.withLock { current in current.machine.drag(input, in: environment).events }.forEach(broadcast.yield) }

    @discardableResult func route(_ sample: TapEventSample) -> TapRouting {
        let (secureInputActive, modalLayerActive) = (client.isSecureInputActive(), isModalLayerActive())
        let (step, reenable, replay) = state.withLock { current in
            let step = current.machine.step(sample, secureInputActive: secureInputActive, modalLayerActive: modalLayerActive, in: environment)
            _ = step.wake.map { deadline in
                exchange(
                    &current.timer,
                    with: Task { [weak self, clock] in
                        try await clock.sleep(for: deadline - sample.timestamp)
                        self?.tick(at: deadline)
                    })?.cancel()
            }
            return (step, step.routing == .reenable ? current.tap?.reenable : nil, current.tap?.replay)
        }
        reenable?()
        step.replay.forEach { click in replay?(click) }
        step.events.forEach(broadcast.yield)
        return step.routing
    }

    private func tick(at timestamp: Duration) { route(state.withLock { current in TapEventSample(kind: .null, location: current.machine.pointer, timestamp: timestamp) }) }
}
