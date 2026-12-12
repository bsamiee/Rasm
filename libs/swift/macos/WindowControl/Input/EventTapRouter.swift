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
private let additionalSynthesizedFnKeyCodes: Set<CGKeyCode> = [0xA0, 0xB0, 0xB1, 0xB2]

// --- [MODELS] --------------------------------------------------------------------------

public struct EventTapPolicy: Codable, Equatable, Sendable {
    // --- [SETTINGS]

    public static let `default` = Self()
    public static let maxDoubleTapInterval: Duration = .milliseconds(400)

    var location = CGEventTapLocation.cgSessionEventTap.rawValue
    public var tapLocation: CGEventTapLocation {
        get { CGEventTapLocation(rawValue: location) ?? .cgSessionEventTap }
        set { location = newValue.rawValue }
    }
    public var triggerModifier: Modifier? = .function
    public var triggerButton: Int64? = Int64(MouseButton.center.rawValue)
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
    var subtype: Int64 = 0
    var timestamp = Duration.zero
    var data: Data?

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
        self.init(
            kind: kind, location: event.location, delta: CGVector(dx: event.getDoubleValueField(.mouseEventDeltaX), dy: event.getDoubleValueField(.mouseEventDeltaY)), keyCode: keyCode,
            character: kind == .keyDown && event.flags.contains(.maskCommand) ? NSEvent(cgEvent: event)?.charactersIgnoringModifiers?.lowercased().first : nil,
            isAutoRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0, buttonNumber: event.getIntegerValueField(.mouseEventButtonNumber), flags: event.flags,
            subtype: kind == CGEventType.dockControl ? CGEventField.compoundSubtype.map(event.getIntegerValueField) ?? 0 : 0, timestamp: timestamp,
            data: replayableKinds.contains(kind) ? event.data.map { data in data as Data } : nil)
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

    private struct SwitcherKeys: Sendable {
        enum Phase: Sendable { case awaiting(previousSession: UInt64?), presented, detached }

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
    private var held: [(data: Data, at: Duration)] = []
    private var appGesture: ClosedRange<Duration>?
    private var recentDisables: [Duration]? = []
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

    var isCascadeTripped: Bool { recentDisables == nil }
    private var isTriggered: Bool { modifier.is(\.held) || button != nil }

    fileprivate var deadline: Duration? {
        let trigger: Duration? =
            switch modifier {
            case .pending(_, _, _, let deadline): deadline
            case .held(_, let deadline): deadline
            case .released, .blockedUntilRelease: nil
            }
        return [trigger, held.first.map { gesture in gesture.at + policy.systemGestureHoldDuration }].compactMap(\.self).min()
    }

    // --- [TRANSITIONS]

    mutating func retire(in environment: (CGPoint) -> DragEnvironmentSnapshot) -> [InputEvent] { cancelSwitcher() + suspend(at: pointer) + drag(.cancel, in: environment).events }

    mutating func rearm() { (recentDisables, pendingEnable) = ([], true) }

    mutating func takePendingEnable() -> Bool { secureInputActive ? false : exchange(&pendingEnable, with: false) }

    mutating func recordAppGesture(at timestamp: Duration) {
        let hold = max(.zero, policy.systemGestureHoldDuration)
        let window = (timestamp - hold)...(timestamp + hold)
        (appGesture, held) = (window, held.filter { gesture in !window.contains(gesture.at) })
    }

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
            (modifier, appGesture) = (.released(lastAt: nil), nil)
            return events
        case (false, true): return (switcherInput == nil ? cancelSwitcher() : []) + cancel(at: point) + drag(.cancel, in: environment).events
        case (false, false): return []
        }
    }

    mutating func step(
        _ sample: TapEventSample, secureInputActive: Bool, modalLayerActive: Bool, switcherInputEnabled: Bool = true, switcherInput: SwitcherState.Input? = nil,
        switcherBinding: (SystemShortcut) -> BindingLink<SystemShortcut>? = { _ in nil }, in environment: (CGPoint) -> DragEnvironmentSnapshot
    ) -> (events: [InputEvent], routing: TapRouting, replay: [Data]) {
        let transitions = updateAdmission(secureInputActive: secureInputActive, modalLayerActive: modalLayerActive, switcherInput: switcherInput, at: sample.location, in: environment)
        switch secureInputActive {
        case true:
            pendingEnable = pendingEnable || (sample.isDisableNotice && !isCascadeTripped)
            return (transitions, .passThrough, [])
        case false:
            let (events, routing, replay) = routeAdmitted(sample, switcherInputEnabled: switcherInputEnabled, switcherInput: switcherInput, switcherBinding: switcherBinding, in: environment)
            return (transitions + events, routing, replay)
        }
    }

    private mutating func routeAdmitted(
        _ sample: TapEventSample, switcherInputEnabled: Bool, switcherInput: SwitcherState.Input?, switcherBinding: (SystemShortcut) -> BindingLink<SystemShortcut>?,
        in environment: (CGPoint) -> DragEnvironmentSnapshot
    ) -> (events: [InputEvent], routing: TapRouting, replay: [Data]) {
        let (trigger, dragPolicy) = (policy.triggerModifier, policy.drag)
        let mouseButton = sample.mouseButton
        switch (sample.kind, mouseButton) {
        case (.keyDown, _) where !sample.isAutoRepeat: capturedKeys.remove(sample.keyCode)
        case let (.leftMouseDown, button?), let (.otherMouseDown, button?): capturedButtons.remove(button)
        default: break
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
        case .tapDisabledByTimeout, .tapDisabledByUserInput: break
        default: pointer = sample.location
        }
        let due = isBlocked ? [] : elapse(to: sample)
        let (events, routing, clicks): ([InputEvent], TapRouting, [Data]) =
            switch sample.kind {
            case .tapDisabledByTimeout, .tapDisabledByUserInput: (suspend(at: pointer), recordDisable(at: sample.timestamp), [])
            case _ where consumesKey: (cancel(at: sample.location), .swallow, [])
            case _ where isBlocked: (cancel(at: sample.location), unclaimed, [])
            case .flagsChanged where trigger != .function || !sample.synthesizesFunctionModifier: (trigger.map { trackModifier($0, in: sample) } ?? [], unclaimed, [])
            case .mouseMoved where policy.trackPointerMovement: ([.pointerMoved(location: sample.location, timestamp: sample.timestamp)], unclaimed, [])
            case .leftMouseDown where isTriggered: ([sample.mouseTrigger(.began)], .swallow, [])
            case .otherMouseDown where isTriggerButton, .otherMouseDragged where isTriggerButton, .otherMouseUp where isTriggerButton: trackButton(sample, unclaimed: unclaimed)
            case .keyDown where policy.bypassTriggerKey && modifier.is(\.pending): (enter(.blockedUntilRelease), unclaimed, [])
            case .keyDown where isEscape && isTriggered: (cancel(at: sample.location), .swallow, [])
            case .keyDown where policy.interceptKeyChordsWhileTriggered && isTriggered && sample.keyCode != Key.unmappedCode:
                (sample.isAutoRepeat ? [] : [.keyChord(SystemShortcut(keyCode: sample.keyCode, modifierMask: sample.modifierMask))], .swallow, [])
            case _ where policy.systemGestureHoldDuration > .zero && sample.kind == CGEventType.dockControl && dockControlSubtypes.contains(sample.subtype): ([], hold(sample), [])
            default: ([], unclaimed, [])
            }
        switch (modifier, trigger, sample.kind) {
        case let (.blockedUntilRelease, trigger?, .flagsChanged) where (trigger != .function || !sample.synthesizesFunctionModifier) && !sample.flags.contains(trigger.key.logicalFlag):
            modifier = .released(lastAt: nil)
        default: break
        }
        let dragged = drag(isBlocked || isTriggered || isEscape ? .cancel : .tap(sample), in: environment)
        let disposition: TapRouting = dragged.swallow ? .swallow : routing
        switch (disposition, sample.kind, mouseButton) {
        case (.swallow, .keyDown, _): capturedKeys.insert(sample.keyCode)
        case let (.swallow, .leftMouseDown, button?), let (.swallow, .otherMouseDown, button?): capturedButtons.insert(button)
        default: break
        }
        let released = release(at: sample.timestamp)
        return (due + events + dragged.events + keyboardEvents, disposition, clicks + released)
    }

    // --- [SWITCHER]

    mutating func cancelSwitcher() -> [InputEvent] { switcher.take().map { tracked in [.switcherKey(.cancel(tracked.hold))] } ?? [] }

    private mutating func routeSwitcher(
        _ sample: TapEventSample, in input: SwitcherState.Input?, acceptsPresses: Bool, binding: (SystemShortcut) -> BindingLink<SystemShortcut>?
    ) -> (events: [InputEvent], consumesKey: Bool) {
        let modifiers = sample.modifierMask.modifiers
        switch sample.kind {
        case .flagsChanged where !sample.synthesizesFunctionModifier: functionHeld = modifiers.contains(.function)
        default: break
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
        default: break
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
        default: break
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
        return suspend(at: location)
    }

    private mutating func suspend(at location: CGPoint) -> [InputEvent] {
        held = []
        functionHeld = false
        return cancel(at: location)
    }

    private mutating func recordDisable(at timestamp: Duration) -> TapRouting {
        let recent = recentDisables.map { times in times.filter { time in time >= timestamp - policy.cascadeDisableWindow } + [timestamp] }
        recentDisables = recent.flatMap { times in times.count < policy.cascadeDisableLimit ? times : nil }
        pendingEnable = false
        return isCascadeTripped ? .passThrough : .reenable
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

struct EventTapClient: Sendable {
    private static let replayMarker = Int64.random(in: 1 ... .max)
    var start:
        @Sendable (CGEventTapLocation, CGEventMask, @escaping @Sendable (CGEventType, CGEvent) -> Bool) throws(DomainError<DesktopInputReason>) -> (
            stop: @Sendable () -> Void, reenable: @Sendable () -> Void, replay: @Sendable (Data) -> Void
        )
    var isSecureInputActive: @Sendable () -> Bool = { false }

    static let live = Self(
        start: { location, mask, handler throws(DomainError<DesktopInputReason>) in
            let tap = try DomainError<DesktopInputReason>.catching(as: DesktopInputReason.windowServer) { () throws(DomainError<WindowServerReason>) in
                try EventTap(location: location, eventsOfInterest: mask, thread: DedicatedRunLoopThread(name: String(describing: EventTapRouter.self), qualityOfService: .userInteractive)) {
                    kind, event in event.getIntegerValueField(.eventSourceUserData) == replayMarker || !handler(kind, event) || isSecureInputEnabled() ? event : nil
                }
            }
            return (
                stop: { tap.invalidate() },
                reenable: {
                    switch isSecureInputEnabled() {
                    case false: tap.isEnabled = true
                    case true: break
                    }
                },
                replay: { data in
                    _ = (isSecureInputEnabled() ? nil : CGEvent(withDataAllocator: nil, data: data as CFData)).map { event in
                        event.setIntegerValueField(.eventSourceUserData, value: replayMarker)
                        event.post(tap: location)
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

    func start(policy: EventTapPolicy? = nil) throws(DomainError<DesktopInputReason>) {
        try install(policy ?? state.withLock { $0.machine.policy })
        refreshAdmission()
    }

    func stop() { try? install(nil) }

    private func install(_ policy: EventTapPolicy?) throws(DomainError<DesktopInputReason>) {
        let retired = try state.withLock { current throws(DomainError<DesktopInputReason>) -> (@Sendable () -> Void)? in
            switch policy {
            case current.machine.policy where current.tap != nil: return nil
            case nil where current.tap == nil && current.timer == nil: return nil
            default:
                let nextID = UUID()
                let tap = try policy.map { pending throws(DomainError<DesktopInputReason>) in
                    try client.start(pending.tapLocation, pending.eventMask(keeping: current.machine.capturedButtons)) { [weak self] kind, event in
                        self?.route(.native(kind, event, source: nextID)) == .swallow
                    }
                }
                current.machine.retire(in: environment).forEach(broadcast.yield)
                let next = TapRouterState(policy: policy ?? current.machine.policy, id: nextID, retiring: current.machine, preserveCaptures: tap != nil)
                let former = exchange(&current, with: State(machine: next, tap: tap, latestTapSample: current.latestTapSample))
                former.timer?.task.cancel()
                return former.tap?.stop
            }
        }
        retired?()
    }

    func rearm() { refreshAdmission(rearming: true) }

    func refreshAdmission() { refreshAdmission(rearming: false) }

    private func refreshAdmission(rearming: Bool) {
        let reenable = state.withLock { current in
            switch rearming {
            case true: current.machine.rearm()
            case false: break
            }
            let previous = current.machine.secureInputActive
            let events = current.machine.updateAdmission(
                secureInputActive: client.isSecureInputActive(), modalLayerActive: isModalLayerActive(), switcherInput: switcherInput(), at: nil, in: environment)
            publishSecureInputChange(in: &current, previous: previous)
            events.forEach(broadcast.yield)
            reschedule(&current, at: .seconds(ProcessInfo.processInfo.systemUptime))
            return current.machine.takePendingEnable() ? current.tap?.reenable : nil
        }
        reenable?()
    }

    func cancelSwitcher() { state.withLock { current in current.machine.cancelSwitcher().forEach(broadcast.yield) } }

    func recordAppGesture(at timestamp: Duration) {
        state.withLock { current in
            current.machine.recordAppGesture(at: timestamp)
            reschedule(&current, at: timestamp)
        }
    }

    // --- [ROUTING]

    func drag(_ input: DragInput) { state.withLock { current in current.machine.drag(input, in: environment).events.forEach(broadcast.yield) } }

    @discardableResult func route(_ sample: TapEventSample, from source: UUID? = nil) -> TapRouting { route(.event(sample, source: source)) }

    @discardableResult private func route(_ delivery: Delivery) -> TapRouting {
        let effects = state.withLock { current in
            let secureInputActive = client.isSecureInputActive()
            return delivery.sample(in: current.machine, secureInputActive: secureInputActive).map { sample in
                let previous = current.machine.secureInputActive
                let step = current.machine.step(
                    sample, secureInputActive: secureInputActive, modalLayerActive: isModalLayerActive(), switcherInputEnabled: switcherInputEnabled(), switcherInput: switcherInput(),
                    switcherBinding: switcherBinding, in: environment)
                switch (secureInputActive, delivery) {
                case (false, .event), (false, .native): current.latestTapSample = sample
                default: break
                }
                publishSecureInputChange(in: &current, previous: previous)
                reschedule(&current, at: sample.timestamp)
                step.events.forEach(broadcast.yield)
                let reenable = step.routing == .reenable || current.machine.takePendingEnable()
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
        default: break
        }
    }

    private func reschedule(_ current: inout State, at timestamp: Duration) {
        switch current.machine.deadline {
        case current.timer?.deadline: break
        case let deadline:
            let source = current.machine.id
            let wake = deadline.map { deadline in
                Wake(
                    deadline: deadline,
                    task: Task { [weak self, clock] in
                        do {
                            try await clock.sleep(for: deadline - timestamp)
                            self?.route(.wake(at: deadline, source: source))
                        } catch {}
                    })
            }
            exchange(&current.timer, with: wake)?.task.cancel()
        }
    }
}
