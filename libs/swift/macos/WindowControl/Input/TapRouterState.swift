internal import Algorithms
internal import AppKit
internal import CoreGraphics
internal import DequeModule
internal import Desktop
internal import Foundation
internal import Keyboard
internal import OrderedCollections
internal import Pointer
internal import Trackpad

// --- [TYPES] ---------------------------------------------------------------------------

struct TapRouterState: Sendable {
    private struct Trigger: Sendable {
        enum Phase: Equatable, Sendable {
            case pending(until: Duration)
            case held(until: Duration?)
            case latched(selecting: Bool)
        }

        let invocation: UUID
        let button: MouseButton?
        let origin: CGPoint
        let modifiers: Set<Modifier>
        let beganAt: Duration
        var isDoubleTap = false
        var target: WindowSnapshot?
        var phase: Phase
        var click: Data?
        var travelled = false

        var isLatched: Bool {
            switch phase {
            case .latched: true
            case .pending, .held: false
            }
        }

        func events(_ action: RadialInput.Action, at location: CGPoint, holding modifiers: Set<Modifier>? = nil) -> [InputEvent] {
            switch phase {
            case .pending: []
            case .held, .latched: [event(action, at: location, holding: modifiers)]
            }
        }

        func event(_ action: RadialInput.Action, at location: CGPoint, holding modifiers: Set<Modifier>? = nil) -> InputEvent {
            .radial(RadialInput(invocation: invocation, action: action, location: location, modifiers: modifiers ?? self.modifiers))
        }
    }

    private enum KeyClaim: Sendable {
        case consumed
        case navigate(SwitcherHold, SwitcherNavigation)
        case cycle(SwitcherHold, Int, SwitcherNavigation)
        case step(RadialInput)

        init(_ event: InputEvent?) {
            self =
                switch event {
                case .switcher(.began(let hold, let direction)): hold.link.openedSlot.map { slot in .cycle(hold, slot, direction) } ?? .consumed
                case .switcher(.acted(.cycle(let slot, let direction), .keys(let hold))): .cycle(hold, slot, direction)
                case .switcher(.acted(.navigate(let direction), .keys(let hold))): .navigate(hold, direction)
                case .radial(let input) where input.action == .step(.forward) || input.action == .step(.reverse): .step(input)
                default: .consumed
                }
        }
    }

    private struct SwitcherKeys: Sendable {
        enum Phase: Equatable, Sendable {
            case awaiting(previousSession: UInt64?)
            case presented
            case detached
        }

        let hold: SwitcherHold
        var phase: Phase
        let openingSides: [CGEventFlags]
        var releaseCheck: Duration?

        mutating func adopt(_ next: TapContext) {
            let input = next.desktop.switcher
            phase =
                switch phase {
                case .detached: .detached
                case _ where input?.hold == hold: .presented
                case .awaiting(let session) where input?.session == session: phase
                case .awaiting, .presented: .detached
                }
            releaseCheck = next.secureInputActive ? releaseCheck : nil
        }

        func isReleased(in sample: TapEventSample) -> Bool {
            let held = hold.modifiers
            switch sample.kind {
            case .keyDown, .keyUp: return !held.contains(.function) && !sample.modifiers.isSuperset(of: held)
            case .flagsChanged where sample.reportsChange(of: .function) || !held.contains(.function):
                return !sample.modifiers.isSuperset(of: held) || openingSides.contains { original in original.isDisjoint(with: sample.flags) }
            default: return false
            }
        }

        func events(for action: SwitcherEvent.Action) -> [InputEvent] { phase == .detached ? [] : [.switcher(.acted(action, from: .keys(hold)))] }
    }

    private(set) var id: UUID
    private(set) var policy: EventTapPolicy
    private(set) var context: TapContext
    private(set) var pointer = CGPoint.zero
    var replay = TapReplay()
    private var dragMonitor = DragMonitor()
    private var trigger: Trigger?
    private var releasedAt: Duration?
    private var isBlocked = false
    private var systemGestures: SystemGestureHandoff
    private var holds = HoldMeter()
    private var physical = PhysicalKeys()
    private var capturedKeys: [CGKeyCode: KeyClaim] = [:]
    private var capturedButtons: Set<MouseButton> = []
    private var switcher: SwitcherKeys?
    private var pendingEnable = false

    init(policy: EventTapPolicy, context: TapContext = TapContext(), id: UUID = UUID()) {
        var policy = policy
        policy.clamp()
        (self.id, self.policy, self.context, systemGestures) = (id, policy, context, SystemGestureHandoff(holding: policy.systemGestureHoldDuration))
    }

    var isCutOff: Bool { holds.recovery != nil }
    var admitsKeys: Bool { !isCutOff && !context.secureInputActive }
    var isCovered: Bool { !admitsKeys || context.missionControlActive || context.desktop.modalLayerActive }
    private var admitsSwitcher: Bool { !isCutOff && !context.missionControlActive && (!context.desktop.modalLayerActive || context.desktop.switcher != nil) }
    var tracksPointer: Bool { trigger.map { active in active.button == nil || active.isLatched } == true }

    var deadline: Duration? {
        let triggered: Duration? =
            switch trigger?.phase {
            case .pending(let deadline): deadline
            case .held(let deadline): deadline
            case .latched, nil: nil
            }
        let recovery = context.secureInputActive ? nil : holds.recovery
        let rest = policy.drag.flatMap(dragMonitor.restDeadline)
        return [triggered, switcher?.releaseCheck, systemGestures.deadline, rest, recovery, replay.deadline].lazy.compactMap(\.self).min()
    }

    // --- [ADMISSION] -------------------------------------------------------------------

    func captured(_ control: TapFilters.Control) -> Bool {
        switch control {
        case .key(let code): capturedKey(code)
        case .button(let button): capturedButtons.contains(button) || replay.buttons.contains(button)
        }
    }

    func owns(_ control: TapFilters.Control, during phase: MouseButton.Phase) -> Bool { captured(control) || phase == .up && control == .button(.left) && dragMonitor.isTracking }

    var ownsFlags: Bool { switcher != nil || trigger != nil && trigger?.button == nil || isBlocked }

    func owns(_ swipe: DockSwipe, at now: Duration) -> Bool { systemGestures.owns(swipe, at: now) }

    mutating func adopt(_ next: TapContext) -> [InputEvent] {
        let previous = exchange(&context, with: next)
        let isSecured = next.secureInputActive && !previous.secureInputActive
        let isNewlyCovered = next.desktop.modalLayerActive && !previous.desktop.modalLayerActive || next.missionControlActive && !previous.missionControlActive
        pendingEnable = pendingEnable || previous.secureInputActive && !next.secureInputActive
        switcher?.adopt(next)
        systemGestures.retire(previous.gestureSenders, replacedBy: next.gestureSenders, replay: &replay)
        replay.withdraw { request in next.desktop.projection.windows[request.window.id].map(request.window.matches) != true }
        let closed = trigger.map { active in
            previous.desktop.projection.radialInvocation == active.invocation
                && (next.desktop.projection.radialInvocation != active.invocation || previous.desktop.isLatched && !next.desktop.isLatched)
        }
        return isSecured || isNewlyCovered
            ? interrupt(releasingKeys: isSecured, returningClicks: true, keepingSwitcher: !isSecured && !next.missionControlActive && next.desktop.switcher != nil)
            : (closed == true ? cancelTrigger(at: pointer) : []) + (dragMonitor.isTracking && next.dragTargets != previous.dragTargets ? drag(.refresh(at: nil)).events : [])
    }

    mutating func replace(id: UUID, policy: EventTapPolicy, origin: InstalledTap?, preservingCaptures: Bool, modifiers: NSEvent.ModifierFlags) -> [InputEvent] {
        let isSameTrigger = (self.policy.triggerModifier, self.policy.triggerButton) == (policy.triggerModifier, policy.triggerButton)
        let events = interrupt(releasingKeys: !preservingCaptures, returningClicks: preservingCaptures, keepingLatch: preservingCaptures && isSameTrigger)
        (self.id, self.policy, replay.origin, pendingEnable) = (id, policy, origin, false)
        systemGestures = SystemGestureHandoff(holding: policy.systemGestureHoldDuration)
        physical = preservingCaptures ? physical : PhysicalKeys(modifiers: modifiers)
        (isBlocked, releasedAt) = preservingCaptures && isSameTrigger ? (isBlocked, releasedAt) : (false, nil)
        return events
    }

    mutating func interrupt(releasingKeys: Bool = true, returningClicks: Bool = false, keepingSwitcher: Bool = false, keepingLatch: Bool = false) -> [InputEvent] {
        physical = releasingKeys ? PhysicalKeys() : physical
        capturedKeys = releasingKeys ? [:] : capturedKeys
        capturedButtons = releasingKeys ? [] : capturedButtons
        switch (trigger?.button, trigger?.click) {
        case (let button?, let click?) where returningClicks:
            capturedButtons.remove(button)
            replay.replay(click, for: button, releasedBy: nil)
        default: break
        }
        let cancelled = (keepingSwitcher ? [] : cancelSwitcher()) + (keepingLatch && trigger?.isLatched == true ? [] : cancelTrigger(at: pointer))
        systemGestures.interrupt(submitting: !context.secureInputActive, replay: &replay)
        replay.interrupt()
        isBlocked = !releasingKeys && isBlocked
        releasedAt = releasingKeys ? nil : releasedAt
        return cancelled + drag(.cancel(nil), returningClick: returningClicks).events
    }

    private mutating func cancelButtons(_ sample: TapEventSample) -> [InputEvent] {
        capturedButtons.removeAll(keepingCapacity: true)
        replay.cancelButtons()
        let cancelled: [InputEvent] =
            switch trigger?.phase {
            case .latched(selecting: true): cancelTrigger(at: sample.location)
            default: trigger?.button == nil ? [] : cancelTrigger(at: sample.location)
            }
        return cancelled + drag(.cancel(sample), returningClick: false).events
    }

    // --- [HOLDS] -----------------------------------------------------------------------

    mutating func recordHold(_ length: Duration, at now: Duration, penalty: Bool = false) -> [InputEvent] {
        holds.record(length, at: now, policy: policy, penalty: penalty).map { until in [.eventTapCutOff(until: until)] + interrupt(releasingKeys: true) } ?? []
    }

    mutating func takeRecovery(at now: Duration) -> (enables: Bool, events: [InputEvent]) {
        let restored = !context.secureInputActive && holds.recover(at: now)
        let enables = admitsKeys && exchange(&pendingEnable, with: false)
        return (restored || enables, restored ? [.eventTapRestored] : [])
    }

    mutating func expire(at now: Duration) {
        replay.expire(at: now)
        systemGestures.expire(at: now, replay: &replay)
    }

    mutating func record(_ gesture: TrackpadGestureEvent, isClaimable: Bool, at now: Duration) {
        expire(at: now)
        let sender = gesture.session.sender.flatMap { sender in sender.registrationID == gesture.session.registrationID && context.gestureSenders[sender.id] == sender ? sender.id : nil }
        let isAdmitted = gesture.phase != .began || isClaimable && !isCovered && systemGestures.interval > .zero
        switch sender {
        case let sender? where sender != 0 && isAdmitted: systemGestures.record(gesture, from: sender, at: now, replay: &replay)
        default: ()
        }
    }

    // --- [ROUTING] ---------------------------------------------------------------------

    mutating func step(
        _ input: TapEventSample, at now: Duration, acceptsHeldKeys: Bool = true, claim: (GestureSender) -> GestureClaim? = { _ in nil }, copying: () -> Data? = { nil }
    ) -> (events: [InputEvent], routing: TapRouting) {
        var sample = input
        expire(at: now)
        let awaitedClick = dragMonitor.pendingClick ? .left : trigger?.click.flatMap { _ in trigger?.button }
        sample.data = input.data ?? (awaitedClick.map { button in input.buttonChange == .button(button, .up) } == true ? copying() : nil)
        let data = sample.data
        func copy() -> Data? { data ?? copying() }
        let suspended = acceptsHeldKeys ? [] : suspendKeyboard(in: sample)
        let result: (events: [InputEvent], routing: TapRouting)
        switch sample.kind {
        case _ where sample.buttonChange == .cancelled: result = (cancelButtons(sample), .passThrough)
        case _ where replay.follow(sample, copying: copy): result = (dragMonitor.isTracking ? drag(.tap(sample)).events : [], .swallow)
        case _ where isCutOff: result = ([], .passThrough)
        case _ where sample.kind.isDisableNotice:
            pendingEnable = true
            result = (interrupt(releasingKeys: true) + recordHold(policy.holdLimit * policy.disablePenaltyFraction, at: sample.timestamp, penalty: true), .passThrough)
        case .flagsChanged where context.secureInputActive: result = (routeSwitcher(sample, pressing: nil, acceptsPresses: acceptsHeldKeys).events, .passThrough)
        case _ where context.secureInputActive: result = ([], .passThrough)
        case .null:
            let isRested = policy.drag.flatMap(dragMonitor.restDeadline).map { $0 <= now } == true
            result = (elapse(to: sample) + (isRested ? drag(.refresh(at: now)).events : []), .passThrough)
        default: result = route(sample, at: now, acceptsHeldKeys: acceptsHeldKeys, claim: claim, copying: copy)
        }
        return (suspended + result.events, result.routing)
    }

    private mutating func route(
        _ sample: TapEventSample, at now: Duration, acceptsHeldKeys: Bool, claim: (GestureSender) -> GestureClaim?, copying: () -> Data?
    ) -> (events: [InputEvent], routing: TapRouting) {
        let key = updateKeys(sample)
        let keyboard = routeSwitcher(sample, pressing: key.press, acceptsPresses: acceptsHeldKeys && admitsSwitcher)
        let isCovered = isCovered || switcher != nil || keyboard.consumesKey
        let isPaired = pairButton(sample.buttonChange)
        pointer = sample.location
        let due = isCovered || !acceptsHeldKeys ? [] : elapse(to: sample)
        let spans = policy.drag.map { policy in dragMonitor.capturesSpanButton(sample.buttonChange, policy: policy) } == true
        let result: (events: [InputEvent], routing: TapRouting)
        switch sample.kind {
        case _ where keyboard.consumesKey: result = (cancelTrigger(at: pointer), .swallow)
        case .keyDown where !acceptsHeldKeys, .flagsChanged where !acceptsHeldKeys: result = ([], .passThrough)
        case .keyDown where key.press == nil: result = (isCovered && switcher == nil ? [] : repeated(key.claim), key.claim == nil ? .passThrough : .swallow)
        case _ where isCovered: result = (cancelTrigger(at: pointer), .passThrough)
        case .flagsChanged: result = (trackModifier(in: sample), .passThrough)
        case .keyDown: result = key.press.map { press in routeKey(press, in: sample) } ?? ([], .passThrough)
        case DockSwipe.eventType: result = ([], sample.dockSwipe.map { swipe in routeGesture(swipe, in: sample, at: now, claim: claim, copying: copying) } ?? .passThrough)
        default: result = spans ? ([], .passThrough) : sample.buttonChange.map { change in routeButton(change, in: sample, copying: copying) } ?? ([], .passThrough)
        }
        let isInterrupted = isCovered || trigger != nil || result.routing == .swallow
        let dragged = drag(isInterrupted ? .cancel(sample) : .tap(sample), copying: copying)
        let isConsumed = isPaired || key.claim != nil || result.routing == .swallow || dragged.swallow
        switch (key.press, sample.buttonChange) {
        case (let press?, _) where result.routing == .swallow: capturedKeys[press.keyCode] = KeyClaim(keyboard.consumesKey ? keyboard.events.last : result.events.last)
        case (_, .button(let button, .down)) where result.routing == .swallow || dragged.swallow: capturedButtons.insert(button)
        default: ()
        }
        return (due + result.events + dragged.events + keyboard.events, isConsumed ? .swallow : isInterrupted ? .passThrough : routeRaise(sample, at: now, copying: copying))
    }

    private mutating func routeKey(_ press: SystemShortcut, in sample: TapEventSample) -> (events: [InputEvent], routing: TapRouting) {
        switch (trigger, trigger?.phase) {
        case (let active?, .latched?):
            let action: RadialInput.Action? =
                switch Key.Special.byCode[press.keyCode] {
                case .left, .up: .step(.reverse)
                case .right, .down: .step(.forward)
                case .return, .enter: .activate()
                case .escape: .cancel
                default: nil
                }
            trigger = action == .cancel ? nil : trigger
            return action.map { action in ([active.event(action, at: sample.location, holding: sample.modifiers)], .swallow) } ?? ([], .passThrough)
        case (_?, .pending?):
            isBlocked = policy.bypassTriggerKey
            trigger = policy.bypassTriggerKey ? nil : trigger
            return ([], .passThrough)
        case (_?, .held?) where policy.escapeCancelsTrigger && press.keyCode == Key.Special.escape.codes.key: return (cancelTrigger(at: sample.location), .swallow)
        case (_?, .held?) where policy.interceptKeyChordsWhileTriggered:
            let chord = InputEvent.keyChord(press, match: context.desktop.bindings.link(matching: press)).targeted(at: context.desktop.focused)
            return ([chord].compactMap(\.self), .swallow)
        default: return ([], .passThrough)
        }
    }

    private mutating func routeButton(_ change: MouseButton.Change, in sample: TapEventSample, copying: () -> Data?) -> (events: [InputEvent], routing: TapRouting) {
        switch (change, trigger, trigger?.phase) {
        case (.button(let pressed, .down), let active?, .latched?) where pressed == active.button: return (cancelTrigger(at: sample.location), .swallow)
        case (.button(.left, .down), _?, .latched?):
            trigger?.phase = .latched(selecting: true)
            return ([], .swallow)
        case (.button(.left, .dragged), _, .latched(selecting: true)?): return (movePointer(to: sample.location, holding: sample.modifiers), .swallow)
        case (.button(.left, .up), let active?, .latched(selecting: true)?):
            trigger?.phase = .latched(selecting: false)
            return ([active.event(.click, at: sample.location, holding: sample.modifiers)], .swallow)
        case (.button(let pressed, let phase), let active?, .held?) where pressed == active.button: return trackButton(active, phase: phase, in: sample)
        case (.button(.left, .down), let active?, .held?): return ([active.event(.advance, at: sample.location, holding: sample.modifiers)], .swallow)
        case (.button(let pressed, .down), _, _) where pressed == policy.triggerButton:
            let prior = cancelTrigger(at: sample.location)
            trigger = replay.copy(using: copying).map { copy in open(from: pressed, phase: .held(until: nil), at: sample, click: copy) }
            return (prior + opening, trigger == nil ? .passThrough : .swallow)
        default: return ([], .passThrough)
        }
    }

    private mutating func routeGesture(_ swipe: DockSwipe, in sample: TapEventSample, at now: Duration, claim: (GestureSender) -> GestureClaim?, copying: () -> Data?) -> TapRouting {
        let projection = context.desktop.projection
        let claim = context.gestureSenders[swipe.senderID].flatMap(claim)
        switch claim?.terminal {
        case let terminal?: systemGestures.record(terminal, from: swipe.senderID, at: now, replay: &replay)
        case nil: ()
        }
        let isBound = projection.radialInvocation != nil || projection.bindings.keys.contains { binding in binding.dockMotion == swipe.motion }
        return systemGestures.route(swipe, at: sample.timestamp, decidingAt: now, claim: isBound && projection.enabled ? claim : nil, replay: &replay, copying: copying)
    }

    private mutating func routeRaise(_ sample: TapEventSample, at now: Duration, copying: () -> Data?) -> TapRouting {
        let (desktop, timeout, tapID) = (context.desktop, context.desktop.focusVerificationTimeout, id)
        let request = {
            desktop.background(at: sample.location).map { window in
                EventTapRouter.Raise(id: UUID(), tapID: tapID, window: window, location: sample.location, deadline: timeout > .zero ? now + timeout : nil)
            }
        }
        return switch (sample.buttonChange, sample.wheel) {
        case (.button(let button, .down)?, _) where policy.clickThrough.contains(button): request().map { request in replay.click(button, raising: request, copying: copying) } ?? .passThrough
        case (_, let timing?) where policy.scrollToRaise: replay.scroll(timing, sender: sample.wheelSender, policy: policy.wheelRouting, admit: request, copying: copying)
        default: .passThrough
        }
    }

    private mutating func drag(_ input: DragInput, returningClick: Bool = true, copying: () -> Data? = { nil }) -> (events: [InputEvent], swallow: Bool) {
        let wasPending = dragMonitor.pendingClick
        let result = policy.drag.map { policy in dragMonitor.advance(input, policy: policy, over: context.dragTargets, copying: copying) }
        replay.replay(returningClick ? result?.returned : nil, for: .left, releasedBy: input.sample)
        capturedButtons = wasPending && !dragMonitor.isTracking ? capturedButtons.subtracting([.left]) : capturedButtons
        return (result?.events.map(InputEvent.dragHover) ?? [], result?.swallow == true)
    }

    private mutating func pairButton(_ change: MouseButton.Change?) -> Bool {
        switch change {
        case .button(let button, .dragged): return capturedButtons.contains(button)
        case .button(let button, let phase): return capturedButtons.remove(button) != nil && phase == .up
        default: return false
        }
    }

    // --- [KEYS] ------------------------------------------------------------------------

    func capturedKey(_ code: CGKeyCode) -> Bool { claim(on: physical.hardwareKey(for: code)) != nil }

    mutating func cancelKey(_ code: CGKeyCode) {
        switch physical.release(code) {
        case let key?: capturedKeys[key] = nil
        case nil: break
        }
    }

    mutating func releaseUnclaimed(_ code: CGKeyCode) {
        switch physical.hardwareKey(for: code) {
        case let hardware? where capturedKeys[hardware] == nil: physical.release(hardware)
        default: ()
        }
    }

    private func claim(on key: CGKeyCode?) -> KeyClaim? { key.flatMap { key in capturedKeys[key] } }

    private mutating func suspendKeyboard(in sample: TapEventSample) -> [InputEvent] {
        let isHeld = policy.triggerModifier.map(sample.modifiers.contains) == true
        isBlocked = sample.reportsChange(of: policy.triggerModifier) ? isHeld : isBlocked
        return cancelSwitcher() + (trigger?.button == nil ? cancelTrigger(at: pointer) : [])
    }

    private mutating func updateKeys(_ sample: TapEventSample) -> (press: SystemShortcut?, claim: KeyClaim?) {
        switch sample.kind {
        case .keyDown, .keyUp, .flagsChanged: physical.updateModifiers(keyCode: sample.keyCode, flags: NSEvent.ModifierFlags(sample.flags), isFlagsChanged: sample.kind == .flagsChanged)
        default: ()
        }
        switch sample.kind {
        case .keyDown where !sample.isAutoRepeat && physical.press(sample.keyCode):
            capturedKeys[sample.keyCode] = nil
            return (SystemShortcut(keyCode: sample.keyCode, flags: sample.flags, functionHeld: physical.modifiers.contains(.function)), nil)
        case .keyDown: return (nil, claim(on: physical.hardwareKey(for: sample.keyCode)))
        case .keyUp: return (nil, physical.release(sample.keyCode).flatMap { key in capturedKeys.removeValue(forKey: key) })
        default: return (nil, nil)
        }
    }

    private func repeated(_ claim: KeyClaim?) -> [InputEvent] {
        switch claim {
        case .navigate(let hold, let direction) where switcher?.hold == hold: switcher?.events(for: .navigate(direction)) ?? []
        case .cycle(let hold, let slot, let direction) where switcher?.hold == hold: switcher?.events(for: .cycle(slot: slot, direction)) ?? []
        case .step(let input) where trigger?.invocation == input.invocation: [.radial(input)]
        default: []
        }
    }

    // --- [SWITCHER] --------------------------------------------------------------------

    mutating func cancelSwitcher() -> [InputEvent] { switcher.take()?.events(for: .cancel) ?? [] }

    mutating func pressSecured(_ shortcut: SystemShortcut, at now: Duration) -> [InputEvent]? {
        let sample = TapEventSample(kind: .keyDown, location: pointer, keyCode: shortcut.keyCode, flags: shortcut.flags, timestamp: now)
        let result = context.secureInputActive && admitsSwitcher ? routeSwitcher(sample, pressing: shortcut, acceptsPresses: true) : nil
        return result.flatMap { result in result.consumesKey ? result.events : nil }
    }

    private mutating func routeSwitcher(_ sample: TapEventSample, pressing shortcut: SystemShortcut?, acceptsPresses: Bool) -> (events: [InputEvent], consumesKey: Bool) {
        let released = switcher?.isReleased(in: sample) == true ? switcher.take() : nil
        let pressed = shortcut.flatMap { shortcut in
            acceptsPresses && shortcut.keyCode != Key.unmappedCode && (switcher != nil || !shortcut.flags.isEmpty) ? switcherPress(sample, shortcut: shortcut) : nil
        }
        switcher?.releaseCheck = context.secureInputActive ? sample.timestamp + policy.securedReleaseInterval : nil
        return ((released?.events(for: acceptsPresses ? .commit : .search) ?? []) + (pressed.map { [.switcher($0)] } ?? []), pressed != nil)
    }

    private mutating func switcherPress(_ sample: TapEventSample, shortcut: SystemShortcut) -> SwitcherEvent? {
        let (direct, open) = context.desktop.bindings.switcherMatch(for: shortcut)
        let hold = switcher?.hold ?? open.map { link, _ in SwitcherHold(shortcut: shortcut, link: link, beganAt: sample.timestamp) }
        let direction: SwitcherNavigation = shortcut.modifiers.contains(.shift) && hold?.modifiers.contains(.shift) != true ? .previous : .next
        switch (switcher, hold) {
        case (nil, let hold?):
            let sides = hold.modifiers.map { modifier in sample.flags.intersection(modifier.sides) }.filter { !$0.isEmpty }
            switcher = SwitcherKeys(hold: hold, phase: .awaiting(previousSession: context.desktop.switcher?.session), openingSides: sides)
            return .began(hold, direction)
        case (let active?, _) where active.phase != .detached:
            let action = open.map { opened in SwitcherEvent.Action.cycle(slot: opened.slot, direction) } ?? heldSwitcherKey(shortcut, matching: direct, holding: active, direction: direction)
            switcher?.phase = action == .cancel || action == .commit ? .detached : active.phase
            return action.map { action in .acted(action, from: .keys(active.hold)) }
        case (nil, _), (.some, _): return nil
        }
    }

    private func heldSwitcherKey(_ pressed: SystemShortcut, matching direct: BindingLink<SystemShortcut>?, holding active: SwitcherKeys, direction: SwitcherNavigation) -> SwitcherEvent.Action? {
        let (modifiers, held) = (pressed.modifiers, active.hold.modifiers)
        let local = modifiers.subtracting(held)
        let binding = direct ?? (local == modifiers ? nil : context.desktop.bindings.link(matching: SystemShortcut(keyCode: pressed.keyCode, modifiers: local, capsLock: pressed.capsLock)))
        let commands = context.switcherShortcuts
        let shortcut = pressed.capsLock ? SystemShortcut(keyCode: pressed.keyCode, modifiers: modifiers) : pressed
        return switch (binding?.command, Key.Special.byCode[pressed.keyCode]) {
        case (.switcher(.move(let step)), _): .navigate(step)
        case (.switcher(.perform(let command)), _): .perform(command)
        case (_?, _): nil
        case (nil, .tab): .navigate(direction)
        case (nil, .left): .navigate(.left)
        case (nil, .right): .navigate(.right)
        case (nil, .down): .navigate(.down)
        case (nil, .up): .navigate(.up)
        case (nil, .home): .navigate(.first)
        case (nil, .end): .navigate(.last)
        case (nil, .escape): .cancel
        case (nil, .return), (nil, .enter): .commit
        case (nil, _): (commands[shortcut] ?? commands.first { key, _ in key.keyCode == pressed.keyCode && key.modifiers.union(held) == modifiers }?.value).map { command in .perform(command) }
        }
    }

    // --- [TRIGGERS] --------------------------------------------------------------------

    mutating func movePointer(to location: CGPoint, holding modifiers: Set<Modifier>) -> [InputEvent] {
        pointer = location
        let travelled = trigger?.travelled == true || trigger?.origin != location
        trigger?.travelled = travelled
        return trigger?.events(.move(), at: location, holding: modifiers) ?? []
    }

    mutating func dismiss(_ invocation: UUID) { trigger = trigger?.invocation == invocation ? nil : trigger }

    private var opening: [InputEvent] { trigger.map { active in [active.event(.open(target: active.target, isDoubleTap: active.isDoubleTap), at: active.origin)] } ?? [] }

    private func open(from button: MouseButton?, phase: Trigger.Phase, at sample: TapEventSample, isDoubleTap: Bool = false, click: Data? = nil) -> Trigger {
        Trigger(
            invocation: UUID(), button: button, origin: sample.location, modifiers: sample.modifiers, beganAt: sample.timestamp, isDoubleTap: isDoubleTap, target: context.desktop.focused,
            phase: phase, click: click)
    }

    private mutating func elapse(to sample: TapEventSample) -> [InputEvent] {
        switch (trigger, trigger?.phase) {
        case (let active?, .pending(let deadline)?) where sample.timestamp >= deadline:
            let timeout = policy.triggerKeyTimeout.flatMap { timeout in timeout > .zero ? deadline + timeout : nil }
            trigger?.phase = .held(until: timeout)
            let moves = sample.location == active.origin ? [] : [active.event(.move(), at: sample.location, holding: sample.modifiers)]
            return opening + moves + (timeout.map { sample.timestamp >= $0 } == true ? cancelTrigger(at: sample.location) : [])
        case (_, .held(let deadline?)?) where sample.timestamp >= deadline: return cancelTrigger(at: sample.location)
        default: return []
        }
    }

    private mutating func trackModifier(in sample: TapEventSample) -> [InputEvent] {
        let isHeld = policy.triggerModifier.map(sample.modifiers.contains) == true
        switch (trigger, trigger?.phase) {
        case _ where !sample.reportsChange(of: policy.triggerModifier) || policy.triggerModifier == nil: break
        case (nil, _) where isHeld && !isBlocked:
            let isDoubleTap = releasedAt.map { last in sample.timestamp >= last && sample.timestamp - last <= policy.doubleTapInterval } == true
            trigger = open(from: nil, phase: .pending(until: sample.timestamp + policy.triggerDelay), at: sample, isDoubleTap: isDoubleTap)
            return elapse(to: sample)
        case (let active?, .latched?) where isHeld && active.button == nil:
            isBlocked = true
            return cancelTrigger(at: sample.location)
        case (let active?, .held?) where !isHeld && active.button == nil:
            releasedAt = sample.timestamp
            return release(active, at: sample)
        case (let active?, .pending?) where !isHeld && active.button == nil:
            (trigger, releasedAt) = (nil, sample.timestamp)
            return []
        default: isBlocked = isBlocked && isHeld
        }
        return trigger?.events(.move(), at: sample.location, holding: sample.modifiers) ?? []
    }

    private mutating func release(_ active: Trigger, at sample: TapEventSample) -> [InputEvent] {
        let latches =
            switch context.desktop.radialCommit {
            case .click: true
            case .release(let latches): latches && !active.travelled && sample.location == active.origin
            }
        trigger = latches ? trigger : nil
        trigger?.phase = .latched(selecting: false)
        trigger?.click = nil
        return [active.event(.release, at: sample.location, holding: sample.modifiers)]
    }

    private mutating func trackButton(_ active: Trigger, phase: MouseButton.Phase, in sample: TapEventSample) -> (events: [InputEvent], routing: TapRouting) {
        let travel = CGVector(dx: sample.location.x - active.origin.x, dy: sample.location.y - active.origin.y)
        let isCrossing = travel != .zero && hypot(travel.dx, travel.dy) >= policy.dragThreshold
        trigger?.travelled = active.travelled || travel != .zero || sample.delta != .zero
        switch phase {
        case .up where active.click != nil && !isCrossing && context.desktop.radialCommit == .release():
            replay.replay(active.click, for: active.button ?? .left, releasedBy: sample)
            return (cancelTrigger(at: sample.location), .swallow)
        case .up: return (release(trigger ?? active, at: sample), .swallow)
        case .dragged where isCrossing || active.click == nil:
            trigger?.click = nil
            return ([active.event(.move(by: active.click == nil ? sample.delta : travel), at: sample.location, holding: sample.modifiers)], .swallow)
        case .dragged, .down: return ([], .swallow)
        }
    }

    private mutating func cancelTrigger(at location: CGPoint) -> [InputEvent] {
        let active = trigger.take()
        isBlocked = isBlocked || active.map { active in active.button == nil && !active.isLatched } == true
        return active?.events(.cancel, at: location) ?? []
    }
}

enum TapRouting: Sendable {
    case passThrough
    case swallow
}

private struct HoldMeter: Sendable {
    private var holds = Deque<(at: Duration, length: Duration)>()
    private var total = Duration.zero
    private var trips = 0
    private var calmSince = Duration.zero
    private(set) var recovery: Duration?

    mutating func record(_ length: Duration, at now: Duration, policy: EventTapPolicy, penalty: Bool = false) -> Duration? {
        let chargeable = recovery == nil && length > .zero && (penalty || length >= policy.minimumHold)
        return chargeable ? charge(length, at: now, policy: policy) : nil
    }

    private mutating func charge(_ length: Duration, at now: Duration, policy: EventTapPolicy) -> Duration? {
        let expired = holds.prefix { held in now - held.at >= policy.holdWindow }
        total -= expired.reduce(.zero) { total, held in total + held.length }
        holds.removeFirst(expired.count)
        trips = now - calmSince >= policy.holdWindow ? 0 : trips
        calmSince = now
        total += length
        switch total {
        case ..<policy.holdLimit:
            holds.append((now, length))
            return nil
        default:
            let limit = policy.maximumRecoveryDelay
            let delays = sequence(first: policy.recoveryDelay) { prior in prior < limit ? prior + min(prior, limit - prior) : nil }
            let pause = delays.prefix(trips + 1).max() ?? policy.recoveryDelay
            (recovery, trips, total) = (now + pause, trips + 1, .zero)
            holds.removeAll(keepingCapacity: true)
            return recovery
        }
    }

    mutating func recover(at now: Duration) -> Bool {
        let isDue = recovery.map { $0 <= now } == true
        (recovery, calmSince) = isDue ? (nil, now) : (recovery, calmSince)
        return isDue
    }
}

private struct SystemGestureHandoff: Sendable {
    private enum Stream: Sendable {
        case held(UUID, onset: Duration, isTerminal: Bool)
        case awaiting(UUID, onset: Duration)
        case owned(UUID)

        var receipt: UUID? {
            switch self {
            case .held(let id, _, _): id
            case .awaiting, .owned: nil
            }
        }
    }

    private struct Route: Sendable {
        let motion: DockSwipe.Motion
        var stream: Stream
        var last: Duration?
        var deadline: Duration?
    }

    private struct Wait: Sendable {
        let sender: UInt64
        let motion: DockSwipe.Motion
        let range: ClosedRange<Duration>
        let deadline: Duration
    }

    let interval: Duration
    private var streams: [UInt64: Route] = [:]
    private var spent: [Wait] = []

    init(holding interval: Duration) { self.interval = interval }

    var deadline: Duration? { chain(streams.values.lazy.compactMap(\.deadline), spent.lazy.map(\.deadline)).min() }

    func owns(_ swipe: DockSwipe, at now: Duration) -> Bool {
        switch streams[swipe.senderID] {
        case let route? where route.motion == swipe.motion && route.deadline.map({ now < $0 }) != false:
            switch route.stream {
            case .awaiting: swipe.phase == .began
            case .held, .owned: swipe.phase != .began
            }
        default: false
        }
    }

    mutating func retire(_ previous: [UInt64: GestureSender], replacedBy next: [UInt64: GestureSender], replay: inout TapReplay) {
        let retired = previous.keys.filter { previous[$0] != next[$0] }
        retired.forEach { replay.decide(streams.removeValue(forKey: $0)?.stream.receipt) }
        spent.removeAll { previous[$0.sender] != next[$0.sender] }
    }

    mutating func interrupt(submitting submits: Bool, replay: inout TapReplay) {
        streams.values.compactMap(\.stream.receipt).forEach { id in replay.decide(id, submits: submits) }
        streams.removeAll()
        spent.removeAll()
    }

    private mutating func end(_ sender: UInt64, at now: Duration, replay: inout TapReplay) {
        let pending = streams.removeValue(forKey: sender)
        replay.decide(pending?.stream.receipt)
        switch (pending, pending?.stream, pending?.deadline) {
        case (let pending?, .awaiting(_, let onset), let limit?):
            let end = max(onset, min(limit, now))
            spent.append(Wait(sender: sender, motion: pending.motion, range: onset...end, deadline: end + interval))
        default: ()
        }
    }

    mutating func expire(at now: Duration, replay: inout TapReplay) {
        let due: [UInt64] = streams.compactMap { sender, held in held.deadline.map { deadline in deadline <= now } == true ? sender : nil }
        due.forEach { sender in end(sender, at: now, replay: &replay) }
        spent.removeAll { wait in wait.deadline <= now }
    }

    mutating func record(_ gesture: TrackpadGestureEvent, from sender: UInt64, at now: Duration, replay: inout TapReplay) {
        let session = gesture.session
        let (limit, tail) = (session.threshold + interval, gesture.receivedAt + interval)
        let current = streams[sender]
        switch (gesture.phase, gesture.kind.binding?.dockMotion, current?.stream) {
        case (.began, let motion?, .held(let id, let onset, let isTerminal)) where current?.motion == motion && session.onset <= onset && now < limit:
            replay.decide(id, submits: false)
            streams[sender] = isTerminal ? nil : Route(motion: motion, stream: .owned(session.id), last: current?.last)
        case (.began, let motion?, nil) where now < limit: streams[sender] = Route(motion: motion, stream: .awaiting(session.id, onset: session.onset), deadline: limit)
        case (.ended, _, .owned(session.id)) where now < tail && current?.deadline == nil: streams[sender]?.deadline = tail
        case (.ended, _, .owned(session.id)) where now >= tail, (.cancelled, _, .owned(session.id)): streams[sender] = nil
        case (.ended, _, .awaiting(session.id, _)), (.cancelled, _, .awaiting(session.id, _)): end(sender, at: gesture.receivedAt, replay: &replay)
        default: ()
        }
    }

    mutating func route(_ swipe: DockSwipe, at stamp: Duration, decidingAt now: Duration, claim: GestureClaim?, replay: inout TapReplay, copying: () -> Data?) -> TapRouting {
        let sender = swipe.senderID
        let (current, limit) = (streams[sender], stamp + interval)
        let isEarlier = current?.last.map { last in stamp < last } == true
        let tracks: Bool =
            switch current?.stream {
            case .awaiting(let id, _): claim?.tracking == id
            case .owned(let id): claim?.tracking == id || current?.deadline != nil && claim?.tracking == nil && claim?.terminal?.session.id == id
            case .held, nil: true
            }
        switch (swipe.phase, current?.stream) {
        case _ where claim == nil || !tracks || interval <= .zero:
            end(sender, at: now, replay: &replay)
            return .passThrough
        case _ where isEarlier: return .passThrough
        case (.began, _) where spent.contains(where: { wait in wait.sender == sender && wait.motion == swipe.motion && wait.range.contains(stamp) }): return .passThrough
        case (.began, .awaiting(_, let onset)) where stamp < onset || current?.motion != swipe.motion || now >= limit: return .passThrough
        case (.began, .awaiting(let session, _)):
            streams[sender] = Route(motion: swipe.motion, stream: .owned(session), last: stamp)
            return .swallow
        case (.began, _):
            end(sender, at: now, replay: &replay)
            let receipt = now < limit ? replay.hold(copying: copying) : nil
            streams[sender] = receipt.map { id in Route(motion: swipe.motion, stream: .held(id, onset: stamp, isTerminal: false), last: stamp, deadline: limit) }
            return receipt == nil ? .passThrough : .swallow
        case (_, .owned) where current?.motion == swipe.motion:
            streams[sender]?.last = stamp
            streams[sender] = swipe.phase.isTerminal ? nil : streams[sender]
            return .swallow
        case (_, .held(let id, let onset, false)) where current?.motion == swipe.motion:
            let copied = replay.follow(id, copying: copying)
            streams[sender] = copied ? Route(motion: swipe.motion, stream: .held(id, onset: onset, isTerminal: swipe.phase.isTerminal), last: stamp, deadline: current?.deadline) : nil
            return copied ? .swallow : .passThrough
        default: return .passThrough
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGEventType { var isDisableNotice: Bool { self == .tapDisabledByTimeout || self == .tapDisabledByUserInput } }

extension GestureBinding {
    var dockMotion: DockSwipe.Motion? {
        switch self {
        case .swipe(let direction, _): direction.axis == .horizontal ? .horizontal : .vertical
        case .pinchIn, .pinchOut: .pinch
        case .rotateClockwise, .rotateCounterclockwise: nil
        }
    }
}
