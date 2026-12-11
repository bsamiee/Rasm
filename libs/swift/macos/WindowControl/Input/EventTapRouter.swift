public import Errors
internal import Concurrency
public import CoreGraphics
internal import Foundation
public import KeyLayout
internal import Synchronization
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public enum TapEventKind: Equatable, Hashable, Sendable {
    case flagsChanged
    case keyDown
    case keyUp
    case mouseMoved
    case leftMouseDown
    case leftMouseDragged
    case leftMouseUp
    case otherMouseDown
    case otherMouseDragged
    case otherMouseUp
    case systemGesture(rawType: UInt32, subtype: Int64)
    case tapDisabledByTimeout
    case tapDisabledByUserInput
}

public struct TapEventSample: Equatable, Hashable, Sendable {
    public let kind: TapEventKind
    public let location: CGPoint
    public let delta: CGVector
    public let keyCode: CGKeyCode?
    public let isAutoRepeat: Bool
    public let buttonNumber: Int64
    public let modifierMask: ModifierMask
    public let sidedModifierMask: SidedModifierMask
    public let timestamp: Duration

    public var modifiers: Set<Modifier> { modifierMask.modifiers }

    public init(
        kind: TapEventKind,
        location: CGPoint = .zero,
        delta: CGVector = .zero,
        keyCode: CGKeyCode? = nil,
        isAutoRepeat: Bool = false,
        buttonNumber: Int64 = 0,
        modifiers: Set<Modifier> = [],
        timestamp: Duration = .zero,
    ) {
        self.init(
            kind: kind,
            modifierMask: ModifierMask(modifiers: modifiers),
            location: location,
            delta: delta,
            keyCode: keyCode,
            isAutoRepeat: isAutoRepeat,
            buttonNumber: buttonNumber,
            timestamp: timestamp,
        )
    }

    public init(
        kind: TapEventKind,
        modifierMask: ModifierMask,
        location: CGPoint = .zero,
        delta: CGVector = .zero,
        keyCode: CGKeyCode? = nil,
        isAutoRepeat: Bool = false,
        buttonNumber: Int64 = 0,
        sidedModifierMask: SidedModifierMask = [],
        timestamp: Duration = .zero,
    ) {
        self.kind = kind
        self.location = location
        self.delta = delta
        self.keyCode = keyCode
        self.isAutoRepeat = isAutoRepeat
        self.buttonNumber = buttonNumber
        self.modifierMask = modifierMask
        self.sidedModifierMask = sidedModifierMask
        self.timestamp = timestamp
    }
}

public enum TapCascadeAction: Equatable, Hashable, Sendable {
    case reenableTap
    case cascadeBreakerTripped
}

public struct SystemGestureFilterPolicy: Equatable, Sendable {
    public let holdDuration: Duration

    public static let `default` = Self()
    public var isEnabled: Bool { holdDuration > .zero }

    public init(holdDuration: Duration = .milliseconds(40)) {
        self.holdDuration = max(.zero, holdDuration)
    }
}

public struct EventTapPolicy: Equatable, Sendable {
    public let tapLocation: CGEventTapLocation
    public let triggerModifier: Modifier?
    public let middleClickButtonNumber: Int64
    public let enableMiddleClickTrigger: Bool
    public let doubleTapInterval: Duration
    public let triggerDelay: Duration
    public let triggerKeyTimeout: Duration?
    public let bypassTriggerKey: Bool
    public let dragThreshold: Double
    public let interceptKeyChordsWhileTriggered: Bool
    public let escapeCancelsTrigger: Bool
    public let trackPointerMovement: Bool
    public let cascadeDisableLimit: Int
    public let cascadeDisableWindow: Duration
    public let systemGestures: SystemGestureFilterPolicy

    public static let `default` = Self()
    public static let maxDoubleTapInterval: Duration = .milliseconds(400)

    public init(
        tapLocation: CGEventTapLocation = .cgSessionEventTap,
        triggerModifier: Modifier? = .function,
        middleClickButtonNumber: Int64 = 2,
        enableMiddleClickTrigger: Bool = true,
        doubleTapInterval: Duration = .milliseconds(250),
        triggerDelay: Duration = .zero,
        triggerKeyTimeout: Duration? = nil,
        bypassTriggerKey: Bool = true,
        dragThreshold: Double = 6.0,
        interceptKeyChordsWhileTriggered: Bool = true,
        escapeCancelsTrigger: Bool = true,
        trackPointerMovement: Bool = true,
        cascadeDisableLimit: Int = 5,
        cascadeDisableWindow: Duration = .seconds(2),
        systemGestures: SystemGestureFilterPolicy = .default,
    ) {
        self.tapLocation = tapLocation
        self.triggerModifier = triggerModifier
        self.middleClickButtonNumber = middleClickButtonNumber
        self.enableMiddleClickTrigger = enableMiddleClickTrigger
        self.doubleTapInterval = min(max(.zero, doubleTapInterval), Self.maxDoubleTapInterval)
        self.triggerDelay = max(.zero, triggerDelay)
        self.triggerKeyTimeout = triggerKeyTimeout.flatMap { timeout in timeout > .zero ? timeout : nil }
        self.bypassTriggerKey = bypassTriggerKey
        self.dragThreshold = max(0, dragThreshold)
        self.interceptKeyChordsWhileTriggered = interceptKeyChordsWhileTriggered
        self.escapeCancelsTrigger = escapeCancelsTrigger
        self.trackPointerMovement = trackPointerMovement
        self.cascadeDisableLimit = max(1, cascadeDisableLimit)
        self.cascadeDisableWindow = max(.zero, cascadeDisableWindow)
        self.systemGestures = systemGestures
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let escapeKeyCode: CGKeyCode = Key.Special.escape.codes.key
private let globeKeyCode: CGKeyCode = Key.Special.globe.codes.key
private let synthesizedFnKeyCodes: Set<CGKeyCode> = Set(
    [
        Key.Special.f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13, .f14, .f15, .f16, .f17, .f18, .f19, .f20,
        .home, .pageUp, .forwardDelete, .end, .pageDown, .left, .right, .down, .up,
    ].map(\.codes.key) + [0xA0, 0xB0, 0xB1, 0xB2]
)

// --- [MODELS] --------------------------------------------------------------------------

public struct TapRouterState: Equatable, Sendable {
    // --- [STATE]

    private enum ModifierTrigger: Equatable, Sendable {
        case released(lastAt: Duration?)
        case pending(ModifierTriggerEvent, pressedAt: Duration)
        case held(startedAt: Duration)
        case blockedUntilRelease

        var isHeld: Bool {
            if case .held = self { return true }
            return false
        }
    }

    private enum MouseTrigger: Equatable, Sendable {
        case released
        case pressed(origin: CGPoint)
        case dragging
    }

    private enum Cascade: Equatable, Sendable {
        case armed([Duration])
        case tripped
    }

    private var modifier = ModifierTrigger.released(lastAt: nil)
    private var mouse = MouseTrigger.released
    private var cascade = Cascade.armed([])
    private var interceptedKeys: Set<CGKeyCode> = []
    private var leftClickCaptured = false
    public private(set) var secureInputPaused = false
    public var modalLayerActive = false
    public var systemGestureFilter: SystemGestureFilter

    public var isTriggered: Bool { modifier.isHeld || mouse != .released }
    public var isCascadeTripped: Bool { cascade == .tripped }
    fileprivate var allowsSystemGestures: Bool {
        !secureInputPaused && !modalLayerActive && !isCascadeTripped
    }
    fileprivate var allowsDrag: Bool {
        allowsSystemGestures && !isTriggered
    }

    public init(systemGestures: SystemGestureFilterPolicy = .default) {
        self.systemGestureFilter = SystemGestureFilter(holdDuration: systemGestures.holdDuration)
    }

    // --- [TRANSITIONS]

    public mutating func recordAppGesture(at timestamp: Duration) {
        systemGestureFilter.recordAppGesture(at: timestamp)
    }

    public mutating func rearm() {
        cascade = .armed([])
    }

    public mutating func step(
        sample: TapEventSample,
        policy: EventTapPolicy,
        secureInputActive: Bool,
    ) -> (events: [InputEvent], swallow: Bool) {
        let transition = advance(sample: sample, policy: policy, secureInputActive: secureInputActive)
        return (transition.events, transition.swallow)
    }

    public mutating func advance(
        sample: TapEventSample,
        policy: EventTapPolicy,
        secureInputActive: Bool,
    ) -> (events: [InputEvent], swallow: Bool, action: TapCascadeAction?) {
        let secureChange: [InputEvent] =
            if secureInputActive != secureInputPaused {
                [.secureInputChanged(enabled: secureInputActive)]
            } else {
                []
            }
        secureInputPaused = secureInputActive
        guard !secureInputActive else {
            interceptedKeys.removeAll()
            leftClickCaptured = false
            return (secureChange + cancelActiveTriggers(at: sample.location, policy: policy), false, nil)
        }

        switch (sample.kind, leftClickCaptured) {
            case (.tapDisabledByTimeout, _), (.tapDisabledByUserInput, _):
                let cancelled = cancelActiveTriggers(at: sample.location, policy: policy)
                interceptedKeys.removeAll()
                leftClickCaptured = false
                guard case .armed(let timestamps) = cascade else { return (secureChange + cancelled, false, nil) }
                let cutoff = sample.timestamp - policy.cascadeDisableWindow
                let recent = timestamps.filter { $0 >= cutoff } + [sample.timestamp]
                cascade = recent.count >= policy.cascadeDisableLimit ? .tripped : .armed(recent)
                return (secureChange + cancelled, false, isCascadeTripped ? .cascadeBreakerTripped : .reenableTap)
            case (.keyUp, _) where sample.keyCode.map({ interceptedKeys.remove($0) != nil }) == true:
                return (secureChange, true, nil)
            case (.leftMouseUp, true):
                leftClickCaptured = false
                return (secureChange, true, nil)
            case (.leftMouseDragged, true):
                return (secureChange, true, nil)
            case (_, _):
                break
        }
        guard !modalLayerActive, !isCascadeTripped else {
            return (secureChange + cancelActiveTriggers(at: sample.location, policy: policy), false, nil)
        }

        let timed = advanceTime(at: sample.timestamp, pointer: sample.location, policy: policy)
        let result: (events: [InputEvent], swallow: Bool) =
            switch sample.kind {
                case .flagsChanged:
                    (handleFlagsChanged(sample, policy: policy), false)
                case .mouseMoved where policy.trackPointerMovement:
                    ([.pointerMoved(location: sample.location, timestamp: sample.timestamp)], false)
                case .leftMouseDown where isTriggered:
                    captureRadialClick(sample)
                case .otherMouseDown where policy.enableMiddleClickTrigger && sample.buttonNumber == policy.middleClickButtonNumber:
                    (handleMiddleMouse(sample, policy: policy), true)
                case .otherMouseDragged where mouse != .released && sample.buttonNumber == policy.middleClickButtonNumber,
                    .otherMouseUp where mouse != .released && sample.buttonNumber == policy.middleClickButtonNumber:
                    (handleMiddleMouse(sample, policy: policy), true)
                case .systemGesture(let rawType, let subtype):
                    (
                        [],
                        policy.systemGestures.isEnabled
                            && systemGestureFilter.shouldSuppressSystemEvent(rawType: rawType, subtype: subtype, at: sample.timestamp),
                    )
                case .keyDown where policy.bypassTriggerKey && isPending:
                    (bypassPendingTrigger(), false)
                case .keyDown where policy.escapeCancelsTrigger && isTriggered && sample.keyCode == escapeKeyCode:
                    cancelChord(sample, policy: policy)
                case .keyDown where policy.interceptKeyChordsWhileTriggered && isTriggered:
                    handleChord(sample)
                default:
                    ([], false)
            }
        return (secureChange + timed + result.events, result.swallow, nil)
    }

    fileprivate func timerDeadline(policy: EventTapPolicy) -> Duration? {
        switch modifier {
            case .pending(_, let pressedAt): pressedAt + policy.triggerDelay
            case .held(let start): policy.triggerKeyTimeout.map { start + $0 }
            case .released, .blockedUntilRelease: nil
        }
    }

    fileprivate mutating func advanceTime(at timestamp: Duration, pointer: CGPoint, policy: EventTapPolicy) -> [InputEvent] {
        guard let deadline = timerDeadline(policy: policy), timestamp >= deadline else { return [] }
        switch modifier {
            case .pending(let trigger, _):
                modifier = .held(startedAt: deadline)
                return [
                    .modifierTrigger(
                        ModifierTriggerEvent(
                            modifier: trigger.modifier,
                            phase: .began,
                            isDoubleTap: trigger.isDoubleTap,
                            cursorLocation: pointer,
                            activeModifiers: trigger.activeModifiers,
                        )
                    )
                ]
            case .held:
                return cancelActiveTriggers(at: pointer, policy: policy)
            case .released, .blockedUntilRelease:
                return []
        }
    }

    private var isPending: Bool {
        if case .pending = modifier { return true }
        return false
    }

    private mutating func bypassPendingTrigger() -> [InputEvent] {
        modifier = .blockedUntilRelease
        return []
    }

    private mutating func captureRadialClick(_ sample: TapEventSample) -> (events: [InputEvent], swallow: Bool) {
        leftClickCaptured = true
        return (
            [
                .mouseTrigger(MouseTriggerEvent(buttonNumber: sample.buttonNumber, phase: .began, location: sample.location, modifiers: sample.modifiers))
            ], true,
        )
    }

    private mutating func handleChord(_ sample: TapEventSample) -> (events: [InputEvent], swallow: Bool) {
        guard let keyCode = sample.keyCode else { return ([], false) }
        let firstPress = interceptedKeys.insert(keyCode).inserted
        return (
            firstPress && !sample.isAutoRepeat
                ? [.keyChord(SystemShortcut(keyCode: keyCode, modifierMask: sample.modifierMask))]
                : [],
            true,
        )
    }

    private mutating func cancelChord(
        _ sample: TapEventSample,
        policy: EventTapPolicy,
    ) -> (events: [InputEvent], swallow: Bool) {
        if let keyCode = sample.keyCode { interceptedKeys.insert(keyCode) }
        return (cancelActiveTriggers(at: sample.location, policy: policy), true)
    }

    private mutating func handleFlagsChanged(_ sample: TapEventSample, policy: EventTapPolicy) -> [InputEvent] {
        guard let trigger = policy.triggerModifier else { return [] }
        if trigger == .function, let code = sample.keyCode,
            code != globeKeyCode, synthesizedFnKeyCodes.contains(code)
        {
            return []
        }
        let pressed = sample.modifierMask.contains(ModifierMask(modifiers: CollectionOfOne(trigger)))
        switch (modifier, pressed) {
            case (.released(let release), true):
                let event = ModifierTriggerEvent(
                    modifier: trigger,
                    phase: .began,
                    isDoubleTap: release.map { sample.timestamp >= $0 && sample.timestamp - $0 <= policy.doubleTapInterval } ?? false,
                    cursorLocation: sample.location,
                    activeModifiers: sample.modifiers,
                )
                modifier =
                    policy.triggerDelay > .zero
                    ? .pending(event, pressedAt: sample.timestamp)
                    : .held(startedAt: sample.timestamp)
                return policy.triggerDelay > .zero ? [] : [.modifierTrigger(event)]
            case (.held, false):
                modifier = .released(lastAt: sample.timestamp)
                return [
                    .modifierTrigger(
                        ModifierTriggerEvent(
                            modifier: trigger,
                            phase: .ended,
                            cursorLocation: sample.location,
                            activeModifiers: sample.modifiers,
                        )
                    )
                ]
            case (.pending, false):
                modifier = .released(lastAt: sample.timestamp)
                return []
            case (.blockedUntilRelease, false):
                modifier = .released(lastAt: nil)
                return []
            case (.released, false), (.held, true), (.pending, true), (.blockedUntilRelease, true):
                return []
        }
    }

    private mutating func handleMiddleMouse(_ sample: TapEventSample, policy: EventTapPolicy) -> [InputEvent] {
        let transition: (MouseTrigger, InputTriggerPhase)? =
            switch (mouse, sample.kind) {
                case (.released, .otherMouseDown):
                    (.pressed(origin: sample.location), .began)
                case (.pressed(let origin), .otherMouseDragged)
                where hypot(sample.location.x - origin.x, sample.location.y - origin.y) >= policy.dragThreshold:
                    (.dragging, .changed)
                case (.dragging, .otherMouseDragged):
                    (.dragging, .changed)
                case (.pressed, .otherMouseUp):
                    (.released, .cancelled)
                case (.dragging, .otherMouseUp):
                    (.released, .ended)
                default:
                    nil
            }
        guard let transition else { return [] }
        mouse = transition.0
        return [
            .mouseTrigger(
                MouseTriggerEvent(
                    buttonNumber: sample.buttonNumber,
                    phase: transition.1,
                    location: sample.location,
                    delta: sample.delta,
                    modifiers: sample.modifiers,
                )
            )
        ]
    }

    private mutating func cancelActiveTriggers(at location: CGPoint, policy: EventTapPolicy) -> [InputEvent] {
        let modifierEvent: [InputEvent] =
            if modifier.isHeld, let trigger = policy.triggerModifier {
                [.modifierTrigger(ModifierTriggerEvent(modifier: trigger, phase: .cancelled, cursorLocation: location))]
            } else {
                []
            }
        let mouseEvent: [InputEvent] =
            if mouse != .released {
                [.mouseTrigger(MouseTriggerEvent(buttonNumber: policy.middleClickButtonNumber, phase: .cancelled, location: location))]
            } else {
                []
            }
        if modifier.isHeld || isPending { modifier = .blockedUntilRelease }
        mouse = .released
        return modifierEvent + mouseEvent
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package enum TapRouting: Equatable, Sendable {
    case passThrough
    case swallow
    case holdGesture
    case deferClick
    case consumeClick
    case replayClick

    var swallows: Bool { self != .passThrough }
}

package struct EventTapClient: Sendable {
    package var start:
        @Sendable (
            CGEventTapLocation,
            CGEventMask,
            @escaping @Sendable (TapEventSample) -> TapRouting,
        ) throws(DomainError<DesktopInputReason>) -> @Sendable () -> Void
    package var isSecureInputActive: @Sendable () -> Bool
    package var reenable: @Sendable () -> Void
    package var recordAppGesture: @Sendable (Duration) -> Void

    package init(
        start:
            @escaping @Sendable (
                CGEventTapLocation,
                CGEventMask,
                @escaping @Sendable (TapEventSample) -> TapRouting,
            ) throws(DomainError<DesktopInputReason>) -> @Sendable () -> Void = { _, _, _ in {} },
        isSecureInputActive: @escaping @Sendable () -> Bool = { false },
        reenable: @escaping @Sendable () -> Void = {},
        recordAppGesture: @escaping @Sendable (Duration) -> Void = { _ in },
    ) {
        self.start = start
        self.isSecureInputActive = isSecureInputActive
        self.reenable = reenable
        self.recordAppGesture = recordAppGesture
    }
}

private final class LiveEventTapClient: Sendable {
    private let tap = Mutex<EventTap?>(nil)
    private let blocker: MultitouchGestureBlocker
    private let deferredClick = Mutex<Data?>(nil)

    init(policy: SystemGestureFilterPolicy) {
        blocker = MultitouchGestureBlocker(policy: policy)
    }

    func recordAppGesture(at timestamp: Duration) {
        blocker.recordAppGesture(at: timestamp)
    }

    func reenable() {
        tap.withLock { $0 }?.setEnabled(true)
    }

    func start(
        location: CGEventTapLocation,
        mask: CGEventMask,
        handler: @escaping @Sendable (TapEventSample) -> TapRouting,
    ) throws(DomainError<DesktopInputReason>) -> @Sendable () -> Void {
        do throws(DomainError<WindowServerReason>) {
            let created = try EventTap(
                location: location,
                eventsOfInterest: mask,
                threadName: "rasm.desktopinput.eventtap",
            ) { [self] type, event in
                guard !blocker.isReplay(event), let sample = sampleFromCGEvent(type: type, event: event) else {
                    return .passThrough
                }
                let result = handler(sample)
                if isSecureInputEnabled() {
                    deferredClick.withLock { $0 = nil }
                    return .passThrough
                }
                switch result {
                    case .passThrough:
                        return .passThrough
                    case .holdGesture:
                        return blocker.hold(event, sample: sample, at: location) ? .swallow : .passThrough
                    case .swallow:
                        return .swallow
                    case .deferClick:
                        deferredClick.withLock { $0 = event.data.map { data in data as Data } }
                        return .swallow
                    case .consumeClick:
                        deferredClick.withLock { $0 = nil }
                        return .swallow
                    case .replayClick:
                        let down = deferredClick.withLock { current in current.take() }
                        if let down, let up = event.data {
                            blocker.replay(down, at: location)
                            blocker.replay(up as Data, at: location)
                        }
                        return .swallow
                }
            }
            tap.withLock { $0 = created }
            return { [self] in
                tap.withLock { current in
                    if current === created { current = nil }
                }
                deferredClick.withLock { $0 = nil }
                blocker.stop()
                created.invalidate()
            }
        } catch {
            throw DomainError<DesktopInputReason>(subject: error.subject, reason: .eventTapCreationFailed(error))
        }
    }
}

public final class EventTapRouter: Sendable {
    // --- [STATE]

    private struct TriggerTimer: Sendable {
        let deadline: Duration
        let task: Task<Void, Never>
    }

    private struct RouterState: Sendable {
        var machine: TapRouterState
        var stopTap: (@Sendable () -> Void)?
        var timer: TriggerTimer?
    }

    private enum Driver: Sendable {
        case live(LiveEventTapClient)
        case injected(EventTapClient)

        func start(
            location: CGEventTapLocation,
            mask: CGEventMask,
            handler: @escaping @Sendable (TapEventSample) -> TapRouting,
        ) throws(DomainError<DesktopInputReason>) -> @Sendable () -> Void {
            switch self {
                case .live(let live): try live.start(location: location, mask: mask, handler: handler)
                case .injected(let client): try client.start(location, mask, handler)
            }
        }

        var isSecureInputActive: Bool {
            switch self {
                case .live: isSecureInputEnabled()
                case .injected(let client): client.isSecureInputActive()
            }
        }

        func reenable() {
            switch self {
                case .live(let live): live.reenable()
                case .injected(let client): client.reenable()
            }
        }

        func recordAppGesture(at timestamp: Duration) {
            switch self {
                case .live(let live): live.recordAppGesture(at: timestamp)
                case .injected(let client): client.recordAppGesture(timestamp)
            }
        }
    }

    // --- [PROPERTIES]

    public let policy: EventTapPolicy
    public let latestSamples = LatestSampleMailbox<TapEventSample>()
    private let driver: Driver
    private let dragMonitor: DragMonitor?
    private let clock: any Clock<Duration>
    private let state: Mutex<RouterState>
    private let broadcaster = Broadcast<InputEvent>()

    // --- [INITIALIZATION]

    public init(policy: EventTapPolicy = .default, dragMonitor: DragMonitor? = nil, clock: any Clock<Duration> = ContinuousClock()) {
        self.policy = policy
        self.driver = .live(LiveEventTapClient(policy: policy.systemGestures))
        self.dragMonitor = dragMonitor
        self.clock = clock
        self.state = Mutex(RouterState(machine: TapRouterState(systemGestures: policy.systemGestures)))
    }

    package init(client: EventTapClient, policy: EventTapPolicy = .default, dragMonitor: DragMonitor? = nil, clock: any Clock<Duration> = ContinuousClock()) {
        self.policy = policy
        self.driver = .injected(client)
        self.dragMonitor = dragMonitor
        self.clock = clock
        self.state = Mutex(RouterState(machine: TapRouterState(systemGestures: policy.systemGestures)))
    }

    deinit {
        stop()
    }

    // --- [LIFECYCLE]

    public func start() throws(DomainError<DesktopInputReason>) {
        let alreadyRunning = state.withLock { current in current.stopTap != nil }
        guard !alreadyRunning else { return }
        let mask = Self.eventMask(for: policy, tracksDrags: dragMonitor != nil)
        let stop = try driver.start(location: policy.tapLocation, mask: mask) { [weak self] sample in
            self?.route(sample) ?? .passThrough
        }
        state.withLock { current in
            current.stopTap = stop
        }
    }

    public func stop() {
        let stopper = state.withLock { current in
            current.timer?.task.cancel()
            current.timer = nil
            current.machine = TapRouterState(systemGestures: policy.systemGestures)
            return current.stopTap.take()
        }
        stopper?()
        dragMonitor?.cancel()
    }

    public var isRunning: Bool {
        state.withLock { current in current.stopTap != nil }
    }

    public var isCascadeTripped: Bool {
        state.withLock { current in current.machine.isCascadeTripped }
    }

    public func rearm() {
        state.withLock { current in
            current.machine.rearm()
        }
        if !driver.isSecureInputActive {
            driver.reenable()
        }
    }

    public func recordAppGesture(at timestamp: Duration) {
        state.withLock { current in
            current.machine.recordAppGesture(at: timestamp)
        }
        driver.recordAppGesture(at: timestamp)
    }

    public func setModalLayerActive(_ active: Bool) {
        let cancelled = state.withLock { current -> [InputEvent] in
            current.machine.modalLayerActive = active
            guard active else { return [] }
            current.timer?.task.cancel()
            current.timer = nil
            return current.machine.advance(
                sample: TapEventSample(kind: .flagsChanged),
                policy: policy,
                secureInputActive: driver.isSecureInputActive,
            ).events
        }
        if active { dragMonitor?.cancel() }
        cancelled.forEach(broadcaster.yield)
    }

    // --- [PROCESSING]

    @discardableResult
    public func process(_ sample: TapEventSample) -> Bool {
        route(sample).swallows
    }

    private func route(_ sample: TapEventSample) -> TapRouting {
        let secureActive = driver.isSecureInputActive
        if !secureActive { latestSamples.post(sample) }
        let policy = policy
        let capturesSpan = !secureActive && (dragMonitor?.capturesSpanButton(sample) ?? false)
        let cancelsDrag =
            !secureActive && policy.escapeCancelsTrigger && sample.kind == .keyDown
            && sample.keyCode == escapeKeyCode && (dragMonitor?.isDragging ?? false)
        let (events, swallow, action, allowsDrag, allowsSystemGestures) = state.withLock { current in
            if capturesSpan, current.machine.allowsDrag {
                return ([InputEvent](), false, nil as TapCascadeAction?, true, current.machine.allowsSystemGestures)
            }
            let result = current.machine.advance(sample: sample, policy: policy, secureInputActive: secureActive)
            scheduleTimer(&current, at: sample.timestamp)
            let usable = current.machine.allowsDrag && sample.kind != .tapDisabledByTimeout && sample.kind != .tapDisabledByUserInput
            return (result.events, result.swallow, result.action, usable, current.machine.allowsSystemGestures)
        }
        if action == .reenableTap, !secureActive {
            driver.reenable()
        }
        events.forEach(broadcaster.yield)
        if cancelsDrag {
            dragMonitor?.cancel()
            return swallow ? .swallow : .passThrough
        }
        let clickPhase = events.compactMap { event -> InputTriggerPhase? in
            guard case .mouseTrigger(let trigger) = event, trigger.buttonNumber == policy.middleClickButtonNumber else { return nil }
            return trigger.phase
        }.first
        let routing: TapRouting =
            switch (sample.kind, clickPhase, swallow) {
                case (.otherMouseDown, .began, true): .deferClick
                case (.otherMouseDragged, .changed, true), (.otherMouseUp, .ended, true): .consumeClick
                case (.otherMouseUp, .cancelled, true): .replayClick
                case (_, _, true): .swallow
                case (.systemGesture(let type, let subtype), _, false)
                where allowsSystemGestures && policy.systemGestures.isEnabled
                    && type == SystemGestureFilter.gestureEventRawValue && SystemGestureFilter.dockControlSubtypes.contains(subtype):
                    .holdGesture
                case (_, _, false): .passThrough
            }
        if allowsDrag {
            let routed = dragMonitor?.routeTapSample(sample)
            return routed?.swallow == true ? .swallow : routing
        }
        dragMonitor?.cancel()
        return routing
    }

    // --- [TRIGGER_TIMING]

    private func scheduleTimer(_ current: inout RouterState, at timestamp: Duration) {
        let deadline = current.machine.timerDeadline(policy: policy)
        guard current.timer?.deadline != deadline else { return }
        current.timer?.task.cancel()
        current.timer = deadline.map { deadline in
            let delay = max(.zero, deadline - timestamp)
            let activeClock = clock
            let task = Task { [weak self] in
                do {
                    try await activeClock.sleep(for: delay)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self?.fireTimer(deadline)
            }
            return TriggerTimer(deadline: deadline, task: task)
        }
    }

    private func fireTimer(_ deadline: Duration) {
        let secure = driver.isSecureInputActive
        let pointer = latestSamples.peek()?.location ?? .zero
        let events = state.withLock { current -> [InputEvent] in
            guard current.timer?.deadline == deadline else { return [] }
            current.timer = nil
            let events =
                secure
                ? current.machine.advance(
                    sample: TapEventSample(kind: .flagsChanged, location: pointer, timestamp: deadline),
                    policy: policy,
                    secureInputActive: true,
                ).events
                : current.machine.advanceTime(at: deadline, pointer: pointer, policy: policy)
            scheduleTimer(&current, at: deadline)
            return events
        }
        events.forEach(broadcaster.yield)
    }

    public func events() -> AsyncStream<InputEvent> {
        broadcaster.stream()
    }

    // --- [MASK]

    public static func eventMask(for policy: EventTapPolicy, tracksDrags: Bool = false) -> CGEventMask {
        let modifierEvents: [CGEventType] = policy.triggerModifier != nil || tracksDrags ? [.flagsChanged] : []
        let mouseTriggerEvents: [CGEventType] =
            policy.enableMiddleClickTrigger || tracksDrags ? [.otherMouseDown, .otherMouseDragged, .otherMouseUp] : []
        let pointerEvents: [CGEventType] =
            tracksDrags || policy.triggerModifier != nil || policy.enableMiddleClickTrigger
            ? [.leftMouseDown, .leftMouseDragged, .leftMouseUp] : []
        let keyEvents: [CGEventType] =
            policy.triggerModifier != nil || policy.enableMiddleClickTrigger || (tracksDrags && policy.escapeCancelsTrigger) ? [.keyDown, .keyUp] : []
        let movementEvents: [CGEventType] = policy.trackPointerMovement ? [.mouseMoved] : []
        let types = keyEvents + pointerEvents + modifierEvents + mouseTriggerEvents + movementEvents
        let baseMask = types.reduce(CGEventMask(0)) { combined, eventType in
            combined | (CGEventMask(1) << eventType.rawValue)
        }
        let gestureMask: CGEventMask =
            policy.systemGestures.isEnabled ? (CGEventMask(1) << SystemGestureFilter.gestureEventRawValue) : 0
        return baseMask | gestureMask
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func sampleFromCGEvent(type: CGEventType, event: CGEvent) -> TapEventSample? {
    let kind: TapEventKind? =
        if type.rawValue == SystemGestureFilter.gestureEventRawValue {
            .systemGesture(
                rawType: type.rawValue,
                subtype: WindowServerEventConstants.compoundSubtypeField.map(event.getIntegerValueField) ?? 0,
            )
        } else {
            switch type {
                case .flagsChanged: .flagsChanged
                case .keyDown: .keyDown
                case .keyUp: .keyUp
                case .mouseMoved: .mouseMoved
                case .leftMouseDown: .leftMouseDown
                case .leftMouseDragged: .leftMouseDragged
                case .leftMouseUp: .leftMouseUp
                case .otherMouseDown: .otherMouseDown
                case .otherMouseDragged: .otherMouseDragged
                case .otherMouseUp: .otherMouseUp
                case .tapDisabledByTimeout: .tapDisabledByTimeout
                case .tapDisabledByUserInput: .tapDisabledByUserInput
                default: nil
            }
        }
    guard let kind else { return nil }
    let flags = event.flags
    let modifierMask = ModifierMask(flags: flags)
    let sidedModifierMask = SidedModifierMask(flags: flags)
    let rawCode = event.getIntegerValueField(.keyboardEventKeycode)
    let keyCode: CGKeyCode? =
        switch kind {
            case .keyDown, .keyUp, .flagsChanged: CGKeyCode(exactly: rawCode)
            case .mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp, .otherMouseDown, .otherMouseDragged, .otherMouseUp,
                .systemGesture, .tapDisabledByTimeout, .tapDisabledByUserInput:
                nil
        }
    let delta = CGVector(
        dx: event.getDoubleValueField(.mouseEventDeltaX),
        dy: event.getDoubleValueField(.mouseEventDeltaY),
    )
    return TapEventSample(
        kind: kind,
        modifierMask: modifierMask,
        location: event.location,
        delta: delta,
        keyCode: keyCode,
        isAutoRepeat: kind == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
        buttonNumber: event.getIntegerValueField(.mouseEventButtonNumber),
        sidedModifierMask: sidedModifierMask,
        timestamp: .nanoseconds(Int64(bitPattern: UInt64(event.timestamp))),
    )
}
