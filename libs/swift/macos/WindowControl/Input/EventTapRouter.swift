internal import CasePaths
internal import CasePathsCore
internal import Clocks
internal import Concurrency
public import CoreGraphics
internal import Desktop
public import Encoding
internal import Foundation
public import Keyboard
internal import OrderedCollections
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

extension CGEventType { fileprivate var isDisableNotice: Bool { self == .tapDisabledByTimeout || self == .tapDisabledByUserInput } }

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

    var buttonChange: MouseButton.Change? { MouseButton.Change(kind, buttonNumber: buttonNumber) }

    var synthesizesFunctionModifier: Bool { Key.Special.byCode[keyCode]?.synthesizesFunctionModifier == true }

    func mouseTrigger(_ phase: GesturePhase, from origin: CGPoint? = nil) -> InputEvent {
        let movement = origin.map { CGVector(dx: location.x - $0.x, dy: location.y - $0.y) } ?? delta
        return .mouseTrigger(MouseTriggerEvent(phase: phase, location: location, delta: movement, modifiers: modifiers))
    }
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
            timestamp: event.uptime(readAt: timestamp), dockSwipe: dockSwipe)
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
        var creationRanks: [WindowSnapshot.ID: Int] = [:]
        var zones: [Display.ID: ZoneLayout] = [:]
        var dropZones: [Display.ID: DragEnvironmentSnapshot.DropPrecedence] = [:]
    }

    var secureInputActive = false
    var missionControlActive = false
    var windows: [WindowRecord] = []
    var switcherShortcuts: OrderedDictionary<SystemShortcut, SystemWindowCommand> = [:]
    var desktop = Desktop() {
        didSet {
            let ranks = desktop.creationRanks
            windows =
                oldValue.creationRanks == ranks
                ? windows
                : windows.filter { window in
                    let id = WindowSnapshot.ID(rawValue: window.id)
                    return oldValue.creationRanks[id] == nil || oldValue.creationRanks[id] == ranks[id]
                }
        }
    }

    mutating func replace(_ id: CGWindowID, with record: WindowRecord?) { windows = windows.compactMap { window in window.id == id ? record : window } }

    fileprivate func commands(holding hold: SwitcherHold) -> [SystemShortcut: SystemWindowCommand] {
        let held = hold.modifiers
        return Dictionary(
            switcherShortcuts.map { shortcut, command in (SystemShortcut(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers.union(held)), command) }, uniquingKeysWith: { first, _ in first })
    }

    fileprivate var dragTargets: DragEnvironmentSnapshot {
        DragEnvironmentSnapshot(
            displays: desktop.displays, zonesByDisplay: desktop.zones, windows: windows, dropZonesByDisplay: desktop.dropZones, missionControlActive: missionControlActive,
            creationRanks: desktop.creationRanks)
    }
}

private struct HoldMeter: Sendable {
    private static let negligible = Duration.milliseconds(5)

    private var holds: [(at: Duration, length: Duration)] = []
    private var trips = 0
    private var calmSince = Duration.zero
    private(set) var recovery: Duration?

    mutating func record(_ length: Duration, at now: Duration, policy: EventTapPolicy) -> Duration? {
        holds.removeAll { hold in hold.at + policy.holdWindow <= now }
        switch length {
        case ..<Self.negligible: ()
        default:
            calmSince = now
            holds.append((at: now, length: length))
        }
        trips = recovery == nil && now - calmSince >= policy.holdWindow ? 0 : trips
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
        var packets: [(order: UInt64, data: Data)]
        var isTerminal = false

        consuming func appending(_ packet: (UInt64, Data), terminal: Bool) -> Self {
            packets.append(packet)
            isTerminal = terminal
            return self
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

        var packets: [(order: UInt64, data: Data)] {
            switch self {
            case .held(let held): held.packets
            case .awaiting, .owned: []
            }
        }
    }

    private var streams: [UInt64: Stream] = [:]
    private var order: UInt64 = 0

    var deadline: Duration? { streams.values.lazy.compactMap(\.deadline).min() }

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
        order += 1
        let ends = swipe.phase == .ended || swipe.phase == .cancelled
        let (next, routing, replay): (Stream?, TapRouting, [Data]) =
            switch (swipe.phase, before, sample.data) {
            case (.began, .awaiting(let session, let motion, let startedAt, let deadline), _)
            where motion == swipe.motion && startedAt <= sample.timestamp && sample.timestamp < deadline && now < deadline: (.owned(session: session, motion: motion), .swallow, [])
            case (.began, _, let data?) where admitting && interval > .zero && sample.timestamp + interval > now:
                (.held(Held(motion: swipe.motion, beganAt: sample.timestamp, deadline: sample.timestamp + interval, packets: [(order, data)])), .swallow, before?.packets.map(\.data) ?? [])
            case (.began, _, _): (nil, .passThrough, before?.packets.map(\.data) ?? [])
            case (_, .owned(_, let motion, let tailDeadline), _) where motion == swipe.motion && (tailDeadline.map { now < $0 } ?? true): (ends ? nil : before, .swallow, [])
            case (_, .held(let held), let data?) where held.motion == swipe.motion && !held.isTerminal && held.beganAt <= sample.timestamp:
                (.held(held.appending((order, data), terminal: ends)), .swallow, [])
            case (_, .held(let held), nil) where held.motion == swipe.motion && !held.isTerminal: (nil, .passThrough, held.packets.map(\.data))
            default: (before, .passThrough, [])
            }
        streams[sender] = next
        return (routing, replay)
    }

    mutating func release(at timestamp: Duration? = nil) -> [Data] {
        let released = streams.filter { _, stream in timestamp.map { now in stream.deadline.map { $0 <= now } ?? false } ?? true }
        released.keys.forEach { streams[$0] = nil }
        return released.values.flatMap(\.packets).sorted { earlier, later in earlier.order < later.order }.map(\.data)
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
        enum Phase: Equatable, Sendable {
            case awaiting(previousSession: UInt64?)
            case presented
            case detached
        }

        let hold: SwitcherHold
        var phase: Phase
        var precedingFlags: CGEventFlags
        var commands: [SystemShortcut: SystemWindowCommand]
        var releaseCheck: Duration?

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
            let held = precedingFlags.intersection(sample.flags)
            return sample.kind == .flagsChanged
                && hold.modifiers.contains { modifier in
                    [modifier.key, modifier.rightKey].lazy.compactMap(\.self).filter { key in held.contains(key.flag) }.map(\.code).elementsEqual(CollectionOfOne(sample.keyCode))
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
        let trigger: Duration?
        switch modifier {
        case _ where context.secureInputActive: return switcher?.releaseCheck
        case .pending(_, _, _, let deadline): trigger = deadline
        case .held(_, let deadline): trigger = deadline
        case .released, .blockedUntilRelease: trigger = nil
        }
        return [trigger, systemGestures.deadline, policy.drag.flatMap(dragMonitor.restDeadline), holds.recovery].compactMap(\.self).min()
    }

    fileprivate func capturedKey(_ code: CGKeyCode) -> Bool { capturedKeys.contains(code) }

    // --- [ADMISSION]

    mutating func adopt(_ next: TapContext) -> [InputEvent] {
        let previous = exchange(&context, with: next)
        let isSecured = next.secureInputActive && !previous.secureInputActive
        let isCovered = next.desktop.modalLayerActive && !previous.desktop.modalLayerActive || next.missionControlActive && !previous.missionControlActive
        pendingEnable = pendingEnable || previous.secureInputActive && !next.secureInputActive
        switch switcher?.hold {
        case let hold? where next.switcherShortcuts != previous.switcherShortcuts: switcher?.commands = next.commands(holding: hold)
        default: ()
        }
        switch (isSecured, isCovered) {
        case (true, _):
            let events = cancelSwitcher() + reset() + drag(.cancel).events
            modifier = .released(lastAt: nil)
            _ = retireSystemGestures()
            return events
        case (false, true): return (next.missionControlActive || next.desktop.switcher == nil ? cancelSwitcher() : []) + cancel(at: pointer) + drag(.cancel).events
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
        pendingEnable = pendingEnable || sample.kind.isDisableNotice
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
        let nextCheck = sample.timestamp + policy.securedReleaseInterval
        switcher?.releaseCheck = nextCheck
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
        let keyboardBlocked = isCutOff || sample.kind.isDisableNotice
        let acceptsPresses = acceptsHeldKeys && !context.missionControlActive && (!modalLayerActive || context.desktop.switcher != nil)
        let (keyboardEvents, consumesKey) = keyboardBlocked ? (cancelSwitcher(), false) : routeSwitcher(sample, acceptsPresses: acceptsPresses)
        let isBlocked = keyboardBlocked || context.missionControlActive || modalLayerActive || switcher != nil || consumesKey
        let isTriggerButton = change?.button != nil && change?.button == policy.triggerButton && !(dragPolicy.map { dragMonitor.capturesSpanButton(change, policy: $0) } ?? false)
        let isEscape = policy.escapeCancelsTrigger && sample.kind == .keyDown && sample.keyCode == Key.Special.escape.codes.key
        pointer = sample.location
        let due = isBlocked ? [] : elapse(to: sample)
        let released = sample.kind.isDisableNotice ? retireSystemGestures() : systemGestures.release(at: now)
        let dockSwipe = sample.kind == DockSwipe.eventType ? sample.dockSwipe : nil
        let systemGesture = dockSwipe.map { swipe in systemGestures.route(swipe, in: sample, at: now, holding: policy.systemGestureHoldDuration, admitting: !isBlocked && swipe.senderID != 0) }
        let (events, routing, replay): ([InputEvent], TapRouting, [Data]) =
            switch (sample.kind, systemGesture) {
            case _ where sample.kind.isDisableNotice: (suspend(at: pointer) + (isCutOff ? [] : recordHold(policy.holdLimit * 2 / 5, at: now)), .passThrough, [])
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
        return (due + events + dragged.events + keyboardEvents, disposition, released + replay + takeReplays())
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

    mutating func cancelSwitcher() -> [InputEvent] { switcher.take().map { tracked in [.switcher(.acted(.cancel, from: .keys(tracked.hold)))] } ?? [] }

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
        let leading = released.map { hold in [InputEvent.switcher(.acted(acceptsPresses ? .commit : .search, from: .keys(hold)))] } ?? []
        let pressed: SwitcherEvent?
        switch sample.kind {
        case .keyDown where acceptsPresses && sample.keyCode != Key.unmappedCode:
            let shortcut = SystemShortcut(keyCode: sample.keyCode, flags: sample.flags, functionHeld: functionHeld)
            pressed = switcher != nil || !shortcut.flags.isEmpty ? switcherPress(sample, shortcut: shortcut) : nil
        default: pressed = nil
        }
        switch pressed {
        case .acted(.cancel, _), .acted(.commit, _): switcher?.phase = .detached
        default: ()
        }
        return (leading + (pressed.map { key in [.switcher(key)] } ?? []), pressed != nil)
    }

    private mutating func switcherPress(_ sample: TapEventSample, shortcut: SystemShortcut) -> SwitcherEvent? {
        let (modifiers, bindings) = (shortcut.modifiers, context.desktop.bindings)
        let exact = bindings.link(matching: shortcut)
        let forward = SystemShortcut(keyCode: sample.keyCode, modifiers: modifiers.subtracting([.shift]), capsLock: shortcut.capsLock)
        let open: (link: BindingLink<SystemShortcut>, slot: Int)? = (exact ?? (modifiers.contains(.shift) ? bindings.link(matching: forward) : nil)).flatMap { link in
            switch link.command {
            case .switcher(.open(let slot)) where !link.trigger.modifiers.isEmpty: (link, slot)
            default: nil
            }
        }
        let shiftIsHold = switcher?.hold.modifiers.contains(.shift) ?? (open?.link.trigger.modifiers == [.shift])
        let direction: SwitcherNavigation = modifiers.contains(.shift) && !shiftIsHold ? .previous : .next
        let event: SwitcherEvent?
        switch (switcher, open, sample.isAutoRepeat) {
        case (nil, let open?, false):
            let hold = SwitcherHold(bindingID: open.link.id, shortcut: open.link.trigger, beganAt: sample.timestamp)
            switcher = SwitcherKeys(hold: hold, phase: .awaiting(previousSession: context.desktop.switcher?.session), precedingFlags: sample.flags, commands: context.commands(holding: hold))
            event = .began(hold, slot: open.slot, direction)
        case (let active?, _, _) where active.phase != .detached:
            let local = SystemShortcut(keyCode: sample.keyCode, modifiers: modifiers.subtracting(active.hold.modifiers), capsLock: shortcut.capsLock)
            let command = exact?.command ?? bindings.link(matching: local)?.command
            let key = SystemShortcut(keyCode: shortcut.keyCode, modifiers: modifiers)
            let action = open.map { opened in SwitcherEvent.Action.cycle(slot: opened.slot, direction) } ?? heldSwitcherKey(key, repeating: sample.isAutoRepeat, binding: command, direction: direction)
            event = action.map { action in .acted(action, from: .keys(active.hold)) }
        case (nil, _, _), (.some, _, _): event = nil
        }
        return event
    }

    private func heldSwitcherKey(_ shortcut: SystemShortcut, repeating: Bool, binding: WindowCommand?, direction: SwitcherNavigation) -> SwitcherEvent.Action? {
        switch (binding, shortcut.keyCode) {
        case (.switcher(.move(let step)), _): .navigate(step)
        case (.switcher(.perform(let command)), _) where !repeating: .perform(command)
        case (nil, Key.Special.tab.codes.key): .navigate(direction)
        case (nil, Key.Special.left.codes.key): .navigate(.left)
        case (nil, Key.Special.right.codes.key): .navigate(.right)
        case (nil, Key.Special.down.codes.key): .navigate(.down)
        case (nil, Key.Special.up.codes.key): .navigate(.up)
        case (nil, Key.Special.home.codes.key): .navigate(.first)
        case (nil, Key.Special.end.codes.key): .navigate(.last)
        case (nil, Key.Special.escape.codes.key): .cancel
        case (nil, Key.Special.return.codes.key), (nil, Key.Special.enter.codes.key): .commit
        case (nil, _) where !repeating: (context.switcherShortcuts[shortcut] ?? switcher?.commands[shortcut]).map { .perform($0) }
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
        func moved(from origin: CGPoint) -> Bool { origin != sample.location && hypot(sample.location.x - origin.x, sample.location.y - origin.y) >= policy.dragThreshold }
        let (next, event, routing, clicks): (ButtonTrigger?, InputEvent?, TapRouting, [Data]) =
            switch (button, change, sample.data) {
            case (nil, .button(_, .down), let data?): (.pressed(origin: sample.location, click: data), sample.mouseTrigger(.began), .swallow, [])
            case (.pressed(let origin, _), .button(_, .dragged), _) where moved(from: origin): (.dragging, sample.mouseTrigger(.changed, from: origin), .swallow, [])
            case (.pressed(let origin, _), .button(_, .up), _) where moved(from: origin): (nil, sample.mouseTrigger(.ended), .swallow, [])
            case (.dragging, .button(_, .dragged), _): (.dragging, sample.mouseTrigger(.changed), .swallow, [])
            case (.pressed(_, let click), .button(_, .up), let data?): (nil, sample.mouseTrigger(.cancelled), .swallow, [click, data])
            case (.pressed, .button(_, .up), nil): (nil, sample.mouseTrigger(.cancelled), .swallow, [])
            case (.dragging, .button(_, .up), _): (nil, sample.mouseTrigger(.ended), .swallow, [])
            default: (button, nil, unclaimed, [])
            }
        button = next
        return ([event].compactMap(\.self), routing, clicks)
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
                try EventTap(.location(location), eventsOfInterest: mask, options: options, enabled: false) { _, kind, event in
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
            case .native(let kind, let event, let source) where source == machine.id && (kind.isDisableNotice || machine.context.secureInputActive):
                TapEventSample(kind: kind, location: machine.pointer, flags: kind == .flagsChanged ? event.flags : [], timestamp: now)
            case .native(let kind, let event, let source) where source == machine.id: TapEventSample(kind, event, policy: machine.policy, deliveredAt: now)
            case .wake(let deadline, let source) where source == machine.id && deadline == machine.deadline && machine.context.secureInputActive:
                TapEventSample(kind: .flagsChanged, location: machine.pointer, flags: heldFlags(), timestamp: now)
            case .wake(let deadline, let source) where source == machine.id && deadline == machine.deadline: TapEventSample(kind: .null, location: machine.pointer, timestamp: now)
            case .native, .wake: nil
            }
        }
    }

    let pointerMoves = Broadcast<InputEvent>()
    private let client: EventTapClient
    private let broadcast: Broadcast<InputEvent>
    private let acceptsHeldKeys: @Sendable () -> Bool
    private let clock: AnyClock<Duration>
    private let state: Mutex<State>

    init(
        broadcast: Broadcast<InputEvent>, policy: EventTapPolicy = .default, context: TapContext = TapContext(), acceptsHeldKeys: @escaping @Sendable () -> Bool = { true },
        clock: any Clock<Duration> = SuspendingClock(), client: EventTapClient = .live
    ) {
        self.client = client
        self.broadcast = broadcast
        self.acceptsHeldKeys = acceptsHeldKeys
        self.clock = AnyClock(clock)
        state = Mutex(State(machine: TapRouterState(policy: policy, context: context)))
    }

    deinit { stop() }

    var isRunning: Bool { state.withLock { current in current.tap != nil } }
    var isAdmitted: Bool { state.withLock { current in current.unmet.isEmpty } }
    var admitsHeldInput: Bool { acceptsHeldKeys() && state.withLock { current in current.tap != nil && current.machine.admitsKeys } }

    func capturedKey(_ code: CGKeyCode) -> Bool { state.withLock { current in current.tap != nil && current.machine.admitsKeys && current.machine.capturedKey(code) } }

    // --- [LIFECYCLE]

    func start(policy: EventTapPolicy? = nil) throws(WindowControlError) {
        let (policy, buttons, isCurrent, isAdmitted) = state.withLock { current in
            let next = policy ?? current.machine.policy
            return (next, current.machine.capturedButtons, current.tap != nil && next == current.machine.policy, current.unmet.isEmpty)
        }
        switch (isCurrent, isAdmitted) {
        case (true, _): ()
        case (false, false): replace(with: nil, pointer: nil, policy: policy, id: UUID(), preservingCaptures: false)
        case (false, true):
            let id = UUID()
            let pointer = try policy.trackPointerMovement ? pointerTap(at: policy.tapLocation, source: id) : nil
            do throws(WindowControlError) {
                let tap = try client.start(policy.tapLocation, policy.eventMask(keeping: buttons), .defaultTap) { [weak self] kind, event in self?.route(.native(kind, event, source: id)) == .swallow }
                replace(with: tap, pointer: pointer, policy: policy, id: id, preservingCaptures: true)
            } catch {
                pointer?.stop()
                throw error
            }
        }
        refresh()
    }

    private func pointerTap(at location: CGEventTapLocation, source: UUID) throws(WindowControlError) -> EventTapClient.Tap {
        try client.start(location, 1 << CGEventType.mouseMoved.rawValue, .listenOnly) { [weak self] kind, event in
            (kind == .mouseMoved ? self : nil)?.pointerMoved(event, source: source)
            return false
        }
    }

    private func pointerMoved(_ event: CGEvent, source: UUID) {
        let move = InputEvent.pointerMoved(location: event.location, timestamp: event.uptime(readAt: client.uptime()))
        let deliver = state.withLock { current in current.machine.id == source && current.followsPointer && current.unmet.isEmpty ? pointerMoves.enqueue([move]) : nil }
        deliver?()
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
        let (former, packets) = mutate { current in
            let events = current.machine.retire()
            let packets = current.machine.takeReplays() + (current.machine.context.secureInputActive ? [] : current.machine.retireSystemGestures())
            let machine = TapRouterState(policy: policy, id: id, retiring: current.machine, preserveCaptures: preservingCaptures)
            let former = exchange(&current, with: State(machine: machine, tap: tap, pointer: pointer, followsPointer: current.followsPointer, unmet: current.unmet))
            return ((former, packets), events)
        }
        former.timer?.task.cancel()
        packets.forEach { packet in former.tap?.replay(packet) }
        [former.tap, former.pointer].forEach { tap in tap?.stop() }
    }

    // --- [CONTEXT]

    func update(_ edit: @Sendable (inout TapContext) -> Void) {
        let (tap, enabling, packets) = mutate { current in
            var context = current.machine.context
            edit(&context)
            let events = current.machine.adopt(context)
            let recovery = current.machine.takeRecovery(at: client.uptime())
            return ((current.tap, recovery.enables, current.machine.takeReplays()), events + recovery.events)
        }
        (enabling ? tap : nil)?.setEnabled(true)
        packets.forEach { packet in tap?.replay(packet) }
    }

    func refresh() {
        let isSecured = client.isSecureInputActive()
        update { context in context.secureInputActive = isSecured }
        let taps = state.withLock { current in [(current.machine.context.secureInputActive ? nil : current.tap, !current.machine.isCutOff), (current.pointer, current.followsPointer)] }
        taps.forEach { tap, enabled in
            switch tap {
            case let tap? where tap.isEnabled() != enabled: tap.setEnabled(enabled)
            default: ()
            }
        }
    }

    func followPointer(_ follows: Bool) {
        let pointer = state.withLock { current in exchange(&current.followsPointer, with: follows) == follows ? nil : current.pointer }
        pointer?.setEnabled(follows)
    }

    // --- [ROUTING]

    @discardableResult private func route(_ delivery: Delivery) -> TapRouting {
        let entered = client.uptime()
        let accepts = acceptsHeldKeys()
        let routed: (routing: TapRouting, replay: [Data], tap: EventTapClient.Tap?, enabled: Bool?) = mutate { current in
            let now =
                switch delivery {
                case .native: entered
                case .wake(let deadline, _): max(entered, deadline)
                }
            return delivery.sample(in: current.machine, at: now, heldFlags: client.heldFlags).map { sample in
                let step = current.machine.step(sample, at: now, acceptsHeldKeys: accepts)
                let cut = current.machine.recordHold(client.uptime() - entered, at: entered)
                let recovery = current.machine.takeRecovery(at: now)
                let enabled: Bool? = current.machine.isCutOff ? false : recovery.enables ? true : nil
                return ((step.routing, step.replay + current.machine.takeReplays(), current.tap, enabled), step.events + cut + recovery.events)
            } ?? ((.passThrough, [], nil, nil), [])
        }
        switch routed.enabled {
        case let enabled?: routed.tap?.setEnabled(enabled)
        case nil: ()
        }
        routed.replay.forEach { packet in routed.tap?.replay(packet) }
        return routed.routing
    }

    func pressSecured(_ shortcut: SystemShortcut) -> Bool {
        mutate { current in
            let events = current.tap == nil ? nil : current.machine.pressSecured(shortcut, at: client.uptime())
            return (events != nil, events ?? [])
        }
    }

    func recordAppGesture(_ gesture: TrackpadGestureEvent) {
        let (tap, packets) = mutate { current in
            let packets = current.machine.context.secureInputActive ? [] : current.machine.recordAppGesture(gesture, at: client.uptime())
            return ((current.tap, packets), [])
        }
        packets.forEach { packet in tap?.replay(packet) }
    }

    func cancelSwitcher() { mutate { current in ((), current.machine.cancelSwitcher()) } }

    private func mutate<Value: Sendable>(_ change: (inout State) -> (Value, [InputEvent])) -> Value {
        let (value, prior, deliver) = state.withLock { current in
            let (value, events) = change(&current)
            return (value, reschedule(&current), broadcast.enqueue(events))
        }
        prior?.task.cancel()
        deliver?()
        return value
    }

    private func reschedule(_ current: inout State) -> Wake? {
        let deadline = current.tap == nil ? nil : current.machine.deadline
        switch deadline {
        case current.timer?.deadline: return nil
        case nil: return current.timer.take()
        case let deadline?:
            let source = current.machine.id
            let due = clock.now.advanced(by: deadline - client.uptime())
            let wake = Wake(
                deadline: deadline,
                task: Task { [weak self, clock] in
                    do { try await clock.sleep(until: due) } catch { return }
                    self?.route(.wake(at: deadline, source: source))
                })
            return exchange(&current.timer, with: wake)
        }
    }
}
