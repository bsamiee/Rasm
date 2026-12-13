internal import Algorithms
internal import AppKit
internal import CasePaths
internal import CasePathsCore
internal import Concurrency
public import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
public import Keyboard
internal import Pointer
internal import Synchronization
internal import Trackpad
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum TapRouting: Sendable {
    case passThrough
    case reenable
    case swallow
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let replayableClickKinds: Set<CGEventType> = [.otherMouseDown, .otherMouseUp]
private let additionalSynthesizedFnKeyCodes: Set<CGKeyCode> = [0xA0, 0xB0, 0xB1, 0xB2]

// --- [MODELS] --------------------------------------------------------------------------

public struct EventTapPolicy: Codable, Equatable, Sendable {
    // --- [DEFAULTS]

    public struct Defaults: Hashable, Codable, Sendable {
        public static let standard = Self()

        public var maxDoubleTapInterval = Duration.milliseconds(400)
        public var doubleTapInterval = Duration.milliseconds(250)
        public var dragThreshold = 6.0
        public var cascadeDisableLimit = 5
        public var cascadeDisableWindow = Duration.seconds(2)
        public var minimumCascadeRecoveryWindow = Duration.milliseconds(250)
        public var systemGestureHoldDuration = Duration.milliseconds(40)

        public init() {}
    }

    // --- [SETTINGS]

    public static let `default` = Self()
    public static let maxDoubleTapInterval = Defaults.standard.maxDoubleTapInterval

    var location = CGEventTapLocation.cgSessionEventTap.rawValue
    public var tapLocation: CGEventTapLocation {
        get { CGEventTapLocation(rawValue: location) ?? .cgSessionEventTap }
        set { location = newValue.rawValue }
    }
    public var triggerModifier: Modifier? = .function
    public var triggerButton: Int64? = Int64(MouseButton.center.rawValue)
    public var doubleTapInterval = Defaults.standard.doubleTapInterval
    public var triggerDelay: Duration = .zero
    public var triggerKeyTimeout: Duration?
    public var bypassTriggerKey = true
    public var dragThreshold = Defaults.standard.dragThreshold
    public var interceptKeyChordsWhileTriggered = true
    public var escapeCancelsTrigger = true
    public var trackPointerMovement = true
    public var cascadeDisableLimit = Defaults.standard.cascadeDisableLimit
    public var cascadeDisableWindow = Defaults.standard.cascadeDisableWindow
    public var systemGestureHoldDuration = Defaults.standard.systemGestureHoldDuration
    public var drag: DragMonitorPolicy? = .default

    mutating func clamp() {
        doubleTapInterval = min(max(.zero, doubleTapInterval), Self.maxDoubleTapInterval)
        triggerDelay = max(.zero, triggerDelay)
        triggerKeyTimeout = triggerKeyTimeout.map { time in max(.zero, time) }
        dragThreshold = max(0, dragThreshold)
        cascadeDisableLimit = max(1, cascadeDisableLimit)
        cascadeDisableWindow = max(.zero, cascadeDisableWindow)
        systemGestureHoldDuration = max(.zero, systemGestureHoldDuration)
        drag?.clamp()
    }

    // --- [EVENTS]

    func eventMask(keeping capturedButtons: Set<MouseButton>) -> CGEventMask {
        let (usesModifier, usesButton, tracksDrags) = (triggerModifier != nil, triggerButton != nil, drag != nil)
        let groups: [(isEnabled: Bool, kinds: [CGEventType?])] = [
            (true, [.keyDown, .keyUp, .flagsChanged]), (usesModifier || usesButton || tracksDrags || capturedButtons.contains(.left), [.leftMouseDown, .leftMouseDragged, .leftMouseUp]),
            (usesButton || tracksDrags || capturedButtons.contains(where: \.isAuxiliary), [.otherMouseDown, .otherMouseDragged, .otherMouseUp]), (trackPointerMovement, [.mouseMoved]),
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
    var character: Character?
    var isAutoRepeat = false
    var buttonNumber: Int64 = 0
    var flags: CGEventFlags = []
    var timestamp = Duration.zero
    var data: Data?
    var dockSwipe: DockSwipe?

    var modifierMask: ModifierMask { ModifierMask(flags: flags) }

    var isDisableNotice: Bool { kind == .tapDisabledByTimeout || kind == .tapDisabledByUserInput }

    var mouseButton: MouseButton? {
        switch kind {
        case .leftMouseDown, .leftMouseDragged, .leftMouseUp: .left
        case .rightMouseDown, .rightMouseDragged, .rightMouseUp: .right
        case .otherMouseDown, .otherMouseDragged, .otherMouseUp: Int(exactly: buttonNumber).flatMap(MouseButton.init(rawValue:)).flatMap { $0.isAuxiliary ? $0 : nil }
        default: nil
        }
    }

    var synthesizesFunctionModifier: Bool { Key.Special.byCode[keyCode]?.synthesizesFunctionModifier == true || additionalSynthesizedFnKeyCodes.contains(keyCode) }

    func mouseTrigger(_ phase: InputTriggerPhase) -> InputEvent {
        .mouseTrigger(MouseTriggerEvent(buttonNumber: mouseButton.map { Int64($0.rawValue) } ?? buttonNumber, phase: phase, location: location, delta: delta, modifiers: modifierMask.modifiers))
    }
}

extension TapEventSample {
    init(_ kind: CGEventType, _ event: CGEvent) {
        let timestamp: Duration =
            switch kind {
            case .tapDisabledByTimeout, .tapDisabledByUserInput: .seconds(ProcessInfo.processInfo.systemUptime)
            default: .nanoseconds(event.timestamp)
            }
        let keyCode: CGKeyCode =
            switch kind {
            case .keyDown, .keyUp, .flagsChanged: CGKeyCode(exactly: event.getIntegerValueField(.keyboardEventKeycode)) ?? Key.unmappedCode
            default: Key.unmappedCode
            }
        let dockSwipe = kind == .dockControl ? DockSwipe(event) : nil
        self.init(
            kind: kind, location: event.location, delta: CGVector(dx: event.getDoubleValueField(.mouseEventDeltaX), dy: event.getDoubleValueField(.mouseEventDeltaY)), keyCode: keyCode,
            character: kind == .keyDown && event.flags.contains(.maskCommand) ? NSEvent(cgEvent: event)?.charactersIgnoringModifiers?.lowercased().first : nil,
            isAutoRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0, buttonNumber: event.getIntegerValueField(.mouseEventButtonNumber), flags: event.flags, timestamp: timestamp,
            data: dockSwipe != nil || replayableClickKinds.contains(kind) ? event.data.map { data in data as Data } : nil, dockSwipe: dockSwipe)
    }
}

private struct SystemGestureHandoff: Sendable {
    private struct Held: Sendable {
        let motion: DockSwipe.Motion
        let beganAt: Duration
        let deadline: Duration
        var packets: [Data]
        var isTerminal = false

        func appending(_ packet: Data, terminal: Bool) -> Self {
            var held = self
            held.packets.append(packet)
            held.isTerminal = terminal
            return held
        }
    }

    private enum Stream: Sendable {
        case held(Held)
        case awaiting(session: UUID, motion: DockSwipe.Motion, startedAt: Duration, deadline: Duration)
        case owned(session: UUID, motion: DockSwipe.Motion, tailDeadline: Duration? = nil)

        var deadline: Duration? {
            switch self {
            case .held(let held): held.deadline
            case .awaiting(_, _, _, let deadline): deadline
            case .owned(_, _, let deadline): deadline
            }
        }

        var packets: [Data] {
            switch self {
            case .held(let held): held.packets
            case .awaiting, .owned: []
            }
        }
    }

    private var streams: [UInt64: Stream] = [:]

    var deadline: Duration? { streams.values.compactMap(\.deadline).min() }

    mutating func record(_ gesture: TrackpadGestureEvent, at now: Duration, holding interval: Duration) -> [Data] {
        let released = release(at: now)
        switch (gesture.session, gesture.session?.senderID) {
        case (let session?, let sender?) where sender != 0 && interval > .zero:
            let motion: DockSwipe.Motion? =
                switch gesture.kind {
                case .swipe(let direction, _): direction.axis == .horizontal ? .horizontal : .vertical
                case .pinch: .pinch
                case .rotation: nil
                }
            let deadline = gesture.timestamp + interval
            switch (gesture.phase, motion, streams[sender]) {
            case (.began, let motion?, .held(let held)) where motion == held.motion && session.startedAt <= held.beganAt && now < deadline:
                streams[sender] = held.isTerminal ? nil : .owned(session: session.id, motion: motion)
            case (.began, let motion?, nil) where now < deadline: streams[sender] = .awaiting(session: session.id, motion: motion, startedAt: session.startedAt, deadline: deadline)
            case (.ended, _, .owned(let id, let motion, nil)) where session.id == id: streams[sender] = now < deadline ? .owned(session: id, motion: motion, tailDeadline: deadline) : nil
            case (.ended, _, .awaiting(let id, _, _, _)) where session.id == id, (.cancelled, _, .awaiting(let id, _, _, _)) where session.id == id,
                (.cancelled, _, .owned(let id, _, _)) where session.id == id:
                streams[sender] = nil
            default: ()
            }
        default: ()
        }
        return released
    }

    mutating func route(_ swipe: DockSwipe, in sample: TapEventSample, at now: Duration, holding interval: Duration, admitting: Bool) -> (TapRouting, [Data]) {
        let sender = swipe.senderID
        let before = streams[sender]
        let ends = swipe.phase == .ended || swipe.phase == .cancelled
        let (next, routing, replay): (Stream?, TapRouting, [Data]) =
            switch (swipe.phase, before, sample.data) {
            case (.began, .awaiting(let session, let motion, let startedAt, let deadline), _)
            where motion == swipe.motion && startedAt <= sample.timestamp && sample.timestamp < deadline && now < deadline: (.owned(session: session, motion: motion), .swallow, [])
            case (.began, _, let data?) where admitting && interval > .zero && sample.timestamp + interval > now:
                (.held(Held(motion: swipe.motion, beganAt: sample.timestamp, deadline: sample.timestamp + interval, packets: [data])), .swallow, before?.packets ?? [])
            case (.began, _, _): (nil, .passThrough, before?.packets ?? [])
            case (_, .owned(_, let motion, let tailDeadline), _) where motion == swipe.motion && (tailDeadline.map { now < $0 } ?? true): (ends ? nil : before, .swallow, [])
            case (_, .held(let held), let data?) where held.motion == swipe.motion && !held.isTerminal && held.beganAt <= sample.timestamp: (.held(held.appending(data, terminal: ends)), .swallow, [])
            case (_, .held(let held), nil) where held.motion == swipe.motion && !held.isTerminal: (nil, .passThrough, held.packets)
            default: (before, .passThrough, [])
            }
        streams[sender] = next
        return (routing, replay)
    }

    mutating func release(at timestamp: Duration? = nil) -> [Data] {
        let released = streams.filter { _, stream in timestamp.map { now in stream.deadline.map { $0 <= now } ?? false } ?? true }
        released.keys.forEach { streams[$0] = nil }
        return released.values.sorted { lhs, rhs in (lhs.deadline ?? .zero) < (rhs.deadline ?? .zero) }.flatMap(\.packets)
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
        case pressed(origin: CGPoint, click: Data)
        case dragging
    }

    private enum DisableCascade: Sendable {
        case watching([Duration])
        case tripped(until: Duration)

        var recovery: Duration? {
            switch self {
            case .watching: nil
            case .tripped(let until): until
            }
        }
    }

    private struct SwitcherKeys: Sendable {
        enum Phase: Sendable {
            case awaiting(previousSession: UInt64?)
            case presented
            case detached
        }

        let hold: SwitcherHold
        var phase: Phase
        var precedingFlags: CGEventFlags

        mutating func observe(_ input: SwitcherState.Input?) {
            phase =
                switch phase {
                case .detached: .detached
                case _ where input?.hold == hold: .presented
                case .awaiting(let session) where input?.session == session: phase
                case .awaiting, .presented: .detached
                }
        }

        var acceptsNavigation: Bool {
            switch phase {
            case .awaiting, .presented: true
            case .detached: false
            }
        }

        func changedHold(in sample: TapEventSample) -> Bool {
            sample.kind == .flagsChanged
                && hold.modifiers.contains { modifier in
                    let keys = [(modifier.key.code, modifier.key.flag)] + (modifier.rightKey.map { right in [(right.code, right.flag)] } ?? [])
                    let pressed = keys.first { code, _ in code == sample.keyCode }
                    return pressed.map { _, flag in
                        precedingFlags.contains(flag) && sample.flags.contains(flag)
                            && keys.allSatisfy { code, other in code == sample.keyCode || !precedingFlags.intersection(sample.flags).contains(other) }
                    } ?? false
                }
        }
    }

    let id: UUID
    let policy: EventTapPolicy
    private(set) var pointer = CGPoint.zero
    private(set) var dragMonitor: DragMonitor
    private(set) var secureInputActive = false
    private var modalLayerActive = false
    private var modifier = ModifierTrigger.released(lastAt: nil)
    private var button: ButtonTrigger?
    private var systemGestures = SystemGestureHandoff()
    private var disableCascade = DisableCascade.watching([])
    private var pendingEnable = false
    private var capturedKeys: Set<CGKeyCode> = []
    fileprivate private(set) var capturedButtons: Set<MouseButton> = []
    private var switcher: SwitcherKeys?
    private var functionHeld = false

    init(policy: EventTapPolicy, id: UUID = UUID(), retiring previous: Self? = nil, preserveCaptures: Bool = false) {
        self.id = id
        self.policy = policy
        self.dragMonitor = DragMonitor(latestSample: previous?.dragMonitor.latestSample)
        pointer = previous?.pointer ?? .zero
        secureInputActive = previous?.secureInputActive ?? false
        capturedKeys = preserveCaptures ? previous?.capturedKeys ?? [] : []
        capturedButtons = preserveCaptures ? previous?.capturedButtons ?? [] : []
    }

    var isCascadeTripped: Bool { disableCascade.recovery != nil }
    fileprivate func capturedKey(_ code: CGKeyCode) -> Bool { capturedKeys.contains(code) }
    private var isTriggered: Bool { modifier.is(\.held) || button != nil }

    fileprivate var deadline: Duration? {
        let trigger: Duration? =
            switch modifier {
            case .pending(_, _, _, let deadline): deadline
            case .held(_, let deadline): deadline
            case .released, .blockedUntilRelease: nil
            }
        return [trigger, systemGestures.deadline, secureInputActive ? nil : disableCascade.recovery].compactMap(\.self).min()
    }

    // --- [TRANSITIONS]

    mutating func retire(in environment: (CGPoint) -> DragEnvironmentSnapshot) -> [InputEvent] { cancelSwitcher() + suspend(at: pointer) + drag(.cancel, in: environment).events }

    mutating func rearm() { (disableCascade, pendingEnable) = (.watching([]), true) }

    mutating func takePendingEnable(at timestamp: Duration) -> Bool {
        switch (secureInputActive, disableCascade) {
        case (true, _): return false
        case (false, .tripped(let retry)) where retry <= timestamp:
            (disableCascade, pendingEnable) = (.watching([]), false)
            return true
        default: return exchange(&pendingEnable, with: false)
        }
    }

    mutating func recordAppGesture(_ gesture: TrackpadGestureEvent, at now: Duration) -> [Data] { systemGestures.record(gesture, at: now, holding: policy.systemGestureHoldDuration) }

    fileprivate mutating func retireSystemGestures() -> [Data] { systemGestures.release() }

    mutating func updateAdmission(
        secureInputActive: Bool, modalLayerActive: Bool, switcherInput: SwitcherState.Input?, at location: CGPoint?, in environment: (CGPoint) -> DragEnvironmentSnapshot
    ) -> [InputEvent] {
        let enteredSecureInput = secureInputActive && !self.secureInputActive
        let enteredModalLayer = modalLayerActive && !self.modalLayerActive
        (self.secureInputActive, self.modalLayerActive) = (secureInputActive, modalLayerActive)
        let point = location ?? pointer
        switch (enteredSecureInput, enteredModalLayer) {
        case (true, _):
            let events = cancelSwitcher() + reset(at: point) + drag(.cancel, in: environment).events
            modifier = .released(lastAt: nil)
            _ = retireSystemGestures()
            return events
        case (false, true): return (switcherInput == nil ? cancelSwitcher() : []) + cancel(at: point) + drag(.cancel, in: environment).events
        case (false, false): return []
        }
    }

    mutating func step(
        _ sample: TapEventSample, secureInputActive: Bool, modalLayerActive: Bool, at now: Duration? = nil, switcherInputEnabled: Bool = true, switcherInput: SwitcherState.Input? = nil,
        switcherBinding: (SystemShortcut) -> BindingLink<SystemShortcut>? = { _ in nil }, in environment: (CGPoint) -> DragEnvironmentSnapshot
    ) -> (events: [InputEvent], routing: TapRouting, replay: [Data]) {
        let transitions = updateAdmission(secureInputActive: secureInputActive, modalLayerActive: modalLayerActive, switcherInput: switcherInput, at: sample.location, in: environment)
        pendingEnable = pendingEnable || (secureInputActive && sample.isDisableNotice && !isCascadeTripped)
        return (secureInputActive ? nil : sample).map { admitted in
            let (events, routing, replay) = routeAdmitted(
                admitted, at: now ?? admitted.timestamp, switcherInputEnabled: switcherInputEnabled, switcherInput: switcherInput, switcherBinding: switcherBinding, in: environment)
            return (transitions + events, routing, replay)
        } ?? (transitions, .passThrough, [])
    }

    private mutating func routeAdmitted(
        _ sample: TapEventSample, at now: Duration, switcherInputEnabled: Bool, switcherInput: SwitcherState.Input?, switcherBinding: (SystemShortcut) -> BindingLink<SystemShortcut>?,
        in environment: (CGPoint) -> DragEnvironmentSnapshot
    ) -> (events: [InputEvent], routing: TapRouting, replay: [Data]) {
        let (trigger, dragPolicy) = (policy.triggerModifier, policy.drag)
        let mouseButton = sample.mouseButton
        switch (sample.kind, mouseButton) {
        case (.keyDown, _) where !sample.isAutoRepeat: capturedKeys.remove(sample.keyCode)
        case (.leftMouseDown, let button?), (.otherMouseDown, let button?): capturedButtons.remove(button)
        default: ()
        }
        let isCaptured =
            switch sample.kind {
            case .keyDown: sample.isAutoRepeat && capturedKeys.contains(sample.keyCode)
            case .keyUp: capturedKeys.remove(sample.keyCode) != nil
            case .leftMouseDragged, .otherMouseDragged: mouseButton.map(capturedButtons.contains) ?? false
            case .leftMouseUp, .otherMouseUp: mouseButton.map { capturedButtons.remove($0) != nil } ?? false
            default: false
            }
        let unclaimed: TapRouting = isCaptured ? .swallow : .passThrough
        let keyboardBlocked = isCascadeTripped || sample.isDisableNotice
        let acceptsPresses = switcherInputEnabled && (!modalLayerActive || switcherInput != nil)
        let (keyboardEvents, consumesKey) = keyboardBlocked ? (cancelSwitcher(), false) : routeSwitcher(sample, in: switcherInput, acceptsPresses: acceptsPresses, binding: switcherBinding)
        let isBlocked = keyboardBlocked || modalLayerActive || switcher != nil || consumesKey
        let isTriggerButton = mouseButton.map { Int64($0.rawValue) == policy.triggerButton } == true && !(dragPolicy.map { dragMonitor.capturesSpanButton(sample, policy: $0) } ?? false)
        let isEscape = policy.escapeCancelsTrigger && sample.kind == .keyDown && sample.keyCode == Key.Special.escape.codes.key
        switch sample.kind {
        case .tapDisabledByTimeout, .tapDisabledByUserInput: ()
        default: pointer = sample.location
        }
        let due = isBlocked ? [] : elapse(to: sample)
        let dockSwipe = sample.kind == .dockControl ? sample.dockSwipe : nil
        let systemGesture = dockSwipe.map { swipe in systemGestures.route(swipe, in: sample, at: now, holding: policy.systemGestureHoldDuration, admitting: !isBlocked && swipe.senderID != 0) }
        let (events, routing, replay): ([InputEvent], TapRouting, [Data]) =
            switch (sample.kind, systemGesture) {
            case (.tapDisabledByTimeout, _), (.tapDisabledByUserInput, _): (suspend(at: pointer), recordDisable(at: sample.timestamp), retireSystemGestures())
            case (_, (let routing, let replay)?): (isBlocked ? cancel(at: sample.location) : [], routing, replay)
            case _ where consumesKey: (cancel(at: sample.location), .swallow, [])
            case _ where isBlocked: (cancel(at: sample.location), unclaimed, [])
            case (.flagsChanged, _) where trigger != .function || !sample.synthesizesFunctionModifier: (trigger.map { trackModifier($0, in: sample) } ?? [], unclaimed, [])
            case (.mouseMoved, _) where policy.trackPointerMovement: ([.pointerMoved(location: sample.location, timestamp: sample.timestamp)], unclaimed, [])
            case (.leftMouseDown, _) where isTriggered: ([sample.mouseTrigger(.began)], .swallow, [])
            case (.otherMouseDown, _) where isTriggerButton, (.otherMouseDragged, _) where isTriggerButton, (.otherMouseUp, _) where isTriggerButton: trackButton(sample, unclaimed: unclaimed)
            case (.keyDown, _) where policy.bypassTriggerKey && modifier.is(\.pending): (enter(.blockedUntilRelease), unclaimed, [])
            case (.keyDown, _) where isEscape && isTriggered: (cancel(at: sample.location), .swallow, [])
            case (.keyDown, _) where policy.interceptKeyChordsWhileTriggered && isTriggered && sample.keyCode != Key.unmappedCode:
                (sample.isAutoRepeat ? [] : [.keyChord(SystemShortcut(keyCode: sample.keyCode, modifierMask: sample.modifierMask))], .swallow, [])
            default: ([], unclaimed, [])
            }
        switch (modifier, trigger, sample.kind) {
        case (.blockedUntilRelease, let trigger?, .flagsChanged) where (trigger != .function || !sample.synthesizesFunctionModifier) && !sample.flags.contains(trigger.key.logicalFlag):
            modifier = .released(lastAt: nil)
        default: ()
        }
        let dragged = drag(isBlocked || isTriggered || isEscape ? .cancel : .tap(sample), in: environment)
        let disposition: TapRouting = dragged.swallow ? .swallow : routing
        switch (disposition, sample.kind, mouseButton) {
        case (.swallow, .keyDown, _): capturedKeys.insert(sample.keyCode)
        case (.swallow, .leftMouseDown, let button?), (.swallow, .otherMouseDown, let button?): capturedButtons.insert(button)
        default: ()
        }
        let released = systemGestures.release(at: now)
        return (due + events + dragged.events + keyboardEvents, disposition, replay + released)
    }

    // --- [SWITCHER]

    mutating func cancelSwitcher() -> [InputEvent] { switcher.take().map { tracked in [.switcherKey(.cancel(tracked.hold))] } ?? [] }

    private mutating func routeSwitcher(
        _ sample: TapEventSample, in input: SwitcherState.Input?, acceptsPresses: Bool, binding: (SystemShortcut) -> BindingLink<SystemShortcut>?
    ) -> (events: [InputEvent], consumesKey: Bool) {
        let modifiers = sample.modifierMask.modifiers
        switch sample.kind {
        case .flagsChanged where !sample.synthesizesFunctionModifier: functionHeld = modifiers.contains(.function)
        default: ()
        }
        let tracksRelease =
            switch sample.kind {
            case .flagsChanged: !sample.synthesizesFunctionModifier || switcher?.hold.modifiers.contains(.function) != true
            case .keyDown, .keyUp: switcher?.hold.modifiers.contains(.function) != true
            default: false
            }
        let released = (tracksRelease ? switcher : nil).flatMap { active in !modifiers.isSuperset(of: active.hold.modifiers) || active.changedHold(in: sample) ? active.hold : nil }
        switcher = released == nil ? switcher : nil
        switcher?.observe(input)
        switch sample.kind {
        case .flagsChanged where tracksRelease: switcher?.precedingFlags = sample.flags
        default: ()
        }
        let leading = released.map { hold in [InputEvent.switcherKey(acceptsPresses ? .release(hold) : .latch(hold))] } ?? []
        let pressed: SwitcherKeyEvent?
        switch sample.kind {
        case .keyDown where acceptsPresses && sample.keyCode != Key.unmappedCode:
            let mask = !functionHeld && additionalSynthesizedFnKeyCodes.contains(sample.keyCode) ? sample.modifierMask.subtracting(.function) : sample.modifierMask
            let shortcut = SystemShortcut(nativeKeyCode: sample.keyCode, modifierMask: mask, functionHeld: functionHeld)
            pressed = switcher != nil || !shortcut.modifierMask.isEmpty ? switcherPress(sample, shortcut: shortcut, in: input, binding: binding) : nil
        default: pressed = nil
        }
        switch pressed {
        case .cancel, .commit: switcher?.phase = .detached
        default: ()
        }
        return (leading + (pressed.map { key in [.switcherKey(key)] } ?? []), pressed != nil)
    }

    private mutating func switcherPress(
        _ sample: TapEventSample, shortcut: SystemShortcut, in input: SwitcherState.Input?, binding: (SystemShortcut) -> BindingLink<SystemShortcut>?
    ) -> SwitcherKeyEvent? {
        let modifiers = shortcut.modifiers
        let exact = binding(shortcut)
        let forward = SystemShortcut(keyCode: sample.keyCode, modifiers: modifiers.subtracting([.shift]))
        let open: BindingLink<SystemShortcut>? = (exact ?? (modifiers.contains(.shift) ? binding(forward) : nil)).flatMap { link in
            switch link.command {
            case .switcherOpen where !link.trigger.modifiers.isEmpty: link
            default: nil
            }
        }
        let shiftIsHold = switcher?.hold.modifiers.contains(.shift) ?? (open?.trigger.modifiers == [.shift])
        let direction: SwitcherNavigation = modifiers.contains(.shift) && !shiftIsHold ? .previous : .next
        let event: SwitcherKeyEvent?
        switch (switcher, open, sample.isAutoRepeat) {
        case (nil, let link?, false):
            let hold = SwitcherHold(bindingID: link.id, shortcut: link.trigger, beganAt: sample.timestamp)
            switcher = SwitcherKeys(hold: hold, phase: .awaiting(previousSession: input?.session), precedingFlags: sample.flags)
            event = .begin(hold: hold, binding: link, direction: direction)
        case (let active?, _, _) where active.acceptsNavigation:
            let local = SystemShortcut(keyCode: sample.keyCode, modifiers: modifiers.subtracting(active.hold.modifiers))
            let command = exact?.command ?? binding(local)?.command
            event =
                open.map { link in .cycle(hold: active.hold, binding: link, direction: direction) }
                ?? heldSwitcherKey(sample, modifiers: modifiers, hold: active.hold, binding: command, direction: direction)
        case (nil, _, _), (.some, _, _): event = nil
        }
        return event
    }

    private func heldSwitcherKey(_ sample: TapEventSample, modifiers flags: Set<Modifier>, hold: SwitcherHold, binding: WindowCommand?, direction: SwitcherNavigation) -> SwitcherKeyEvent? {
        let actions = sample.character.map { key in SystemWindowCommand.allCases.filter { action in action.switcherShortcut.key == key } } ?? []
        let action = actions.first { command in command.switcherShortcut.modifiers == flags } ?? actions.first { command in command.switcherShortcut.modifiers.union(hold.modifiers) == flags }
        return switch (binding, sample.keyCode) {
        case (.switcherMove(let step), _): .move(hold: hold, direction: step)
        case (.switcherAction(let command), _): sample.isAutoRepeat ? nil : .perform(hold: hold, command: command)
        case (nil, Key.Special.tab.codes.key): .move(hold: hold, direction: direction)
        case (nil, Key.Special.left.codes.key): .move(hold: hold, direction: .left)
        case (nil, Key.Special.right.codes.key): .move(hold: hold, direction: .right)
        case (nil, Key.Special.down.codes.key): .move(hold: hold, direction: .down)
        case (nil, Key.Special.up.codes.key): .move(hold: hold, direction: .up)
        case (nil, Key.Special.home.codes.key): .move(hold: hold, direction: .first)
        case (nil, Key.Special.end.codes.key): .move(hold: hold, direction: .last)
        case (nil, Key.Special.escape.codes.key): .cancel(hold)
        case (nil, Key.Special.return.codes.key), (nil, Key.Special.enter.codes.key): .commit(hold)
        case (nil, _) where !sample.isAutoRepeat: action.map { command in .perform(hold: hold, command: command) }
        default: nil
        }
    }

    // --- [DRAG]

    mutating func drag(_ input: DragInput, in environment: (CGPoint) -> DragEnvironmentSnapshot) -> (events: [InputEvent], swallow: Bool) {
        let configured = policy.drag
        let advanced = configured.map { drag in dragMonitor.advance(input, policy: drag, in: environment) }
        return (advanced?.events.map(InputEvent.dragHover) ?? [], advanced?.swallow ?? false)
    }

    mutating func takeLatestDragSample() -> DragSample? { dragMonitor.takeLatestSample() }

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
            switch (button, sample.kind, sample.data) {
            case (nil, .otherMouseDown, let data?): (.pressed(origin: sample.location, click: data), .began, .swallow, [])
            case (.pressed(let origin, _), .otherMouseDragged, _) where hypot(sample.location.x - origin.x, sample.location.y - origin.y) >= policy.dragThreshold: (.dragging, .changed, .swallow, [])
            case (.dragging, .otherMouseDragged, _): (.dragging, .changed, .swallow, [])
            case (.pressed(_, let click), .otherMouseUp, let data?): (nil, .cancelled, .swallow, [click, data])
            case (.pressed, .otherMouseUp, nil): (nil, .cancelled, .swallow, [])
            case (.dragging, .otherMouseUp, _): (nil, .ended, .swallow, [])
            default: (button, nil, unclaimed, [])
            }
        button = next
        return (phase.map { phase in [sample.mouseTrigger(phase)] } ?? [], routing, clicks)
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
        return suspend(at: location)
    }

    private mutating func suspend(at location: CGPoint) -> [InputEvent] {
        functionHeld = false
        return cancel(at: location)
    }

    private mutating func recordDisable(at timestamp: Duration) -> TapRouting {
        pendingEnable = false
        switch disableCascade {
        case .watching(let times):
            let recent = times.filter { time in time >= timestamp - policy.cascadeDisableWindow } + [timestamp]
            switch recent.count {
            case ..<policy.cascadeDisableLimit:
                disableCascade = .watching(recent)
                return .reenable
            default:
                disableCascade = .tripped(until: timestamp + max(EventTapPolicy.Defaults.standard.minimumCascadeRecoveryWindow, policy.cascadeDisableWindow))
                return .passThrough
            }
        case .tripped: return .passThrough
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

struct EventTapClient: Sendable {
    private static let replayMarker = Int64.random(in: 1 ... .max)
    var start:
        @Sendable (CGEventTapLocation, CGEventMask, @escaping @Sendable (CGEventType, CGEvent) -> Bool) throws(WindowControlError) -> (
            stop: @Sendable () -> Void, reenable: @Sendable () -> Void, replay: @Sendable (Data) -> Void
        )
    var isSecureInputActive: @Sendable () -> Bool = { false }

    static let live = Self(
        start: { location, mask, handler throws(WindowControlError) in
            let tap = try WindowControlError.catching(as: WindowControlError.Reason.windowServer) { () throws(WindowServerError) in
                try EventTap(location: location, eventsOfInterest: mask) { kind, event in
                    event.getIntegerValueField(.eventSourceUserData) == replayMarker || !handler(kind, event) || isSecureInputEnabled() ? event : nil
                }
            }
            return (
                stop: { tap.invalidate() }, reenable: { (isSecureInputEnabled() ? nil : tap)?.isEnabled = true },
                replay: { data in
                    switch isSecureInputEnabled() ? nil : CGEvent(withDataAllocator: nil, data: data as CFData) {
                    case let event?:
                        event.setIntegerValueField(.eventSourceUserData, value: replayMarker)
                        event.post(tap: location)
                    case nil: ()
                    }
                }
            )
        }, isSecureInputActive: isSecureInputEnabled)
}

final class EventTapRouter: Sendable {
    // --- [PROPERTIES]

    private struct Wake {
        let deadline: Duration
        let task: Task<Void, Never>
    }

    private struct State {
        var machine: TapRouterState
        var tap: (stop: @Sendable () -> Void, reenable: @Sendable () -> Void, replay: @Sendable (Data) -> Void)?
        var timer: Wake?
        var latestTapSample: TapEventSample?
    }

    private enum Delivery {
        case event(TapEventSample, source: UUID?)
        case native(CGEventType, CGEvent, source: UUID)
        case wake(at: Duration, source: UUID)

        func sample(in machine: TapRouterState, secureInputActive: Bool) -> TapEventSample? {
            switch self {
            case .event(let sample, let source) where source == nil || source == machine.id: sample
            case .native(let kind, let event, let source) where source == machine.id:
                secureInputActive ? TapEventSample(kind: kind, location: machine.pointer, timestamp: .seconds(ProcessInfo.processInfo.systemUptime)) : TapEventSample(kind, event)
            case .wake(let deadline, let source) where source == machine.id && deadline == machine.deadline: TapEventSample(kind: .null, location: machine.pointer, timestamp: deadline)
            case .event, .native, .wake: nil
            }
        }
    }

    private let client: EventTapClient
    private let broadcast: Broadcast<InputEvent>
    private let environment: @Sendable (CGPoint) -> DragEnvironmentSnapshot
    private let isModalLayerActive: @Sendable () -> Bool
    private let switcherBinding: @Sendable (SystemShortcut) -> BindingLink<SystemShortcut>?
    private let switcherInput: @Sendable () -> SwitcherState.Input?
    private let switcherInputEnabled: @Sendable () -> Bool
    private let secureInputChanged: @Sendable (Bool) -> Void
    private let clock: any Clock<Duration>
    private let state: Mutex<State>

    var isRunning: Bool { state.withLock { current in current.tap != nil } }
    var isCascadeTripped: Bool { state.withLock { current in current.machine.isCascadeTripped } }
    var admitsHeldInput: Bool { switcherInputEnabled() && state.withLock { current in current.tap != nil && !current.machine.isCascadeTripped && !client.isSecureInputActive() } }
    func capturedKey(_ code: CGKeyCode) -> Bool {
        state.withLock { current in current.tap != nil && !current.machine.isCascadeTripped && !client.isSecureInputActive() && current.machine.capturedKey(code) }
    }
    var isDragging: Bool { state.withLock { current in current.machine.dragMonitor.isDragging } }
    var dropZone: DropZone? { state.withLock { current in current.machine.dragMonitor.dropZone } }
    var latestTapSample: TapEventSample? { state.withLock(\.latestTapSample) }
    var latestDragSample: DragSample? { state.withLock { current in current.machine.dragMonitor.latestSample } }

    func takeLatestTapSample() -> TapEventSample? { state.withLock { current in current.latestTapSample.take() } }
    func takeLatestDragSample() -> DragSample? { state.withLock { current in current.machine.takeLatestDragSample() } }

    // --- [LIFECYCLE]

    init(
        broadcast: Broadcast<InputEvent>, policy: EventTapPolicy = .default, environment: @escaping @Sendable (CGPoint) -> DragEnvironmentSnapshot = { _ in DragEnvironmentSnapshot() },
        isModalLayerActive: @escaping @Sendable () -> Bool = { false }, switcherBinding: @escaping @Sendable (SystemShortcut) -> BindingLink<SystemShortcut>? = { _ in nil },
        switcherInput: @escaping @Sendable () -> SwitcherState.Input? = { nil }, switcherInputEnabled: @escaping @Sendable () -> Bool = { true },
        secureInputChanged: @escaping @Sendable (Bool) -> Void = { _ in }, clock: any Clock<Duration> = ContinuousClock(), client: EventTapClient = .live
    ) {
        self.client = client
        self.broadcast = broadcast
        self.environment = environment
        self.isModalLayerActive = isModalLayerActive
        self.switcherBinding = switcherBinding
        self.switcherInput = switcherInput
        self.switcherInputEnabled = switcherInputEnabled
        self.secureInputChanged = secureInputChanged
        self.clock = clock
        state = Mutex(State(machine: TapRouterState(policy: policy)))
    }

    deinit { stop() }

    func start(policy: EventTapPolicy? = nil) throws(WindowControlError) {
        try install(policy ?? state.withLock { $0.machine.policy })
        refreshAdmission()
    }

    func stop() {
        let retired = state.withLock { current -> (stop: (@Sendable () -> Void)?, replay: (@Sendable (Data) -> Void)?, packets: [Data])? in
            switch (current.tap, current.timer) {
            case (nil, nil): return nil
            default:
                let nextID = UUID()
                current.machine.retire(in: environment).forEach(broadcast.yield)
                let packets = current.machine.retireSystemGestures()
                let next = TapRouterState(policy: current.machine.policy, id: nextID, retiring: current.machine, preserveCaptures: false)
                let former = exchange(&current, with: State(machine: next, tap: nil, latestTapSample: current.latestTapSample))
                former.timer?.task.cancel()
                return (former.tap?.stop, former.tap?.replay, packets)
            }
        }
        retired?.packets.forEach { packet in retired?.replay?(packet) }
        retired?.stop?()
    }

    private func install(_ policy: EventTapPolicy) throws(WindowControlError) {
        let retired = try state.withLock { current throws(WindowControlError) -> (stop: (@Sendable () -> Void)?, replay: (@Sendable (Data) -> Void)?, packets: [Data])? in
            switch policy {
            case current.machine.policy where current.tap != nil: return nil
            default:
                let nextID = UUID()
                let tap = try client.start(policy.tapLocation, policy.eventMask(keeping: current.machine.capturedButtons)) { [weak self] kind, event in
                    self?.route(.native(kind, event, source: nextID)) == .swallow
                }
                current.machine.retire(in: environment).forEach(broadcast.yield)
                let packets = current.machine.retireSystemGestures()
                let next = TapRouterState(policy: policy, id: nextID, retiring: current.machine, preserveCaptures: true)
                let former = exchange(&current, with: State(machine: next, tap: tap, latestTapSample: current.latestTapSample))
                former.timer?.task.cancel()
                return (former.tap?.stop, former.tap?.replay, packets)
            }
        }
        retired?.packets.forEach { packet in retired?.replay?(packet) }
        retired?.stop?()
    }

    func rearm() { refreshAdmission(preparing: { machine in machine.rearm() }) }

    func refreshAdmission() { refreshAdmission(preparing: nil) }

    private func refreshAdmission(preparing prepare: ((inout TapRouterState) -> Void)?) {
        let reenable = state.withLock { current in
            prepare?(&current.machine)
            let previous = current.machine.secureInputActive
            let events = current.machine.updateAdmission(
                secureInputActive: client.isSecureInputActive(), modalLayerActive: isModalLayerActive(), switcherInput: switcherInput(), at: nil, in: environment)
            publishSecureInputChange(in: &current, previous: previous)
            events.forEach(broadcast.yield)
            let now = Duration.seconds(ProcessInfo.processInfo.systemUptime)
            let leavingSecureInput = previous && !current.machine.secureInputActive && !current.machine.isCascadeTripped
            let reenable = current.machine.takePendingEnable(at: now) || leavingSecureInput
            reschedule(&current, at: now)
            return reenable ? current.tap?.reenable : nil
        }
        reenable?()
    }

    func cancelSwitcher() { state.withLock { current in current.machine.cancelSwitcher().forEach(broadcast.yield) } }

    func recordAppGesture(_ gesture: TrackpadGestureEvent) {
        let effect = state.withLock { current in
            let now = Duration.seconds(ProcessInfo.processInfo.systemUptime)
            return (client.isSecureInputActive() || current.machine.secureInputActive ? nil : current.tap).map { tap in
                let packets = current.machine.recordAppGesture(gesture, at: now)
                reschedule(&current, at: now)
                return (replay: tap.replay, packets: packets)
            }
        }
        effect?.packets.forEach { packet in effect?.replay(packet) }
    }

    // --- [ROUTING]

    func drag(_ input: DragInput) { state.withLock { current in current.machine.drag(input, in: environment).events.forEach(broadcast.yield) } }

    @discardableResult func route(_ sample: TapEventSample, from source: UUID? = nil) -> TapRouting { route(.event(sample, source: source)) }

    @discardableResult private func route(_ delivery: Delivery) -> TapRouting {
        let effects = state.withLock { current in
            let secureInputActive = client.isSecureInputActive()
            return delivery.sample(in: current.machine, secureInputActive: secureInputActive).map { sample in
                let now =
                    switch delivery {
                    case .native: Duration.seconds(ProcessInfo.processInfo.systemUptime)
                    case .event, .wake: sample.timestamp
                    }
                let previous = current.machine.secureInputActive
                let step = current.machine.step(
                    sample, secureInputActive: secureInputActive, modalLayerActive: isModalLayerActive(), at: now, switcherInputEnabled: switcherInputEnabled(), switcherInput: switcherInput(),
                    switcherBinding: switcherBinding, in: environment)
                switch (secureInputActive, delivery) {
                case (false, .event), (false, .native): current.latestTapSample = sample
                default: ()
                }
                publishSecureInputChange(in: &current, previous: previous)
                step.events.forEach(broadcast.yield)
                let reenable = current.machine.takePendingEnable(at: sample.timestamp) || step.routing == .reenable
                reschedule(&current, at: now)
                return (routing: step.routing, reenable: reenable ? current.tap?.reenable : nil, replay: current.tap?.replay, eventsToReplay: step.replay)
            }
        }
        effects?.reenable?()
        effects?.eventsToReplay.forEach { event in effects?.replay?(event) }
        return effects?.routing ?? .passThrough
    }

    private func publishSecureInputChange(in current: inout State, previous: Bool) {
        let enabled = current.machine.secureInputActive
        switch (enabled, previous) {
        case (true, false):
            current.latestTapSample = nil
            secureInputChanged(true)
        case (false, true): secureInputChanged(false)
        default: ()
        }
    }

    private func reschedule(_ current: inout State, at timestamp: Duration) {
        switch current.machine.deadline {
        case current.timer?.deadline: ()
        case let deadline:
            let source = current.machine.id
            let wake = deadline.map { deadline in
                Wake(
                    deadline: deadline,
                    task: Task { [weak self, clock] in
                        switch await Result(catching: { try await clock.sleep(for: deadline - timestamp) }) {
                        case .success: self?.route(.wake(at: deadline, source: source))
                        case .failure: ()
                        }
                    })
            }
            exchange(&current.timer, with: wake)?.task.cancel()
        }
    }
}
