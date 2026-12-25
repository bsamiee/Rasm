internal import CasePaths
internal import CasePathsCore
internal import Concurrency
public import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
public import Keyboard
public import Pointer
internal import Synchronization
internal import Tagged
internal import Trackpad
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum TapRouting: Sendable {
    case passThrough
    case swallow
}

enum TapCondition: CaseIterable, Hashable, Sendable {
    case accessible
    case onConsole
}

public struct EventTapPolicy: Codable, Equatable, Sendable {
    public static let `default` = Self()

    var location = CGEventTapLocation.cgSessionEventTap.rawValue
    public var triggerModifier: Modifier? = .function
    public var triggerButton: MouseButton? = .center
    @Seconds public var doubleTapInterval = Duration.milliseconds(250)
    @Seconds public var triggerDelay: Duration = .zero
    @Seconds public var triggerKeyTimeout: Duration? = nil
    public var bypassTriggerKey = true
    public var dragThreshold = Double(DragMonitorPolicy.default.dragThreshold)
    public var interceptKeyChordsWhileTriggered = true
    public var escapeCancelsTrigger = true
    public var trackPointerMovement = true
    @Seconds public var holdLimit = Duration.seconds(1)
    @Seconds public var holdWindow = Duration.seconds(10)
    @Seconds public var recoveryDelay = Duration.seconds(5)
    @Seconds public var maximumRecoveryDelay = Duration.seconds(300)
    @Seconds public var systemGestureHoldDuration = Duration.milliseconds(40)
    @Seconds public var securedReleaseInterval = Duration.milliseconds(50)
    public var drag: DragMonitorPolicy? = .default

    public var tapLocation: CGEventTapLocation {
        get { CGEventTapLocation(rawValue: location) ?? .cgSessionEventTap }
        set { location = newValue.rawValue }
    }

    mutating func clamp() {
        doubleTapInterval = max(.zero, doubleTapInterval)
        triggerDelay = max(.zero, triggerDelay)
        triggerKeyTimeout = triggerKeyTimeout.map { time in max(.zero, time) }
        dragThreshold = max(0, dragThreshold)
        holdLimit = max(.milliseconds(10), holdLimit)
        holdWindow = max(holdLimit, holdWindow)
        recoveryDelay = max(.milliseconds(250), recoveryDelay)
        maximumRecoveryDelay = max(recoveryDelay, maximumRecoveryDelay)
        systemGestureHoldDuration = max(.zero, systemGestureHoldDuration)
        securedReleaseInterval = max(.milliseconds(10), securedReleaseInterval)
        drag?.clamp()
    }

    func replays(_ button: MouseButton) -> Bool { button == triggerButton || button == .left && drag.map { drag in !drag.moveModifiers.isEmpty || !drag.resizeModifiers.isEmpty } == true }

    func eventMask(keeping capturedButtons: Set<MouseButton>) -> CGEventMask {
        let observed = capturedButtons.union([triggerButton, drag?.spanButton].compactMap(\.self))
        let usesLeft = triggerModifier != nil || triggerButton != nil || drag != nil || capturedButtons.contains(.left)
        let groups: [(isEnabled: Bool, kinds: [CGEventType?])] = [
            (true, [.keyDown, .keyUp, .flagsChanged]), (usesLeft, [.leftMouseDown, .leftMouseDragged, .leftMouseUp]), (observed.contains(.right), [.rightMouseDown, .rightMouseDragged, .rightMouseUp]),
            (observed.contains(where: \.isAuxiliary), [.otherMouseDown, .otherMouseDragged, .otherMouseUp]), (systemGestureHoldDuration > .zero, [DockSwipe.eventType])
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
    var timestamp = Duration.zero
    var data: Data?
    var dockSwipe: DockSwipe?

    var modifiers: Set<Modifier> { flags.modifiers }

    var isDisableNotice: Bool { kind == .tapDisabledByTimeout || kind == .tapDisabledByUserInput }

    var buttonChange: MouseButton.Change? { MouseButton.Change(kind, buttonNumber: buttonNumber) }

    var synthesizesFunctionModifier: Bool { Key.Special.byCode[keyCode]?.synthesizesFunctionModifier == true }

    func mouseTrigger(_ phase: GesturePhase) -> InputEvent { .mouseTrigger(MouseTriggerEvent(phase: phase, location: location, delta: delta, modifiers: modifiers)) }
}

extension TapEventSample {
    init(_ kind: CGEventType, _ event: CGEvent, policy: EventTapPolicy, deliveredAt timestamp: Duration) {
        let keyCode: CGKeyCode =
            switch kind {
            case .keyDown, .keyUp, .flagsChanged: CGKeyCode(exactly: event.getIntegerValueField(.keyboardEventKeycode)) ?? Key.unmappedCode
            default: Key.unmappedCode
            }
        let dockSwipe = kind == DockSwipe.eventType ? DockSwipe(event) : nil
        self.init(
            kind: kind, location: event.location, delta: CGVector(dx: event.getDoubleValueField(.mouseEventDeltaX), dy: event.getDoubleValueField(.mouseEventDeltaY)), keyCode: keyCode,
            isAutoRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0, buttonNumber: event.getIntegerValueField(.mouseEventButtonNumber), flags: event.flags,
            timestamp: kind == .tapDisabledByTimeout || kind == .tapDisabledByUserInput ? timestamp : event.uptime(readAt: timestamp), dockSwipe: dockSwipe)
        let replayable =
            switch buttonChange {
            case .button(let button, .down), .button(let button, .up): policy.replays(button)
            case .button(_, .dragged), .cancelled, nil: dockSwipe != nil
            }
        data = replayable ? event.data.map { $0 as Data } : nil
    }
}

struct TapContext: Equatable, Sendable {
    struct Desktop: Equatable, Sendable {
        var modalLayerActive = false
        var switcher: SwitcherState.Input?
        var bindings = BindingStore<SystemShortcut>()
        var displays: [Display] = []
        var zones: [Display.ID: ZoneLayout] = [:]
        var dropZones: [Display.ID: DragEnvironmentSnapshot.DropPrecedence] = [:]
    }

    var secureInputActive = false
    var missionControlActive = false
    var windows: [WindowRecord] = []
    var legends: [CGKeyCode: Character] = [:]
    var desktop = Desktop()

    mutating func replace(_ id: CGWindowID, with record: WindowRecord?) { windows = windows.compactMap { window in window.id == id ? record : window } }

    fileprivate var dragTargets: DragEnvironmentSnapshot {
        DragEnvironmentSnapshot(displays: desktop.displays, zonesByDisplay: desktop.zones, windows: windows, dropZonesByDisplay: desktop.dropZones, missionControlActive: missionControlActive)
    }
}

private struct HoldMeter: Sendable {
    private struct Hold: Sendable {
        let at: Duration
        let length: Duration
    }

    private static let negligible = Duration.milliseconds(5)

    private var holds: [Hold] = []
    private var trips = 0
    private var calmSince = Duration.zero
    private(set) var recovery: Duration?

    mutating func record(_ length: Duration, at now: Duration, policy: EventTapPolicy) -> Duration? {
        let isNegligible = length < Self.negligible
        calmSince = isNegligible ? calmSince : now
        trips = recovery == nil && now - calmSince >= policy.holdWindow ? 0 : trips
        holds = holds.filter { hold in hold.at + policy.holdWindow > now } + (isNegligible ? [] : [Hold(at: now, length: length)])
        let isSpent = recovery == nil && holds.reduce(.zero) { held, hold in held + hold.length } >= policy.holdLimit
        return isSpent ? trip(until: now + min(policy.maximumRecoveryDelay, policy.recoveryDelay * (1 << min(trips, 16)))) : nil
    }

    private mutating func trip(until due: Duration) -> Duration {
        (holds, trips, recovery) = ([], trips + 1, due)
        return due
    }

    mutating func recover(at now: Duration) -> Bool {
        let isDue = recovery.map { due in due <= now } ?? false
        (calmSince, recovery) = isDue ? (now, nil) : (calmSince, recovery)
        return isDue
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
    @CasePathable @dynamicMemberLookup fileprivate enum ModifierTrigger: Sendable {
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
        enum Phase: Sendable {
            case awaiting(previousSession: UInt64?)
            case presented
            case detached
        }

        let hold: SwitcherHold
        var phase: Phase
        var precedingFlags: CGEventFlags

        var acceptsNavigation: Bool {
            switch phase {
            case .awaiting, .presented: true
            case .detached: false
            }
        }

        mutating func observe(_ input: SwitcherState.Input?) {
            phase =
                switch phase {
                case .detached: .detached
                case _ where input?.hold == hold: .presented
                case .awaiting(let session) where input?.session == session: phase
                case .awaiting, .presented: .detached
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
    private(set) var context: TapContext
    private(set) var pointer = CGPoint.zero
    private var dragMonitor = DragMonitor()
    private var modifier = ModifierTrigger.released(lastAt: nil)
    private var button: ButtonTrigger?
    private var systemGestures = SystemGestureHandoff()
    private var holds = HoldMeter()
    private var pendingEnable = false
    private var capturedKeys: Set<CGKeyCode> = []
    fileprivate private(set) var capturedButtons: Set<MouseButton> = []
    private var switcher: SwitcherKeys?
    private var securedReleaseCheck: Duration?
    private var replays: [Data] = []
    private var functionHeld = false

    init(policy: EventTapPolicy, context: TapContext = TapContext(), id: UUID = UUID(), retiring previous: Self? = nil, preserveCaptures: Bool = false) {
        self.id = id
        self.policy = policy
        self.context = previous?.context ?? context
        pointer = previous?.pointer ?? .zero
        holds = previous?.holds ?? HoldMeter()
        capturedKeys = preserveCaptures ? previous?.capturedKeys ?? [] : []
        capturedButtons = preserveCaptures ? previous?.capturedButtons ?? [] : []
    }

    var isCutOff: Bool { holds.recovery != nil }
    var admitsKeys: Bool { !isCutOff && !context.secureInputActive }
    private var isTriggered: Bool { modifier.held != nil || button != nil }

    fileprivate var deadline: Duration? {
        let trigger: Duration? =
            switch modifier {
            case .pending(_, _, _, let deadline): deadline
            case .held(_, let deadline): deadline
            case .released, .blockedUntilRelease: nil
            }
        return [trigger, systemGestures.deadline, policy.drag.flatMap(dragMonitor.restDeadline), context.secureInputActive ? securedReleaseCheck : holds.recovery].compactMap(\.self).min()
    }

    fileprivate func capturedKey(_ code: CGKeyCode) -> Bool { capturedKeys.contains(code) }

    // --- [ADMISSION]

    mutating func adopt(_ next: TapContext) -> [InputEvent] {
        let previous = exchange(&context, with: next)
        let isSecured = next.secureInputActive && !previous.secureInputActive
        let isCovered = next.desktop.modalLayerActive && !previous.desktop.modalLayerActive
        pendingEnable = pendingEnable || previous.secureInputActive && !next.secureInputActive
        switch (isSecured, isCovered) {
        case (true, _):
            let events = cancelSwitcher() + reset() + drag(.cancel).events
            modifier = .released(lastAt: nil)
            _ = retireSystemGestures()
            return events
        case (false, true): return (next.desktop.switcher == nil ? cancelSwitcher() : []) + cancel(at: pointer) + drag(.cancel).events
        case (false, false): return next.dragTargets == previous.dragTargets ? [] : drag(.refresh(at: nil)).events
        }
    }

    private mutating func reset() -> [InputEvent] {
        (capturedKeys, capturedButtons) = ([], [])
        return suspend(at: pointer)
    }

    // --- [HOLDS]

    mutating func recordHold(_ length: Duration, at now: Duration) -> [InputEvent] {
        holds.record(length, at: now, policy: policy).map { until in [.eventTapCutOff(until: until)] + reset() + cancelSwitcher() + drag(.cancel).events } ?? []
    }

    mutating func takeRecovery(at now: Duration) -> (enables: Bool, events: [InputEvent]) {
        let isRestored = !context.secureInputActive && holds.recover(at: now)
        let enables = !context.secureInputActive && !isCutOff && exchange(&pendingEnable, with: false)
        return (isRestored || enables, isRestored ? [.eventTapRestored] : [])
    }

    // --- [ROUTING]

    mutating func step(_ sample: TapEventSample, at now: Duration? = nil, acceptsHeldKeys: Bool = true) -> (events: [InputEvent], routing: TapRouting, replay: [Data]) {
        pendingEnable = pendingEnable || sample.isDisableNotice
        switch (context.secureInputActive, sample.kind) {
        case (false, _): return route(sample, at: now ?? sample.timestamp, acceptsHeldKeys: acceptsHeldKeys)
        case (true, .flagsChanged): return (followSecured(sample, acceptsPresses: acceptsHeldKeys).events, .passThrough, [])
        case (true, _): return ([], .passThrough, [])
        }
    }

    mutating func pressSecured(_ shortcut: SystemShortcut, at now: Duration) -> [InputEvent]? {
        let press = context.secureInputActive ? TapEventSample(kind: .keyDown, location: pointer, keyCode: shortcut.keyCode, flags: shortcut.flags, timestamp: now) : nil
        return press.map { press in followSecured(press, acceptsPresses: true) }.flatMap { followed in followed.consumesKey ? followed.events : nil }
    }

    private mutating func followSecured(_ sample: TapEventSample, acceptsPresses: Bool) -> (events: [InputEvent], consumesKey: Bool) {
        let followed = switcher == nil && sample.kind != .keyDown ? ([], false) : routeSwitcher(sample, acceptsPresses: acceptsPresses)
        securedReleaseCheck = switcher == nil ? nil : sample.timestamp + policy.securedReleaseInterval
        return followed
    }

    private mutating func route(_ sample: TapEventSample, at now: Duration, acceptsHeldKeys: Bool) -> (events: [InputEvent], routing: TapRouting, replay: [Data]) {
        let (trigger, dragPolicy, modalLayerActive) = (policy.triggerModifier, policy.drag, context.desktop.modalLayerActive)
        let change = sample.buttonChange
        switch (sample.kind, change) {
        case (.keyDown, _) where !sample.isAutoRepeat: capturedKeys.remove(sample.keyCode)
        case (_, .button(let button, .down)): capturedButtons.remove(button)
        default: ()
        }
        let isCaptured =
            switch (sample.kind, change) {
            case (.keyDown, _): sample.isAutoRepeat && capturedKeys.contains(sample.keyCode)
            case (.keyUp, _): capturedKeys.remove(sample.keyCode) != nil
            case (_, .button(let button, .dragged)): capturedButtons.contains(button)
            case (_, .button(let button, .up)): capturedButtons.remove(button) != nil
            default: false
            }
        let unclaimed: TapRouting = isCaptured ? .swallow : .passThrough
        let keyboardBlocked = isCutOff || sample.isDisableNotice
        let acceptsPresses = acceptsHeldKeys && (!modalLayerActive || context.desktop.switcher != nil)
        let (keyboardEvents, consumesKey) = keyboardBlocked ? (cancelSwitcher(), false) : routeSwitcher(sample, acceptsPresses: acceptsPresses)
        let isBlocked = keyboardBlocked || modalLayerActive || switcher != nil || consumesKey
        let isTriggerButton = change?.button != nil && change?.button == policy.triggerButton && !(dragPolicy.map { dragMonitor.capturesSpanButton(change, policy: $0) } ?? false)
        let isEscape = policy.escapeCancelsTrigger && sample.kind == .keyDown && sample.keyCode == Key.Special.escape.codes.key
        pointer = sample.isDisableNotice ? pointer : sample.location
        let due = isBlocked ? [] : elapse(to: sample)
        let dockSwipe = sample.kind == DockSwipe.eventType ? sample.dockSwipe : nil
        let systemGesture = dockSwipe.map { swipe in systemGestures.route(swipe, in: sample, at: now, holding: policy.systemGestureHoldDuration, admitting: !isBlocked && swipe.senderID != 0) }
        let (events, routing, replay): ([InputEvent], TapRouting, [Data]) =
            switch (sample.kind, systemGesture) {
            case (.tapDisabledByTimeout, _), (.tapDisabledByUserInput, _):
                (suspend(at: pointer) + (isCutOff ? [] : recordHold(policy.holdLimit * 2 / 5, at: now)), .passThrough, retireSystemGestures())
            case (_, (let routing, let replay)?): (isBlocked ? cancel(at: sample.location) : [], routing, replay)
            case _ where consumesKey: (cancel(at: sample.location), .swallow, [])
            case _ where isBlocked: (cancel(at: sample.location), unclaimed, [])
            case (.flagsChanged, _) where trigger != .function || !sample.synthesizesFunctionModifier: (trigger.map { trackModifier($0, in: sample) } ?? [], unclaimed, [])
            case (.leftMouseDown, _) where isTriggered: ([.radialCycleAdvance], .swallow, [])
            case _ where isTriggerButton: trackButton(change, in: sample, unclaimed: unclaimed)
            case (.keyDown, _) where policy.bypassTriggerKey && modifier.pending != nil: (enter(.blockedUntilRelease), unclaimed, [])
            case (.keyDown, _) where isEscape && isTriggered: (cancel(at: sample.location), .swallow, [])
            case (.keyDown, _) where policy.interceptKeyChordsWhileTriggered && isTriggered && sample.keyCode != Key.unmappedCode:
                (sample.isAutoRepeat ? [] : [.keyChord(SystemShortcut(keyCode: sample.keyCode, flags: sample.flags, functionHeld: functionHeld))], .swallow, [])
            default: ([], unclaimed, [])
            }
        switch (modifier, trigger, sample.kind) {
        case (.blockedUntilRelease, let trigger?, .flagsChanged) where (trigger != .function || !sample.synthesizesFunctionModifier) && !sample.flags.contains(trigger.flag):
            modifier = .released(lastAt: nil)
        default: ()
        }
        let isInterrupted = isBlocked || isTriggered || isTriggerButton || isEscape
        let dragged = drag(isInterrupted ? .cancel : sample.kind == .null ? .refresh(at: sample.timestamp) : .tap(sample))
        replays = isInterrupted && change == .button(.left, .up) ? [] : replays
        let disposition: TapRouting = dragged.swallow ? .swallow : routing
        switch (disposition, sample.kind, change) {
        case (.swallow, .keyDown, _): capturedKeys.insert(sample.keyCode)
        case (.swallow, _, .button(let button, .down)): capturedButtons.insert(button)
        default: ()
        }
        let released = systemGestures.release(at: now)
        return (due + events + dragged.events + keyboardEvents, disposition, replay + takeReplays() + released)
    }

    private mutating func drag(_ input: DragInput) -> (events: [InputEvent], swallow: Bool) {
        let targets = context.dragTargets
        let advanced = policy.drag.map { drag in dragMonitor.advance(input, policy: drag, over: targets) }
        let replay = advanced?.replay ?? []
        capturedButtons = replay.isEmpty ? capturedButtons : capturedButtons.subtracting([.left])
        replays += replay
        return (advanced?.events.map(InputEvent.dragHover) ?? [], advanced?.swallow ?? false)
    }

    mutating func takeReplays() -> [Data] { exchange(&replays, with: []) }

    mutating func recordAppGesture(_ gesture: TrackpadGestureEvent, at now: Duration) -> [Data] { systemGestures.record(gesture, at: now, holding: policy.systemGestureHoldDuration) }

    // --- [SWITCHER]

    mutating func cancelSwitcher() -> [InputEvent] { switcher.take().map { tracked in [.switcherKey(.cancel(tracked.hold))] } ?? [] }

    private mutating func routeSwitcher(_ sample: TapEventSample, acceptsPresses: Bool) -> (events: [InputEvent], consumesKey: Bool) {
        let modifiers: Set<Modifier> =
            switch sample.kind {
            case .flagsChanged, .keyDown, .keyUp: sample.modifiers
            default: []
            }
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
        switcher?.observe(context.desktop.switcher)
        switch sample.kind {
        case .flagsChanged where tracksRelease: switcher?.precedingFlags = sample.flags
        default: ()
        }
        let leading = released.map { hold in [InputEvent.switcherKey(acceptsPresses ? .release(hold) : .latch(hold))] } ?? []
        let pressed: SwitcherKeyEvent?
        switch sample.kind {
        case .keyDown where acceptsPresses && sample.keyCode != Key.unmappedCode:
            let shortcut = SystemShortcut(keyCode: sample.keyCode, flags: sample.flags, functionHeld: functionHeld)
            pressed = switcher != nil || !shortcut.flags.isEmpty ? switcherPress(sample, shortcut: shortcut) : nil
        default: pressed = nil
        }
        switch pressed {
        case .cancel, .commit: switcher?.phase = .detached
        default: ()
        }
        return (leading + (pressed.map { key in [.switcherKey(key)] } ?? []), pressed != nil)
    }

    private mutating func switcherPress(_ sample: TapEventSample, shortcut: SystemShortcut) -> SwitcherKeyEvent? {
        let (modifiers, bindings) = (shortcut.modifiers, context.desktop.bindings)
        let exact = bindings.link(matching: shortcut)
        let forward = SystemShortcut(keyCode: sample.keyCode, modifiers: modifiers.subtracting([.shift]))
        let open: BindingLink<SystemShortcut>? = (exact ?? (modifiers.contains(.shift) ? bindings.link(matching: forward) : nil)).flatMap { link in
            switch link.command {
            case .switcher(.open) where !link.trigger.modifiers.isEmpty: link
            default: nil
            }
        }
        let shiftIsHold = switcher?.hold.modifiers.contains(.shift) ?? (open?.trigger.modifiers == [.shift])
        let direction: SwitcherNavigation = modifiers.contains(.shift) && !shiftIsHold ? .previous : .next
        let event: SwitcherKeyEvent?
        switch (switcher, open, sample.isAutoRepeat) {
        case (nil, let link?, false):
            let hold = SwitcherHold(bindingID: link.id, shortcut: link.trigger, beganAt: sample.timestamp)
            switcher = SwitcherKeys(hold: hold, phase: .awaiting(previousSession: context.desktop.switcher?.session), precedingFlags: sample.flags)
            event = .begin(hold: hold, binding: link, direction: direction)
        case (let active?, _, _) where active.acceptsNavigation:
            let local = SystemShortcut(keyCode: sample.keyCode, modifiers: modifiers.subtracting(active.hold.modifiers))
            let command = exact?.command ?? bindings.link(matching: local)?.command
            event =
                open.map { link in .cycle(hold: active.hold, binding: link, direction: direction) }
                ?? heldSwitcherKey(sample, modifiers: modifiers, hold: active.hold, binding: command, direction: direction)
        case (nil, _, _), (.some, _, _): event = nil
        }
        return event
    }

    private func heldSwitcherKey(_ sample: TapEventSample, modifiers flags: Set<Modifier>, hold: SwitcherHold, binding: WindowCommand?, direction: SwitcherNavigation) -> SwitcherKeyEvent? {
        let actions = context.legends[sample.keyCode].map { key in SystemWindowCommand.allCases.filter { action in action.switcherShortcut.key == key } } ?? []
        let action = actions.first { command in command.switcherShortcut.modifiers == flags } ?? actions.first { command in command.switcherShortcut.modifiers.union(hold.modifiers) == flags }
        return switch (binding, sample.keyCode) {
        case (.switcher(.move(let step)), _): .move(hold: hold, direction: step)
        case (.switcher(.perform(let command)), _): sample.isAutoRepeat ? nil : .perform(hold: hold, command: command)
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

    // --- [TRIGGERS]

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
        switch (modifier, sample.flags.contains(trigger.flag)) {
        case (.released(let last), true):
            enter(
                .pending(
                    trigger, isDoubleTap: last.map { last in sample.timestamp >= last && sample.timestamp - last <= policy.doubleTapInterval } ?? false, active: sample.modifiers,
                    until: sample.timestamp + policy.triggerDelay)) + elapse(to: sample)
        case (.held, false):
            enter(
                .released(lastAt: sample.timestamp),
                emitting: [.modifierTrigger(ModifierTriggerEvent(modifier: trigger, phase: .ended, cursorLocation: sample.location, activeModifiers: sample.modifiers))])
        case (.pending, false): enter(.released(lastAt: sample.timestamp))
        case (.blockedUntilRelease, false): enter(.released(lastAt: nil))
        case (.released, false), (.held, true), (.pending, true), (.blockedUntilRelease, true): []
        }
    }

    private mutating func trackButton(_ change: MouseButton.Change?, in sample: TapEventSample, unclaimed: TapRouting) -> ([InputEvent], TapRouting, [Data]) {
        let (next, phase, routing, clicks): (ButtonTrigger?, GesturePhase?, TapRouting, [Data]) =
            switch (button, change, sample.data) {
            case (nil, .button(_, .down), let data?): (.pressed(origin: sample.location, click: data), .began, .swallow, [])
            case (.pressed(let origin, _), .button(_, .dragged), _) where hypot(sample.location.x - origin.x, sample.location.y - origin.y) >= policy.dragThreshold: (.dragging, .changed, .swallow, [])
            case (.dragging, .button(_, .dragged), _): (.dragging, .changed, .swallow, [])
            case (.pressed(_, let click), .button(_, .up), let data?): (nil, .cancelled, .swallow, [click, data])
            case (.pressed, .button(_, .up), nil): (nil, .cancelled, .swallow, [])
            case (.dragging, .button(_, .up), _): (nil, .ended, .swallow, [])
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
        let buttonEvent = button.take().map { _ in InputEvent.mouseTrigger(MouseTriggerEvent(phase: .cancelled, location: location)) }
        return [modifierEvent, buttonEvent].compactMap(\.self)
    }

    private mutating func suspend(at location: CGPoint) -> [InputEvent] {
        functionHeld = false
        return cancel(at: location)
    }

    // --- [RETIREMENT]

    mutating func retire() -> [InputEvent] { cancelSwitcher() + suspend(at: pointer) + drag(.cancel).events }

    fileprivate mutating func retireSystemGestures() -> [Data] { systemGestures.release() }
}

struct EventTapClient: Sendable {
    struct Tap: Sendable {
        let stop: @Sendable () -> Void
        let setEnabled: @Sendable (Bool) -> Void
        let isEnabled: @Sendable () -> Bool
        var replay: @Sendable (Data) -> Void = { _ in }
    }

    private static let replayMarker = Int64.random(in: 1 ... .max)

    var start: @Sendable (CGEventTapLocation, CGEventMask, CGEventTapOptions, @escaping @Sendable (CGEventType, CGEvent) -> Bool) throws(WindowControlError) -> Tap
    var isSecureInputActive: @Sendable () -> Bool = { false }
    var heldFlags: @Sendable () -> CGEventFlags = { [] }
    var uptime: @Sendable () -> Duration

    static let live = Self(
        start: { location, mask, options, handler throws(WindowControlError) in
            let tap = try WindowControlError.catching {
                try EventTap(.location(location), eventsOfInterest: mask, options: options) { _, kind, event in
                    event.getIntegerValueField(.eventSourceUserData) == replayMarker || !handler(kind, event) ? event : nil
                }
            }
            return Tap(
                stop: { tap.invalidate() }, setEnabled: { isEnabled in tap.isEnabled = isEnabled }, isEnabled: { tap.isEnabled },
                replay: { data in
                    switch CGEvent(withDataAllocator: nil, data: data as CFData) {
                    case let event?:
                        event.setIntegerValueField(.eventSourceUserData, value: replayMarker)
                        event.post(tap: location)
                    case nil: ()
                    }
                })
        }, isSecureInputActive: { CGEventSource.isSecureInputEnabled }, heldFlags: { CGEventSource.flagsState(.hidSystemState) }, uptime: { SuspendingClock().systemEpoch.duration(to: .now) })
}

final class EventTapRouter: Sendable {
    private struct Wake {
        let deadline: Duration
        let task: Task<Void, Never>
    }

    private struct State {
        var machine: TapRouterState
        var tap: EventTapClient.Tap?
        var pointer: EventTapClient.Tap?
        var followsPointer = false
        var unmet: Set<TapCondition> = []
        var timer: Wake?
    }

    private enum Delivery {
        case native(CGEventType, CGEvent, source: UUID)
        case wake(at: Duration, source: UUID)

        func sample(in machine: TapRouterState, at now: Duration, heldFlags: () -> CGEventFlags) -> TapEventSample? {
            switch self {
            case .native(let kind, let event, let source) where source == machine.id && machine.context.secureInputActive:
                TapEventSample(kind: kind, location: machine.pointer, flags: kind == .flagsChanged ? event.flags : [], timestamp: now)
            case .native(let kind, let event, let source) where source == machine.id: TapEventSample(kind, event, policy: machine.policy, deliveredAt: now)
            case .wake(let deadline, let source) where source == machine.id && deadline == machine.deadline && machine.context.secureInputActive:
                TapEventSample(kind: .flagsChanged, location: machine.pointer, flags: heldFlags(), timestamp: deadline)
            case .wake(let deadline, let source) where source == machine.id && deadline == machine.deadline: TapEventSample(kind: .null, location: machine.pointer, timestamp: deadline)
            case .native, .wake: nil
            }
        }
    }

    let pointerMoves = Broadcast<InputEvent>()
    private let client: EventTapClient
    private let broadcast: Broadcast<InputEvent>
    private let acceptsHeldKeys: @Sendable () -> Bool
    private let clock: any Clock<Duration>
    private let state: Mutex<State>

    init(
        broadcast: Broadcast<InputEvent>, policy: EventTapPolicy = .default, context: TapContext = TapContext(), acceptsHeldKeys: @escaping @Sendable () -> Bool = { true },
        clock: any Clock<Duration> = SuspendingClock(), client: EventTapClient = .live
    ) {
        self.client = client
        self.broadcast = broadcast
        self.acceptsHeldKeys = acceptsHeldKeys
        self.clock = clock
        state = Mutex(State(machine: TapRouterState(policy: policy, context: context)))
    }

    deinit { stop() }

    var isRunning: Bool { state.withLock { current in current.tap != nil } }
    var isAdmitted: Bool { state.withLock { current in current.unmet.isEmpty } }
    var admitsHeldInput: Bool { acceptsHeldKeys() && state.withLock { current in current.tap != nil && current.machine.admitsKeys } }

    func capturedKey(_ code: CGKeyCode) -> Bool { state.withLock { current in current.tap != nil && current.machine.admitsKeys && current.machine.capturedKey(code) } }

    // --- [LIFECYCLE]

    func start(policy: EventTapPolicy? = nil) throws(WindowControlError) {
        let (policy, buttons, isCurrent, isAdmitted, follows) = state.withLock { current in
            let next = policy ?? current.machine.policy
            return (next, current.machine.capturedButtons, current.tap != nil && next == current.machine.policy, current.unmet.isEmpty, current.followsPointer)
        }
        switch (isCurrent, isAdmitted) {
        case (true, _): ()
        case (false, false): replace(with: nil, pointer: nil, policy: policy, id: UUID(), preservingCaptures: false)
        case (false, true):
            let id = UUID()
            let pointer = try policy.trackPointerMovement ? pointerTap(at: policy.tapLocation) : nil
            let tap = try client.start(policy.tapLocation, policy.eventMask(keeping: buttons), .defaultTap) { [weak self] kind, event in self?.route(.native(kind, event, source: id)) == .swallow }
            pointer?.setEnabled(follows)
            replace(with: tap, pointer: pointer, policy: policy, id: id, preservingCaptures: true)
        }
        refresh()
    }

    private func pointerTap(at location: CGEventTapLocation) throws(WindowControlError) -> EventTapClient.Tap {
        try client.start(location, 1 << CGEventType.mouseMoved.rawValue, .listenOnly) { [pointerMoves, client] kind, event in
            (kind == .mouseMoved ? pointerMoves : nil)?.yield(.pointerMoved(location: event.location, timestamp: event.uptime(readAt: client.uptime())))
            return false
        }
    }

    func setCondition(_ condition: TapCondition, isMet: Bool) {
        let isAdmitted = state.withLock { current in
            current.unmet = isMet ? current.unmet.subtracting([condition]) : current.unmet.union([condition])
            return current.unmet.isEmpty
        }
        switch isAdmitted {
        case true: ()
        case false: stop()
        }
    }

    func stop() {
        let (policy, isIdle) = state.withLock { current in (current.machine.policy, current.tap == nil && current.timer == nil) }
        switch isIdle {
        case true: ()
        case false: replace(with: nil, pointer: nil, policy: policy, id: UUID(), preservingCaptures: false)
        }
    }

    private func replace(with tap: EventTapClient.Tap?, pointer: EventTapClient.Tap?, policy: EventTapPolicy, id: UUID, preservingCaptures: Bool) {
        let (former, packets) = state.withLock { current in
            current.machine.retire().forEach(broadcast.yield)
            let packets = current.machine.takeReplays() + (current.machine.context.secureInputActive ? [] : current.machine.retireSystemGestures())
            let machine = TapRouterState(policy: policy, id: id, retiring: current.machine, preserveCaptures: preservingCaptures)
            let former = exchange(&current, with: State(machine: machine, tap: tap, pointer: pointer, followsPointer: current.followsPointer, unmet: current.unmet))
            former.timer?.task.cancel()
            return (former, packets)
        }
        packets.forEach { packet in former.tap?.replay(packet) }
        [former.tap, former.pointer].forEach { tap in tap?.stop() }
    }

    // --- [CONTEXT]

    func update(_ edit: @Sendable (inout TapContext) -> Void) {
        let (tap, enabling, packets) = state.withLock { current in
            var context = current.machine.context
            edit(&context)
            current.machine.adopt(context).forEach(broadcast.yield)
            return (current.tap, recover(&current, at: client.uptime()), current.machine.takeReplays())
        }
        enabling?.setEnabled(true)
        packets.forEach { packet in tap?.replay(packet) }
    }

    func refresh() {
        let isSecured = client.isSecureInputActive()
        update { context in context.secureInputActive = isSecured }
        let (tap, pointer) = state.withLock { current in (current.machine.admitsKeys ? current.tap : nil, current.followsPointer ? current.pointer : nil) }
        [tap, pointer].compactMap(\.self).filter { tap in !tap.isEnabled() }.forEach { tap in tap.setEnabled(true) }
    }

    func followPointer(_ follows: Bool) {
        let pointer = state.withLock { current in exchange(&current.followsPointer, with: follows) == follows ? nil : current.pointer }
        pointer?.setEnabled(follows)
    }

    // --- [ROUTING]

    @discardableResult private func route(_ delivery: Delivery) -> TapRouting {
        let entered = client.uptime()
        let accepts = acceptsHeldKeys()
        let routed = state.withLock { current in
            let now =
                switch delivery {
                case .native: entered
                case .wake(let deadline, _): deadline
                }
            return delivery.sample(in: current.machine, at: now, heldFlags: client.heldFlags).map { sample in
                let step = current.machine.step(sample, at: now, acceptsHeldKeys: accepts)
                let cut = current.machine.recordHold(client.uptime() - entered, at: entered)
                (step.events + cut).forEach(broadcast.yield)
                let recovered = recover(&current, at: now)
                return (routing: step.routing, replay: step.replay + current.machine.takeReplays(), tap: current.tap, recovered: recovered, disabled: current.machine.isCutOff ? current.tap : nil)
            }
        }
        routed?.disabled?.setEnabled(false)
        routed?.recovered?.setEnabled(true)
        routed?.replay.forEach { packet in routed?.tap?.replay(packet) }
        return routed?.routing ?? .passThrough
    }

    func pressSecured(_ shortcut: SystemShortcut) -> Bool {
        state.withLock { current in
            let now = client.uptime()
            let events = current.tap == nil ? nil : current.machine.pressSecured(shortcut, at: now)
            events?.forEach(broadcast.yield)
            reschedule(&current, at: now)
            return events != nil
        }
    }

    func recordAppGesture(_ gesture: TrackpadGestureEvent) {
        let (tap, packets) = state.withLock { current in
            let now = client.uptime()
            let packets = current.machine.context.secureInputActive ? [] : current.machine.recordAppGesture(gesture, at: now)
            reschedule(&current, at: now)
            return (current.tap, packets)
        }
        packets.forEach { packet in tap?.replay(packet) }
    }

    func cancelSwitcher() { state.withLock { current in current.machine.cancelSwitcher().forEach(broadcast.yield) } }

    private func recover(_ current: inout State, at now: Duration) -> EventTapClient.Tap? {
        let (enables, events) = current.machine.takeRecovery(at: now)
        events.forEach(broadcast.yield)
        reschedule(&current, at: now)
        return enables ? current.tap : nil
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
