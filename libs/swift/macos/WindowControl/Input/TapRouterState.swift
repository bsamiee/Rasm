internal import Algorithms
internal import AppKit
internal import CoreGraphics
internal import DequeModule
internal import Desktop
internal import Foundation
internal import Interface
internal import Keyboard
internal import OrderedCollections
internal import Pointer
internal import Trackpad

// --- [TYPES] ---------------------------------------------------------------------------

struct TapRouterState: Sendable {
    private struct Trigger: Sendable {
        enum Stage: Equatable, Sendable {
            case pending(until: Duration)
            case held(until: Duration?)
            case pressed(MouseButton, click: Data?)
            case latched(from: MouseButton?, selecting: Bool)
        }

        let invocation = UUID()
        let origin: CGPoint
        let modifiers: Set<Modifier>
        let target: WindowSnapshot?
        let isDoubleTap: Bool
        var stage: Stage
        var travelled = false

        var holding: (button: MouseButton?, click: TapReplay.Press?, deadline: Duration?, isLatched: Bool) {
            switch stage {
            case .pending(let limit): (nil, nil, limit, false)
            case .held(let limit): (nil, nil, limit, false)
            case .pressed(let button, let click): (button, click.map { data in TapReplay.Press(button: button, data: data) }, nil, false)
            case .latched(let button, _): (button, nil, nil, true)
            }
        }

        var usesKeyboard: Bool { holding.button == nil }

        func events(_ action: RadialInput.Action, at location: CGPoint, holding modifiers: Set<Modifier>? = nil) -> [InputEvent] {
            switch stage {
            case .pending: []
            case .held, .pressed, .latched: [.radial(RadialInput(invocation: invocation, action: action, location: location, modifiers: modifiers ?? self.modifiers))]
            }
        }

        func opening(at location: CGPoint, holding modifiers: Set<Modifier>) -> [InputEvent] {
            events(.open(target: target, isDoubleTap: isDoubleTap), at: origin) + (location == origin ? [] : events(.move(), at: location, holding: modifiers))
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
                switch (phase, input?.hold) {
                case (.detached, _): .detached
                case (_, hold?): .presented
                case (.awaiting(let session), _) where input?.session == session: phase
                case (.awaiting, _), (.presented, _): .detached
                }
            releaseCheck = next.secureInputActive ? releaseCheck : nil
        }

        func isReleased(in sample: TapEventSample) -> Bool {
            let held = hold.modifiers
            switch sample.kind {
            case .keyDown, .keyUp: return !held.contains(.function) && !sample.modifiers.isSuperset(of: held)
            case .flagsChanged where sample.reportsChange(of: [.function]) || !held.contains(.function):
                return !sample.modifiers.isSuperset(of: held) || openingSides.contains { original in original.isDisjoint(with: sample.flags) }
            default: return false
            }
        }

        func events(for action: SwitcherEvent.Action) -> [InputEvent] { phase == .detached ? [] : [.switcher(.acted(action, from: .keys(hold)))] }
    }

    private struct Captures: Sendable {
        struct Key: Sendable { let repeats: InputEvent? }

        var physical = PhysicalKeys()
        var keys: [CGKeyCode?: Key] = [:]
        var buttons: Set<MouseButton> = []

        func key(_ code: CGKeyCode) -> Key? { keys[physical.hardwareKey(for: code)] }

        mutating func cancelKey(_ code: CGKeyCode) { keys[physical.release(code)] = nil }

        mutating func capture(_ press: SystemShortcut?, button change: MouseButton.Change?, repeats: InputEvent?, swallowing: Bool, dragging: Bool) -> Bool {
            switch (press, change) {
            case (let press?, _) where swallowing:
                keys[press.keyCode] = Key(repeats: repeats)
                return true
            case (_, .button(let button, .down)) where swallowing || dragging:
                buttons.insert(button)
                return true
            case (_, _): return swallowing || dragging
            }
        }

        mutating func pairs(_ change: MouseButton.Change?) -> Bool {
            switch change {
            case .button(let button, .dragged): return buttons.contains(button)
            case .button(let button, let phase): return buttons.remove(button) != nil && phase == .up
            case .cancelled, nil: return false
            }
        }

        mutating func follow(_ sample: TapEventSample) -> (press: SystemShortcut?, held: Key?) {
            switch sample.kind {
            case .flagsChanged:
                updateModifiers(from: sample)
                return (nil, nil)
            case .keyDown:
                updateModifiers(from: sample)
                let isPress = !sample.isAutoRepeat && physical.press(sample.keyCode)
                let held = isPress ? nil : key(sample.keyCode)
                keys[sample.keyCode] = isPress ? nil : keys[sample.keyCode]
                return (isPress ? SystemShortcut(keyCode: sample.keyCode, flags: sample.flags, functionHeld: physical.modifiers.contains(.function)) : nil, held)
            case .keyUp:
                updateModifiers(from: sample)
                return (nil, keys.removeValue(forKey: physical.release(sample.keyCode)))
            default: return (nil, nil)
            }
        }

        private mutating func updateModifiers(from sample: TapEventSample) {
            physical.updateModifiers(keyCode: sample.keyCode, flags: NSEvent.ModifierFlags(sample.flags), isFlagsChanged: sample.kind == .flagsChanged)
        }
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
    private var holds = HoldDurationLimit()
    private var captures = Captures()
    private var switcher: SwitcherKeys?
    private var pendingEnable = false

    init(policy: EventTapPolicy, context: TapContext = TapContext(), id: UUID = UUID()) {
        var policy = policy
        policy.clamp()
        (self.id, self.policy, self.context, systemGestures) = (id, policy, context, SystemGestureHandoff(holding: policy.systemGestureHoldDuration))
    }

    var isCutOff: Bool { holds.recovery != nil }
    var acceptsKeys: Bool { !isCutOff && !context.secureInputActive }
    var isCovered: Bool { !acceptsKeys || context.missionControlActive || context.desktop.modalLayerActive }
    private var acceptsSwitcher: Bool { !isCutOff && !context.missionControlActive && (!context.desktop.modalLayerActive || context.desktop.switcher != nil) }
    var tracksPointer: Bool { trigger?.usesKeyboard == true || trigger?.holding.isLatched == true }

    var deadline: Duration? {
        let recovery = context.secureInputActive ? nil : holds.recovery
        let rest = policy.drag.flatMap(dragMonitor.restDeadline)
        return [trigger?.holding.deadline, switcher?.releaseCheck, systemGestures.deadline, rest, recovery, replay.deadline].lazy.compactMap(\.self).min()
    }

    // --- [CAPTURES] --------------------------------------------------------------------

    func captured(_ control: TapFilters.Control) -> Bool {
        switch control {
        case .key(let code): captures.key(code) != nil
        case .button(let button): captures.buttons.contains(button) || replay.buttons.contains(button)
        }
    }

    func owns(_ control: TapFilters.Control, during phase: MouseButton.Phase) -> Bool { captured(control) || phase == .up && dragMonitor.button.map(TapFilters.Control.button) == control }

    var ownsFlags: Bool { switcher != nil || isBlocked || trigger?.usesKeyboard == true }

    func owns(_ swipe: DockSwipe, at now: Duration) -> Bool { systemGestures.owns(swipe, at: now) }

    mutating func cancelKey(_ code: CGKeyCode) { captures.cancelKey(code) }

    // --- [CONTEXT] ---------------------------------------------------------------------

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
        let rebound = previous.desktop.bindings == next.desktop.bindings ? [] : cancelSwitcher()
        return rebound
            + (isSecured || isNewlyCovered
                ? interrupt(releasingKeys: isSecured, returningClicks: true, keepingSwitcher: !isSecured && !next.missionControlActive && next.desktop.switcher != nil)
                : (closed == true ? cancelTrigger(at: pointer) : []) + (next.dragTargets == previous.dragTargets ? [] : drag(.refresh(at: nil)).events))
    }

    mutating func replace(id: UUID, policy: EventTapPolicy, origin: InstalledTap?, preservingCaptures: Bool, modifiers: NSEvent.ModifierFlags) -> [InputEvent] {
        let isSameTrigger = (self.policy.triggerModifiers, self.policy.triggerButtons) == (policy.triggerModifiers, policy.triggerButtons)
        let events = interrupt(releasingKeys: !preservingCaptures, returningClicks: preservingCaptures, keepingLatch: preservingCaptures && isSameTrigger)
        (self.id, self.policy, replay.origin, pendingEnable) = (id, policy, origin, false)
        systemGestures = SystemGestureHandoff(holding: policy.systemGestureHoldDuration)
        captures.physical = preservingCaptures ? captures.physical : PhysicalKeys(modifiers: modifiers)
        (isBlocked, releasedAt) = preservingCaptures && isSameTrigger ? (isBlocked, releasedAt) : (false, nil)
        return events
    }

    mutating func interrupt(releasingKeys: Bool = true, returningClicks: Bool = false, keepingSwitcher: Bool = false, keepingLatch: Bool = false) -> [InputEvent] {
        let held = trigger?.holding
        let click = returningClicks ? held?.click : nil
        captures = releasingKeys ? Captures() : captures
        captures.buttons.subtract(click.map { press in [press.button] } ?? [])
        click?.submit(through: &replay)
        let cancelled = (keepingSwitcher ? [] : cancelSwitcher()) + (keepingLatch && held?.isLatched == true ? [] : cancelTrigger(at: pointer))
        systemGestures.interrupt(submitting: !context.secureInputActive, replay: &replay)
        replay.interrupt()
        isBlocked = !releasingKeys && isBlocked
        releasedAt = releasingKeys ? nil : releasedAt
        return cancelled + drag(.cancel(nil, returningClick: returningClicks)).events
    }

    private mutating func cancelButtons(_ sample: TapEventSample) -> [InputEvent] {
        captures.buttons.removeAll(keepingCapacity: true)
        replay.cancelButtons()
        let cancelled: [InputEvent] =
            switch trigger?.stage {
            case .pressed?, .latched(_, true)?, .latched(.some, false)?: cancelTrigger(at: sample.location)
            case .pending?, .held?, .latched(nil, false)?, nil: []
            }
        return cancelled + drag(.cancel(sample, returningClick: false)).events
    }

    // --- [HOLDS] -----------------------------------------------------------------------

    mutating func recordHold(_ length: Duration, at now: Duration, penalty: Bool = false) -> [InputEvent] {
        holds.record(length, at: now, policy: policy, penalty: penalty).map { until in [.eventTapCutOff(until: until)] + interrupt(releasingKeys: true) } ?? []
    }

    mutating func takeRecovery(at now: Duration) -> (enables: Bool, events: [InputEvent]) {
        let restored = !context.secureInputActive && holds.recover(at: now)
        let enables = acceptsKeys && exchange(&pendingEnable, with: false)
        return (restored || enables, restored ? [.eventTapRestored] : [])
    }

    private mutating func releaseDisabled(at time: Duration) -> [InputEvent] {
        pendingEnable = true
        return interrupt(releasingKeys: true) + recordHold(policy.holdLimit * policy.disablePenaltyFraction, at: time, penalty: true)
    }

    mutating func expire(at now: Duration) {
        replay.expire(at: now)
        systemGestures.expire(at: now, replay: &replay)
    }

    mutating func record(_ gesture: TrackpadGestureEvent?, isClaimable: Bool, at now: Duration) {
        expire(at: now)
        let isAccepted = gesture?.phase != .began || isClaimable && !isCovered && systemGestures.interval > .zero
        let senders = context.gestureSenders.values.filter { sender in isAccepted && sender.id != 0 && sender == gesture?.session.sender && sender.registrationID == gesture?.session.registrationID }
        senders.forEach { sender in systemGestures.record(gesture, from: sender.id, at: now, replay: &replay) }
    }

    // --- [ROUTING] ---------------------------------------------------------------------

    mutating func step(
        _ input: TapEventSample, at now: Duration, acceptsHeldKeys: Bool = true, claim: (GestureSender) -> GestureClaim? = { _ in nil }, copying: () -> Data? = { nil }
    ) -> (events: [InputEvent], routing: TapRouting) {
        var sample = input
        expire(at: now)
        let awaited = dragMonitor.pendingButton ?? trigger?.holding.click?.button
        sample.data = input.data ?? (awaited.map { button in input.buttonChange == .button(button, .up) } == true ? copying() : nil)
        let data = sample.data
        func copy() -> Data? { data ?? copying() }
        let suspended = acceptsHeldKeys ? [] : suspendKeyboard(in: sample)
        let result: (events: [InputEvent], routing: TapRouting) =
            switch sample.kind {
            case _ where sample.buttonChange == .cancelled: (cancelButtons(sample), .passThrough)
            case _ where replay.follow(sample, copying: copy): (drag(.tap(sample)).events, .swallow)
            case _ where isCutOff: ([], .passThrough)
            case _ where sample.kind.isDisableNotice: (releaseDisabled(at: sample.timestamp), .passThrough)
            case .flagsChanged where context.secureInputActive: (routeSwitcher(sample, pressing: nil, acceptsPresses: acceptsHeldKeys).events, .passThrough)
            case _ where context.secureInputActive: ([], .passThrough)
            case .null: (elapse(to: sample) + (policy.drag.flatMap(dragMonitor.restDeadline).map { limit in limit <= now } == true ? drag(.refresh(at: now)).events : []), .passThrough)
            default: route(sample, at: now, acceptsHeldKeys: acceptsHeldKeys, claim: claim, copying: copy)
            }
        return (suspended + result.events, result.routing)
    }

    private mutating func route(
        _ sample: TapEventSample, at now: Duration, acceptsHeldKeys: Bool, claim: (GestureSender) -> GestureClaim?, copying: () -> Data?
    ) -> (events: [InputEvent], routing: TapRouting) {
        let key = captures.follow(sample)
        let keyboard = routeSwitcher(sample, pressing: key.press, acceptsPresses: acceptsHeldKeys && acceptsSwitcher)
        let isCovered = isCovered || switcher != nil || keyboard.consumesKey
        let isPaired = captures.pairs(sample.buttonChange)
        pointer = sample.location
        let due = isCovered || !acceptsHeldKeys ? [] : elapse(to: sample)
        let spans = policy.drag.map { policy in dragMonitor.capturesSpanButton(sample.buttonChange, policy: policy) } == true
        let result: (events: [InputEvent], routing: TapRouting) =
            switch (sample.kind, key.press) {
            case _ where keyboard.consumesKey: (cancelTrigger(at: pointer), .swallow)
            case (.keyDown, _) where !acceptsHeldKeys, (.flagsChanged, _) where !acceptsHeldKeys: ([], .passThrough)
            case (.keyDown, nil): (isCovered && switcher == nil ? [] : repeated(key.held?.repeats), key.held == nil ? .passThrough : .swallow)
            case _ where isCovered: (cancelTrigger(at: pointer), .passThrough)
            case (.flagsChanged, _): (trackModifier(in: sample), .passThrough)
            case (_, let press?): routeKey(press, in: sample)
            case (DockSwipe.eventType, nil): ([], sample.dockSwipe.map { swipe in routeGesture(swipe, in: sample, at: now, claim: claim, copying: copying) } ?? .passThrough)
            case (_, nil): spans ? ([], .passThrough) : sample.buttonChange.map { change in routeButton(change, in: sample, copying: copying) } ?? ([], .passThrough)
            }
        let isInterrupted = isCovered || trigger != nil || result.routing == .swallow
        let dragged = drag(isInterrupted ? .cancel(sample) : .tap(sample), copying: copying)
        let isSwallowed = result.routing == .swallow
        let claimed = captures.capture(
            key.press, button: sample.buttonChange, repeats: (keyboard.consumesKey ? keyboard.events : result.events).last?.repeated, swallowing: isSwallowed, dragging: dragged.swallow)
        let isConsumed = isPaired || key.held != nil || claimed
        return (due + result.events + dragged.events + keyboard.events, isConsumed ? .swallow : isInterrupted ? .passThrough : routeRaise(sample, at: now, copying: copying))
    }

    private mutating func routeKey(_ press: SystemShortcut, in sample: TapEventSample) -> (events: [InputEvent], routing: TapRouting) {
        switch trigger?.stage {
        case .latched?:
            let action = Key.Special.byCode[press.keyCode].flatMap { key in RadialInput.Action.latchedKeys[key] }
            let events = action.flatMap { action in trigger?.events(action, at: sample.location, holding: sample.modifiers) }
            trigger = action == .cancel ? nil : trigger
            return (events ?? [], events == nil ? .passThrough : .swallow)
        case .pending?:
            isBlocked = policy.bypassTriggerKey
            trigger = policy.bypassTriggerKey ? nil : trigger
            return ([], .passThrough)
        case .held? where policy.cancels(press), .pressed? where policy.cancels(press): return (cancelTrigger(at: sample.location), .swallow)
        case .held? where policy.interceptKeyChordsWhileTriggered, .pressed? where policy.interceptKeyChordsWhileTriggered:
            let chord = InputEvent.keyChord(press, match: context.desktop.bindings.link(matching: press)).targeted(at: context.desktop.focused)
            return ([chord].compactMap(\.self), .swallow)
        case .held?, .pressed?, nil: return ([], .passThrough)
        }
    }

    private mutating func routeButton(_ change: MouseButton.Change, in sample: TapEventSample, copying: () -> Data?) -> (events: [InputEvent], routing: TapRouting) {
        let (location, modifiers) = (sample.location, sample.modifiers)
        switch (change, trigger?.stage) {
        case (.button(let pressed, .down), .latched(let opener, _)?) where pressed == opener: return (cancelTrigger(at: location), .swallow)
        case (.button(policy.selectionButton, .down), .latched(let opener, _)?):
            trigger?.stage = .latched(from: opener, selecting: true)
            return ([], .swallow)
        case (.button(policy.selectionButton, .dragged), .latched(_, true)?): return (movePointer(to: location, holding: modifiers), .swallow)
        case (.button(policy.selectionButton, .up), .latched(let opener, true)?):
            trigger?.stage = .latched(from: opener, selecting: false)
            return (trigger?.events(.click, at: location, holding: modifiers) ?? [], .swallow)
        case (.button(let pressed, let phase), .pressed(let button, let click)?) where pressed == button: return trackButton(button, click: click, phase: phase, in: sample)
        case (.button(policy.selectionButton, .down), .held?), (.button(policy.selectionButton, .down), .pressed?): return (trigger?.events(.advance, at: location, holding: modifiers) ?? [], .swallow)
        case (.button(let pressed, .down), _) where policy.triggerButtons.contains(pressed):
            let prior = cancelTrigger(at: location)
            trigger = replay.copy(using: copying).map { copy in open(.pressed(pressed, click: copy), at: sample) }
            return (prior + (trigger?.opening(at: location, holding: modifiers) ?? []), trigger == nil ? .passThrough : .swallow)
        case (.button, _), (.cancelled, _): return ([], .passThrough)
        }
    }

    private mutating func routeGesture(_ swipe: DockSwipe, in sample: TapEventSample, at now: Duration, claim: (GestureSender) -> GestureClaim?, copying: () -> Data?) -> TapRouting {
        let claim = context.gestureSenders[swipe.senderID].flatMap(claim)
        systemGestures.record(claim?.terminal, from: swipe.senderID, at: now, replay: &replay)
        let isClaimed = context.desktop.projection.claims(swipe.motion)
        return systemGestures.route(swipe, at: sample.timestamp, decidingAt: now, claim: isClaimed ? claim : nil, replay: &replay, copying: copying)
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
        case (_, let timing?) where policy.scrollToRaise: replay.scroll(timing, sender: sample.wheelSender, policy: policy.wheelRouting, raising: request, copying: copying)
        case (_, .some), (_, nil): .passThrough
        }
    }

    private mutating func drag(_ input: DragInput, copying: () -> Data? = { nil }) -> (events: [InputEvent], swallow: Bool) {
        let pending = dragMonitor.pendingButton
        let result = policy.drag.map { policy in dragMonitor.advance(input, policy: policy, over: context.dragTargets, copying: copying) }
        result?.returned?.submit(through: &replay, releasedBy: input.sample)
        captures.buttons.subtract(pending.map { button in dragMonitor.button == nil ? [button] : [] } ?? [])
        return (result?.events.map(InputEvent.dragHover) ?? [], result?.swallow == true)
    }

    // --- [KEYS] ------------------------------------------------------------------------

    private mutating func suspendKeyboard(in sample: TapEventSample) -> [InputEvent] {
        isBlocked = sample.reportsChange(of: policy.triggerModifiers) ? policy.holdsTrigger(sample.modifiers) : isBlocked
        return cancelSwitcher() + (trigger?.usesKeyboard == true ? cancelTrigger(at: pointer) : [])
    }

    private func repeated(_ event: InputEvent?) -> [InputEvent] {
        switch event {
        case .switcher(.acted(let action, from: .keys(let hold)))? where switcher?.hold == hold: switcher?.events(for: action) ?? []
        case .radial(let input)? where trigger?.invocation == input.invocation: [.radial(input)]
        default: []
        }
    }

    // --- [SWITCHER] --------------------------------------------------------------------

    mutating func cancelSwitcher() -> [InputEvent] { switcher.take()?.events(for: .cancel) ?? [] }

    mutating func pressSecured(_ shortcut: SystemShortcut, at now: Duration) -> [InputEvent]? {
        let sample = TapEventSample(kind: .keyDown, location: pointer, keyCode: shortcut.keyCode, flags: shortcut.flags, timestamp: now)
        let result = context.secureInputActive && acceptsSwitcher ? routeSwitcher(sample, pressing: shortcut, acceptsPresses: true) : nil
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
        let (direct, open) = context.desktop.bindings.switcherMatch(for: shortcut, reversing: policy.reverseModifiers)
        let hold = switcher?.hold ?? open.map { link, _ in SwitcherHold(shortcut: shortcut, link: link, beganAt: sample.timestamp, reversing: policy.reverseModifiers) }
        let direction = hold?.direction(of: shortcut.modifiers) ?? .next
        switch (switcher, hold) {
        case (nil, let hold?):
            let sides = hold.modifiers.map { modifier in sample.flags.intersection(modifier.sides) }.filter { !$0.isEmpty }
            switcher = SwitcherKeys(hold: hold, phase: .awaiting(previousSession: context.desktop.switcher?.session), openingSides: sides)
            return .began(hold, direction)
        case (let active?, _) where active.phase != .detached:
            let action = open.map { opened in SwitcherEvent.Action.cycle(slot: opened.slot, direction) } ?? heldSwitcherKey(shortcut, matching: direct, holding: active, direction: direction)
            switcher?.phase = action == .cancel || action == .commit ? .detached : active.phase
            return action.map { action in .acted(action, from: .keys(active.hold)) }
        case (nil, nil), (.some, _): return nil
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
        case (.some, _): nil
        case (nil, .tab): .navigate(direction)
        case (nil, let key):
            key.flatMap { key in SwitcherEvent.Action.keys[key] }
                ?? (commands[shortcut] ?? commands.first { key, _ in key.keyCode == pressed.keyCode && key.modifiers.union(held) == modifiers }?.value).map { command in .perform(command) }
        }
    }

    // --- [TRIGGERS] --------------------------------------------------------------------

    mutating func movePointer(to location: CGPoint, holding modifiers: Set<Modifier>) -> [InputEvent] {
        pointer = location
        let travelled = trigger?.travelled == true || trigger?.origin != location
        trigger?.travelled = travelled
        return trigger?.events(.move(), at: location, holding: modifiers) ?? []
    }

    mutating func dismiss(_ invocation: UUID?) { trigger = trigger?.invocation == invocation ? nil : trigger }

    private func open(_ stage: Trigger.Stage, at sample: TapEventSample, isDoubleTap: Bool = false) -> Trigger {
        Trigger(origin: sample.location, modifiers: sample.modifiers, target: context.desktop.focused, isDoubleTap: isDoubleTap, stage: stage)
    }

    private mutating func elapse(to sample: TapEventSample) -> [InputEvent] {
        switch trigger?.stage {
        case .pending(let deadline)? where sample.timestamp >= deadline:
            let timeout = policy.triggerKeyTimeout.flatMap { timeout in timeout > .zero ? deadline + timeout : nil }
            trigger?.stage = .held(until: timeout)
            let opened = trigger?.opening(at: sample.location, holding: sample.modifiers) ?? []
            return opened + (timeout.map { limit in sample.timestamp >= limit } == true ? cancelTrigger(at: sample.location) : [])
        case .held(let deadline?)? where sample.timestamp >= deadline: return cancelTrigger(at: sample.location)
        case .pending?, .held?, .pressed?, .latched?, nil: return []
        }
    }

    private mutating func trackModifier(in sample: TapEventSample) -> [InputEvent] {
        let isHeld = policy.holdsTrigger(sample.modifiers)
        let isReported = !policy.triggerModifiers.isEmpty && sample.reportsChange(of: policy.triggerModifiers)
        switch (trigger, trigger?.stage) {
        case (nil, _) where isReported && isHeld && !isBlocked:
            let isDoubleTap = releasedAt.map { last in sample.timestamp >= last && sample.timestamp - last <= policy.doubleTapInterval } == true
            trigger = open(.pending(until: sample.timestamp + policy.triggerDelay), at: sample, isDoubleTap: isDoubleTap)
            return elapse(to: sample)
        case (_, .latched(nil, _)?) where isReported && isHeld:
            isBlocked = true
            return cancelTrigger(at: sample.location)
        case (let active?, .held?) where isReported && !isHeld:
            releasedAt = sample.timestamp
            return release(active, at: sample)
        case (_, .pending?) where isReported && !isHeld:
            (trigger, releasedAt) = (nil, sample.timestamp)
            return []
        case (_, _):
            isBlocked = isBlocked && (isHeld || !isReported)
            return trigger?.events(.move(), at: sample.location, holding: sample.modifiers) ?? []
        }
    }

    private mutating func release(_ active: Trigger, at sample: TapEventSample) -> [InputEvent] {
        let latches =
            switch context.desktop.radialCommit {
            case .click: true
            case .release(let latches): latches && !active.travelled && sample.location == active.origin
            }
        var latched = active
        latched.stage = .latched(from: active.holding.button, selecting: false)
        trigger = latches ? latched : nil
        return active.events(.release, at: sample.location, holding: sample.modifiers)
    }

    private mutating func trackButton(_ button: MouseButton, click: Data?, phase: MouseButton.Phase, in sample: TapEventSample) -> (events: [InputEvent], routing: TapRouting) {
        let origin = trigger?.origin ?? sample.location
        let travel = CGVector(dx: sample.location.x - origin.x, dy: sample.location.y - origin.y)
        let moved = travel != .zero
        let isCrossing = moved && hypot(travel.dx, travel.dy) >= policy.dragThreshold
        let releases = context.desktop.radialCommit == RadialMenuStyle.Commit.release()
        let replayClick = releases && click != nil && !isCrossing
        let travelled = trigger?.travelled == true || moved || sample.delta != .zero
        trigger?.travelled = travelled
        switch phase {
        case .up where replayClick:
            trigger?.holding.click?.submit(through: &replay, releasedBy: sample)
            return (cancelTrigger(at: sample.location), .swallow)
        case .up: return (trigger.map { active in release(active, at: sample) } ?? [], .swallow)
        case .dragged where isCrossing || click == nil:
            trigger?.stage = .pressed(button, click: nil)
            return (trigger?.events(.move(by: click == nil ? sample.delta : travel), at: sample.location, holding: sample.modifiers) ?? [], .swallow)
        case .dragged, .down: return ([], .swallow)
        }
    }

    private mutating func cancelTrigger(at location: CGPoint) -> [InputEvent] {
        let active = trigger.take()
        isBlocked = isBlocked || active?.usesKeyboard == true && active?.holding.isLatched == false
        return active?.events(.cancel, at: location) ?? []
    }
}

enum TapRouting: Sendable {
    case passThrough
    case swallow
}

private struct HoldDurationLimit: Sendable {
    private var holds = Deque<(at: Duration, length: Duration)>()
    private var total = Duration.zero
    private var exceededCount = 0
    private var lastUpdate = Duration.zero
    private(set) var recovery: Duration?

    mutating func record(_ length: Duration, at now: Duration, policy: EventTapPolicy, penalty: Bool = false) -> Duration? {
        let countsTowardLimit = recovery == nil && length > .zero && (penalty || length >= policy.minimumHold)
        return countsTowardLimit ? accumulate(length, at: now, policy: policy) : nil
    }

    private mutating func accumulate(_ length: Duration, at now: Duration, policy: EventTapPolicy) -> Duration? {
        let expired = holds.prefix { held in now - held.at >= policy.holdWindow }
        total -= expired.reduce(.zero) { total, held in total + held.length }
        holds.removeFirst(expired.count)
        exceededCount = now - lastUpdate >= policy.holdWindow ? 0 : exceededCount
        lastUpdate = now
        total += length
        switch total {
        case ..<policy.holdLimit:
            holds.append((now, length))
            return nil
        default:
            let limit = policy.maximumRecoveryDelay
            let delays = sequence(first: policy.recoveryDelay) { prior in prior < limit ? prior + min(prior, limit - prior) : nil }
            let pause = delays.prefix(exceededCount + 1).max() ?? policy.recoveryDelay
            (recovery, exceededCount, total) = (now + pause, exceededCount + 1, .zero)
            holds.removeAll(keepingCapacity: true)
            return recovery
        }
    }

    mutating func recover(at now: Duration) -> Bool {
        let isDue = recovery.map { $0 <= now } == true
        (recovery, lastUpdate) = isDue ? (nil, now) : (recovery, lastUpdate)
        return isDue
    }
}

private struct SystemGestureHandoff: Sendable {
    private struct Route: Sendable {
        enum Stage: Sendable {
            case held(UUID, onset: Duration, until: Duration, isTerminal: Bool)
            case awaiting(UUID, onset: Duration, until: Duration)
            case owned(UUID, until: Duration? = nil)
        }

        let motion: DockSwipe.Motion
        let stage: Stage
        var last: Duration?

        var pending: (sequence: UUID?, deadline: Duration?) {
            switch stage {
            case .held(let id, _, let limit, _): (id, limit)
            case .awaiting(_, _, let limit): (nil, limit)
            case .owned(_, let tail): (nil, tail)
            }
        }

        func wait(for sender: UInt64, endedAt now: Duration, lasting interval: Duration) -> Wait? {
            switch stage {
            case .awaiting(_, let onset, let limit):
                let end = max(onset, min(limit, now))
                return Wait(sender: sender, motion: motion, range: onset...end, deadline: end + interval)
            case .held, .owned: return nil
            }
        }
    }

    private struct Wait: Sendable {
        let sender: UInt64
        let motion: DockSwipe.Motion
        let range: ClosedRange<Duration>
        let deadline: Duration
    }

    let interval: Duration
    private var routes: [UInt64: Route] = [:]
    private var spent: [Wait] = []

    init(holding interval: Duration) { self.interval = interval }

    var deadline: Duration? { chain(routes.values.lazy.compactMap(\.pending.deadline), spent.lazy.map(\.deadline)).min() }

    func owns(_ swipe: DockSwipe, at now: Duration) -> Bool {
        routes[swipe.senderID].map { route in
            let isCurrent = route.motion == swipe.motion && route.pending.deadline.map { limit in now < limit } != false
            return switch route.stage {
            case .awaiting: isCurrent && swipe.phase == .began
            case .held, .owned: isCurrent && swipe.phase != .began
            }
        } == true
    }

    mutating func retire(_ previous: [UInt64: GestureSender], replacedBy next: [UInt64: GestureSender], replay: inout TapReplay) {
        let retired = previous.keys.filter { previous[$0] != next[$0] }
        retired.forEach { replay.decide(routes.removeValue(forKey: $0)?.pending.sequence) }
        spent.removeAll { previous[$0.sender] != next[$0.sender] }
    }

    mutating func interrupt(submitting submits: Bool, replay: inout TapReplay) {
        routes.values.compactMap(\.pending.sequence).forEach { id in replay.decide(id, submits: submits) }
        routes.removeAll()
        spent.removeAll()
    }

    private mutating func end(_ sender: UInt64, at now: Duration, replay: inout TapReplay) {
        let ended = routes.removeValue(forKey: sender)
        replay.decide(ended?.pending.sequence)
        spent += [ended?.wait(for: sender, endedAt: now, lasting: interval)].compacted()
    }

    mutating func expire(at now: Duration, replay: inout TapReplay) {
        let due: [UInt64] = routes.compactMap { sender, route in route.pending.deadline.map { deadline in deadline <= now } == true ? sender : nil }
        due.forEach { sender in end(sender, at: now, replay: &replay) }
        spent.removeAll { wait in wait.deadline <= now }
    }

    mutating func record(_ gesture: TrackpadGestureEvent?, from sender: UInt64, at now: Duration, replay: inout TapReplay) {
        let current = routes[sender]
        switch (gesture, current?.stage) {
        case (let next?, .held(let id, let onset, _, let isTerminal)?)
        where next.phase == .began && current?.motion == next.dockMotion && next.session.onset <= onset && now < next.session.threshold + interval:
            replay.decide(id, submits: false)
            routes[sender] = isTerminal ? nil : next.dockMotion.map { motion in Route(motion: motion, stage: .owned(next.session.id), last: current?.last) }
        case (let next?, nil) where next.phase == .began:
            let limit = next.session.threshold + interval
            routes[sender] = now < limit ? next.dockMotion.map { motion in Route(motion: motion, stage: .awaiting(next.session.id, onset: next.session.onset, until: limit)) } : nil
        case (let next?, .owned(let id, let tail)?) where next.phase.isTerminal && id == next.session.id:
            let limit = next.receivedAt + interval
            let retained = next.phase == .ended && now < limit ? current : nil
            routes[sender] = retained.map { route in Route(motion: route.motion, stage: .owned(id, until: tail ?? limit), last: route.last) }
        case (let next?, .awaiting(let id, _, _)?) where next.phase.isTerminal && id == next.session.id: end(sender, at: next.receivedAt, replay: &replay)
        case (.some, _), (nil, _): return
        }
    }

    mutating func route(_ swipe: DockSwipe, at stamp: Duration, decidingAt now: Duration, claim: GestureClaim?, replay: inout TapReplay, copying: () -> Data?) -> TapRouting {
        let (sender, motion) = (swipe.senderID, swipe.motion)
        let (current, limit) = (routes[sender], stamp + interval)
        let isEarlier = current?.last.map { last in stamp < last } == true
        let isTracked: Bool =
            switch current?.stage {
            case .awaiting(let id, _, _)?: claim?.tracking == id
            case .owned(let id, let tail)?: claim?.tracking == id || tail != nil && claim?.tracking == nil && claim?.terminal?.session.id == id
            case .held?, nil: true
            }
        switch (swipe.phase, current?.stage) {
        case _ where claim == nil || !isTracked || interval <= .zero:
            end(sender, at: now, replay: &replay)
            return .passThrough
        case _ where isEarlier: return .passThrough
        case (.began, _) where spent.contains(where: { wait in wait.sender == sender && wait.motion == motion && wait.range.contains(stamp) }): return .passThrough
        case (.began, .awaiting(let session, let onset, _)?):
            let isOwned = stamp >= onset && current?.motion == motion && now < limit
            routes[sender] = isOwned ? Route(motion: motion, stage: .owned(session), last: stamp) : current
            return isOwned ? .swallow : .passThrough
        case (.began, _):
            end(sender, at: now, replay: &replay)
            let sequence = now < limit ? replay.hold(copying: copying) : nil
            routes[sender] = sequence.map { id in Route(motion: motion, stage: .held(id, onset: stamp, until: limit, isTerminal: false), last: stamp) }
            return sequence == nil ? .passThrough : .swallow
        case (let phase, .owned(let id, let tail)?) where current?.motion == motion:
            routes[sender] = phase.isTerminal ? nil : Route(motion: motion, stage: .owned(id, until: tail), last: stamp)
            return .swallow
        case (let phase, .held(let id, let onset, let until, false)?) where current?.motion == motion:
            let isCopied = replay.follow(id, copying: copying)
            routes[sender] = isCopied ? Route(motion: motion, stage: .held(id, onset: onset, until: until, isTerminal: phase.isTerminal), last: stamp) : nil
            return isCopied ? .swallow : .passThrough
        case (.changed, _), (.ended, _), (.cancelled, _): return .passThrough
        }
    }
}
