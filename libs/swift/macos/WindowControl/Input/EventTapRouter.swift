internal import Algorithms
internal import AppKit
internal import CasePathsCore
internal import Clocks
internal import Concurrency
internal import Containers
public import CoreGraphics
internal import Desktop
internal import Dispatch
public import Encoding
internal import Foundation
public import Keyboard
internal import MemberwiseInit
internal import OrderedCollections
public import Pointer
internal import Synchronization
internal import Tagged
internal import Trackpad
internal import WindowServer
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

enum TapCondition: CaseIterable, Hashable, Sendable {
    case accessible
    case onConsole
}

@MemberwiseInit(.public) public struct EventTapPolicy: Codable, Equatable, Sendable {
    public static let `default` = Self()

    @Init(.ignore) var location = CGEventTapLocation.cgSessionEventTap.rawValue
    public var triggerModifier: Modifier? = .function
    public var triggerButton: MouseButton? = .center
    @Init @Seconds public var doubleTapInterval: Duration = .milliseconds(250)
    @Init @Seconds public var triggerDelay: Duration = .zero
    @Init @Seconds public var triggerKeyTimeout: Duration? = nil
    public var bypassTriggerKey = true
    public var dragThreshold: Double = .init(DragMonitorPolicy.default.dragThreshold)
    public var interceptKeyChordsWhileTriggered = true
    public var escapeCancelsTrigger = true
    public var trackPointerMovement = true
    @Init @Seconds public var minimumHold: Duration = .milliseconds(5)
    public var disablePenaltyFraction = 0.4
    @Init @Seconds public var holdLimit: Duration = .seconds(1)
    @Init @Seconds public var holdWindow: Duration = .seconds(10)
    @Init @Seconds public var recoveryDelay: Duration = .seconds(5)
    @Init @Seconds public var maximumRecoveryDelay: Duration = .seconds(300)
    @Init @Seconds public var systemGestureHoldDuration: Duration = .milliseconds(40)
    @Init @Seconds public var securedReleaseInterval: Duration = .milliseconds(50)
    public var drag: DragMonitorPolicy? = .default
    public var clickThrough: Set<MouseButton> = []
    public var scrollToRaise = false
    public var wheelRouting: WheelRoutingPolicy = .init()

    public var tapLocation: CGEventTapLocation {
        get { CGEventTapLocation(rawValue: location) ?? .cgSessionEventTap }
        set { location = newValue.rawValue }
    }

    mutating func clamp() {
        doubleTapInterval = max(.zero, doubleTapInterval)
        triggerDelay = max(.zero, triggerDelay)
        triggerKeyTimeout = triggerKeyTimeout.map { time in max(.zero, time) }
        dragThreshold = dragThreshold.clamped(fallback: Self.default.dragThreshold)
        minimumHold = max(.zero, minimumHold)
        disablePenaltyFraction = disablePenaltyFraction.clamped(to: 0...1, fallback: Self.default.disablePenaltyFraction)
        holdLimit = max(.milliseconds(10), holdLimit)
        holdWindow = max(holdLimit, holdWindow)
        recoveryDelay = max(.milliseconds(250), recoveryDelay)
        maximumRecoveryDelay = max(recoveryDelay, maximumRecoveryDelay)
        systemGestureHoldDuration = max(.zero, systemGestureHoldDuration)
        securedReleaseInterval = max(.milliseconds(10), securedReleaseInterval)
        drag?.clamp()
    }

    var eventMask: CGEventMask {
        let usesLeft = triggerModifier != nil || triggerButton != nil || drag != nil
        let buttons = [triggerButton, drag?.spanButton, usesLeft ? .left : nil].compactMap(\.self)
        let mouse = chain(buttons, clickThrough).reduce(CGEventMask.zero) { mask, button in mask | button.eventMask }
        let keyboard: NSEvent.EventTypeMask = [.keyDown, .keyUp, .flagsChanged]
        let keys = CGEventMask((mouse == 0 ? keyboard : keyboard.union(.mouseCancelled)).rawValue)
        let swipe: CGEventMask = systemGestureHoldDuration > .zero ? 1 << DockSwipe.eventType.rawValue : 0
        return keys | mouse | swipe | (scrollToRaise ? CGEventMask(NSEvent.EventTypeMask.scrollWheel.rawValue) : 0)
    }
}

struct TapEventSample: Sendable {
    let kind: CGEventType
    var location = CGPoint.zero
    var delta = CGVector.zero
    var keyCode = Key.unmappedCode
    var isAutoRepeat = false
    var buttonChange: MouseButton.Change?
    var flags: CGEventFlags = []
    var timestamp = Duration.zero
    var data: Data?
    var dockSwipe: DockSwipe?
    var wheel: WheelEvent.Timing?
    var wheelSender: UInt64?

    var modifiers: Set<Modifier> { flags.modifiers }

    func reportsChange(of modifier: Modifier?) -> Bool { kind == .flagsChanged && (modifier != .function || Key.Special.byCode[keyCode]?.synthesizesFunctionModifier != true) }
}

extension TapEventSample {
    init(_ kind: CGEventType, _ event: CGEvent, deliveredAt entered: Duration, input: TapFilters.Input? = nil) {
        let isKey = [.keyDown, .keyUp, .flagsChanged].contains(kind)
        let isMotion = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged].contains(kind)
        let wheel = kind == .scrollWheel ? WheelEvent.Timing(scrollEvent: event, readAt: entered) : nil
        let sender: UInt64? =
            switch input {
            case .wheel(_, let sender): sender
            default: wheel == nil ? nil : event.senderID
            }
        self.init(
            kind: kind, location: event.location, delta: isMotion ? CGVector(dx: event.getDoubleValueField(.mouseEventDeltaX), dy: event.getDoubleValueField(.mouseEventDeltaY)) : .zero,
            keyCode: (isKey ? CGKeyCode(exactly: event.getIntegerValueField(.keyboardEventKeycode)) : nil) ?? Key.unmappedCode,
            isAutoRepeat: kind == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0, buttonChange: kind.isMouseCancellation ? .cancelled : MouseButton.Change(event),
            flags: event.flags, timestamp: wheel?.timestamp ?? event.uptime(readAt: entered), dockSwipe: kind == DockSwipe.eventType ? DockSwipe(event) : nil, wheel: wheel, wheelSender: sender)
    }
}

struct TapContext: Editable, Equatable, Sendable {
    struct Desktop: Equatable, Sendable {
        var modalLayerActive = false
        var switcher: SwitcherState.Input?
        var bindings = BindingStore<SystemShortcut>()
        var projection = TrackpadGestureEvent.Projection()
        var zones: [Display.ID: ZoneLayout.Resolved] = [:]
        var dropZones: [Display.ID: DragEnvironmentSnapshot.DropPrecedence] = [:]
        var focusVerificationTimeout = DesktopPolicy.standard.focusVerificationTimeout
        var radialCommit = DesktopPolicy.RadialCommit.release()
        var isLatched = false

        var focused: WindowSnapshot? { projection.focused }

        func background(at location: CGPoint) -> WindowSnapshot? { projection.window(at: location).flatMap { window in window.id == focused?.id ? nil : window } }
    }

    var secureInputActive = false
    var missionControlActive = false
    var windows: [WindowRecord] = []
    var switcherShortcuts: OrderedDictionary<SystemShortcut, SystemWindowCommand> = [:]
    var gestureSenders: [UInt64: GestureSender] = [:]
    var desktop = Desktop()

    var dragTargets: DragEnvironmentSnapshot { DragEnvironmentSnapshot(desktop: desktop, windows: missionControlActive ? [] : windows) }

    mutating func replace(_ id: CGWindowID, with record: WindowRecord?) { windows = windows.compactMap { window in window.id == id ? record : window } }
}

extension TapContext.Desktop {
    init(_ state: DesktopState, reusing previous: Self? = nil) {
        let displays = state.displays.filter(\.isUsable)
        let surfaces = Dictionary(uniqueKeysWithValues: displays.map { display in (display.id, state.surfaceKey(for: display)) })
        let radial = state.interactionMode[case: \.radial]
        let starts = state.interactionMode.is(\.idle) || radial != nil
        let rows = state.projectedWindows { window in !window.isFullscreen && !state.isSetAside(window.id) }
        let zones = displays.compactMap { display -> (Display.ID, ZoneLayout.Resolved)? in
            let solved = previous?.zones[display.id].flatMap { zones in zones.bounds == display.usableBounds ? zones : nil }
            return surfaces[display.id].flatMap { surface in state.zones.layout(for: surface) }.map { layout in
                (display.id, solved.flatMap { zones in zones.layout == layout ? zones : nil } ?? layout.resolved(in: display.usableBounds))
            }
        }
        self.init(
            modalLayerActive: state.interactionMode.isModal, switcher: state.interactionMode[case: \.switcher]?.input, bindings: state.bindings,
            projection: TrackpadGestureEvent.Projection(
                enabled: starts || state.interactionMode.is(\.swiping), acceptsStart: starts && state.activeGesture == nil, bindings: state.policy.gestureBindings,
                radialInvocation: radial?.invocation, focused: state.resolveWindow(for: .focused), windows: Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) }), displays: displays,
                surfaces: surfaces), zones: Dictionary(uniqueKeysWithValues: zones),
            dropZones: surfaces.compactMapValues { surface in [.float, .strip].contains(state.layoutMode(for: state.workspaceKey(on: surface))) ? nil : .preferred },
            focusVerificationTimeout: state.policy.focusVerificationTimeout, radialCommit: state.policy.radialCommit, isLatched: radial?.isLatched == true)
    }
}

struct EventTapClient: Sendable {
    struct Tap: Sendable {
        let stop: @Sendable () -> Void
        let setEnabled: @Sendable (Bool) -> Void
        let isEnabled: @Sendable () -> Bool
        var replay: @Sendable (Data) -> Bool = { _ in false }
    }

    static let replayMarker = Int64.random(in: 1 ... .max)

    static let live = Self(
        start: { location, mask, options, handler throws(WindowControlError) in
            let tap = try WindowControlError.catching { try EventTap(.location(location), eventsOfInterest: mask, options: options, enabled: false) { _, kind, event in handler(kind, event) } }
            return Tap(
                stop: { tap.invalidate() }, setEnabled: { isEnabled in tap.isEnabled = isEnabled }, isEnabled: { tap.isEnabled },
                replay: { data in
                    let event = CGEvent(withDataAllocator: nil, data: data as CFData)
                    event?.setIntegerValueField(.eventSourceUserData, value: replayMarker)
                    event?.post(tap: location)
                    return event != nil
                })
        }, initialModifiers: { PhysicalKeys.heldModifiers }, heldFlags: { CGEventSource.flagsState(.hidSystemState) }, uptime: { SuspendingClock().systemEpoch.duration(to: .now) }, asynchronous: true)

    var start: @Sendable (CGEventTapLocation, CGEventMask, CGEventTapOptions, @escaping @Sendable (CGEventType, CGEvent) -> CGEvent?) throws(WindowControlError) -> Tap
    var initialModifiers: @Sendable () -> NSEvent.ModifierFlags = { [] }
    var heldFlags: @Sendable () -> CGEventFlags = { [] }
    var uptime: @Sendable () -> Duration
    var asynchronous = false
}

final class InstalledTap: Sendable {
    let client: EventTapClient.Tap

    init(_ client: EventTapClient.Tap) { self.client = client }

    deinit { client.stop() }

    static func synchronize(_ tap: InstalledTap?, enabled: Bool, force: Bool = false) {
        switch tap {
        case let tap? where force || tap.client.isEnabled() != enabled: tap.client.setEnabled(enabled)
        default: break
        }
    }
}

final class EventTapRouter: Sendable {
    struct Raise: Equatable, Sendable {
        let id: UUID
        let tapID: UUID
        let window: WindowSnapshot
        let location: CGPoint
        let deadline: Duration?
    }

    private struct Admission: Sendable {
        let source: UUID
        let mask: CGEventMask
        let input: TapFilters.Input?
        let capture: TapFilters.Capture
        let coordinator: MultitouchRecognizer?
    }

    private struct State {
        var machine: TapRouterState
        var desired: EventTapPolicy
        var revision: UInt64 = 0
        var contextRevision: UInt64 = 0
        var desktopMask: CGEventMask = 0
        var pointer: InstalledTap?
        var coordinator: MultitouchRecognizer?
        var readsPointer = false
        var unmet: Set<TapCondition> = []
        var timer: (alarm: TapDelivery.Alarm, task: Task<Void, Never>?)?
        var raising: [UUID: Task<Void, Never>] = [:]
        var captures = TapFilters.Captures()
        var cancellations = 0
        var outputs = TapDelivery.Queue()
        var output = TapDelivery()
        var finished: Deferred<Void, Never>?

        var tap: InstalledTap? { machine.replay.origin }
        var admitted: Bool { unmet.isEmpty && finished == nil }
        var receiving: Bool { tap != nil && cancellations == 0 && outputs.missed == nil && !machine.isCutOff }
        var admitsKeys: Bool { receiving && !machine.context.secureInputActive }
        var isBlocked: Bool { machine.isCovered || unmet.contains(.onConsole) }
        var followsPointer: Bool { machine.policy.trackPointerMovement && (readsPointer || machine.tracksPointer) }

        func activation(force: Bool = false) -> @Sendable () -> Void {
            { [tap, pointer, enabled = !machine.isCutOff, follows = followsPointer] in
                InstalledTap.synchronize(tap, enabled: enabled, force: force)
                InstalledTap.synchronize(pointer, enabled: follows)
            }
        }

        var gestures: (@Sendable (Duration) -> Void)? {
            coordinator.map { coordinator in { @Sendable [projection = machine.context.desktop.projection, blocked = isBlocked] now in coordinator.update(projection, isBlocked: blocked, at: now)?() }
            }
        }

        mutating func cancel(preservingDesktop: Bool = false) {
            captures.cancel(preservingDesktop: preservingDesktop)
            outputs.missed = nil
            cancellations += 1
            output.cancellation = { [coordinator] in coordinator?.interrupt() }
        }

        mutating func interrupt() -> [InputEvent] {
            cancel()
            let events = machine.interrupt()
            output.activation = activation()
            return events
        }

        mutating func stop() -> [InputEvent] {
            revision &+= 1
            return tap == nil && timer == nil ? [] : replace(nil, pointer: nil)
        }

        mutating func adopt(_ context: TapContext) -> [InputEvent] {
            contextRevision &+= 1
            switch context.gestureSenders {
            case machine.context.gestureSenders: break
            default: captures.retireSenders(except: context.gestureSenders)
            }
            let changed = machine.context.desktop.projection != context.desktop.projection
            let events = machine.adopt(context)
            output.gestures = changed ? gestures : nil
            return events
        }

        mutating func replace(
            _ tap: InstalledTap?, pointer: InstalledTap?, id: UUID = UUID(), policy: EventTapPolicy? = nil, mask: CGEventMask = 0, modifiers: NSEvent.ModifierFlags = []
        ) -> [InputEvent] {
            let installed = self.tap != nil
            switch self.tap {
            case let previous?:
                output.retired = (previous, self.pointer)
                cancel(preservingDesktop: tap != nil)
            case nil: ()
            }
            let events = machine.replace(id: id, policy: policy ?? desired, origin: tap, preservingCaptures: installed && tap != nil, modifiers: modifiers)
            (self.pointer, desktopMask, revision) = (pointer, mask, revision &+ 1)
            return events
        }

        mutating func transition<Value>(at now: Duration, _ change: (inout Self) -> (Value, [InputEvent])) -> (Value, TapDelivery?) {
            let (id, followed, covered) = (machine.id, followsPointer, isBlocked)
            let (secured, cutOff) = (machine.context.secureInputActive, machine.isCutOff)
            let (value, events) = change(&self)
            let disabled = !cutOff && machine.isCutOff
            let recovery: (enables: Bool, events: [InputEvent]) = tap == nil ? (false, []) : machine.takeRecovery(at: now)
            switch output.cancellation {
            case nil where tap != nil && (disabled || !secured && machine.context.secureInputActive): cancel()
            default: break
            }
            output.events = recovery.events.isEmpty ? events : events + recovery.events
            let force = disabled || recovery.enables
            let synchronize = force || id != machine.id || followed != followsPointer
            output.activation = synchronize ? activation(force: force) : output.activation
            output.gestures = covered != isBlocked ? gestures : output.gestures
            output.replay = machine.replay.takeBatch()
            let alarm = tap == nil ? nil : machine.deadline.map { deadline in TapDelivery.Alarm(source: machine.id, deadline: deadline, readsFlags: machine.context.secureInputActive) }
            switch timer?.alarm {
            case alarm: ()
            default:
                output.withdrawn = timer?.task
                output.alarm = alarm
                timer = alarm.map { alarm in (alarm, nil) }
            }
            let delivery = exchange(&output, with: TapDelivery())
            return (value, delivery.isEmpty ? nil : delivery)
        }

        mutating func admit(_ input: TapFilters.Input?, source: UUID, at now: Duration) -> Admission? {
            switch machine.id {
            case source where receiving:
                outputs.routing = true
                let filtered = machine.context.secureInputActive ? nil : input
                let capture = filtered.map { captures.capture(of: $0, in: machine, at: now) } ?? TapFilters.Capture()
                return Admission(source: source, mask: desktopMask, input: filtered, capture: capture, coordinator: capture.sender == nil ? nil : coordinator)
            default: return nil
            }
        }

        mutating func pointerDelivery(_ event: CGEvent, at now: Duration) -> TapDelivery? {
            let location = event.location
            let moves = machine.tracksPointer ? machine.movePointer(to: location, holding: event.flags.modifiers) : []
            let move = machine.tracksPointer ? nil : (location, event.uptime(readAt: now))
            return moves.isEmpty && move == nil ? nil : TapDelivery(events: moves, move: move)
        }

        mutating func next(_ owns: inout Bool, from ring: RingBuffer<TapDelivery>) -> TapDelivery? {
            switch outputs.missed {
            case let at? where !outputs.routing:
                outputs.missed = nil
                let (_, delivery) = transition(at: at) { current in ((), current.interrupt()) }
                outputs.append(delivery)
            default: ()
            }
            return outputs.next(&owns, from: ring)
        }
    }

    let pointerMoves = Broadcast<InputEvent>()
    private let client: EventTapClient
    private let broadcast: Broadcast<InputEvent>
    private let acceptsHeldKeys: @Sendable () -> Bool
    private let raise: @Sendable (Raise) async throws(WindowControlError) -> Bool
    private let clock: AnyClock<Duration>
    private let state: Mutex<State>
    private let filters: TapFilters
    private let ring: RingBuffer<TapDelivery>
    private let signal: (any DispatchSourceUserDataAdd)?
    private let logger = Logger()

    init(
        broadcast: Broadcast<InputEvent>, policy: EventTapPolicy = .default, context: TapContext = TapContext(), inputFilters: [WindowController.InputFilter] = [],
        capacity: Int = WindowSettings.Input().eventBufferCapacity, acceptsHeldKeys: @escaping @Sendable () -> Bool = { true }, clock: any Clock<Duration> = SuspendingClock(),
        client: EventTapClient = .live, raise: @escaping @Sendable (Raise) async throws(WindowControlError) -> Bool = { _ in false }
    ) {
        (self.client, self.broadcast, self.acceptsHeldKeys, self.raise, self.clock) = (client, broadcast, acceptsHeldKeys, raise, AnyClock(clock))
        let machine = TapRouterState(policy: policy, context: context)
        state = Mutex(State(machine: machine, desired: machine.policy))
        filters = TapFilters(inputFilters)
        ring = RingBuffer(capacity: capacity)
        signal = client.asynchronous ? DispatchSource.makeUserDataAddSource(queue: .global(qos: .userInteractive)) : nil
        signal?.setEventHandler { [weak self] in self?.drain() }
        signal?.activate()
    }

    deinit {
        stop()
        drain()
        signal?.cancel()
    }

    var id: UUID { state.withLock(\.machine.id) }
    var desktop: TapContext.Desktop { state.withLock(\.machine.context.desktop) }
    var isRunning: Bool { state.withLock { current in current.tap != nil } }
    var isAdmitted: Bool { state.withLock(\.admitted) }
    var admitsHeldInput: Bool { acceptsHeldKeys() && state.withLock(\.admitsKeys) }

    func capturedKey(_ code: CGKeyCode) -> Bool { state.withLock { current in current.admitsKeys && (current.machine.capturedKey(code) || current.captures.capturedKey(code)) } }

    // --- [LIFECYCLE] -------------------------------------------------------------------

    func start(policy: EventTapPolicy? = nil, secureInputActive: Bool) throws(WindowControlError) {
        let (source, active, pointer) = state.withLock { current in (current.machine.id, current.receiving ? current.tap : nil, current.followsPointer ? current.pointer : nil) }
        let disabled = active?.client.isEnabled() == false || pointer?.client.isEnabled() == false
        let replacement = mutate { current -> ((policy: EventTapPolicy, mask: CGEventMask, revision: UInt64)?, [InputEvent]) in
            current.revision &+= 1
            current.desired = policy ?? current.desired
            current.desired.clamp()
            let interrupted = disabled && source == current.machine.id && current.receiving ? current.interrupt() : []
            let secured = current.machine.context.secureInputActive != secureInputActive
            let events = secured ? current.adopt(current.machine.context.with { $0.secureInputActive = secureInputActive }) : []
            switch current.tap {
            case .some where current.machine.policy == current.desired: return (nil, interrupted + events)
            case _ where !current.admitted: return (nil, interrupted + events)
            default:
                let continuations: NSEvent.EventTypeMask = [.leftMouseDragged, .leftMouseUp, .rightMouseDragged, .rightMouseUp, .otherMouseDragged, .otherMouseUp, .mouseCancelled]
                let mask = current.desired.eventMask | (current.desktopMask & CGEventMask(continuations.rawValue))
                return ((current.desired, mask, current.revision), interrupted + events)
            }
        }
        switch replacement {
        case (let policy, let mask, let revision)?:
            let id = UUID()
            let passive = policy.trackPointerMovement && !CGEventType.mouseMoved.isIncluded(in: filters.mask)
            let pointer = try passive ? InstalledTap(pointerTap(at: policy.tapLocation, source: id)) : nil
            let active = try InstalledTap(
                client.start(policy.tapLocation, mask | filters.mask, .defaultTap) { [weak self] kind, event in
                    switch self {
                    case let router?: router.route(kind, event, source: id)
                    case nil: event
                    }
                })
            let modifiers = client.initialModifiers()
            mutate { current in
                let install = current.admitted && current.revision == revision
                return ((), install ? current.replace(active, pointer: pointer, id: id, policy: policy, mask: mask, modifiers: modifiers) : [])
            }
        case nil: break
        }
    }

    private func pointerTap(at location: CGEventTapLocation, source: UUID) throws(WindowControlError) -> EventTapClient.Tap {
        try client.start(location, 1 << CGEventType.mouseMoved.rawValue, .listenOnly) { [weak self] kind, event in
            self?.observePointer(kind, event, source: source)
            return event
        }
    }

    func setCondition(_ condition: TapCondition, isMet: Bool) {
        mutate(notifying: condition == .onConsole ? signal : nil) { current in
            let isChanged = isMet ? current.unmet.remove(condition) != nil : current.unmet.insert(condition).inserted
            current.revision &+= isChanged ? 1 : 0
            return ((), isMet || !isChanged ? [] : current.replace(nil, pointer: nil))
        }
    }

    func stop() { mutate(notifying: signal) { current in ((), current.stop()) } }

    func finish() async {
        defer { extendLifetime(self) }
        let settled = mutate(notifying: signal) { current -> (Deferred<Void, Never>, [InputEvent]) in
            switch current.finished {
            case let existing?: return (existing, [])
            case nil:
                let finished = Deferred<Void, Never>()
                current.finished = finished
                current.output.finished = finished
                return (finished, current.stop())
            }
        }
        _ = await settled.wait()
    }

    func interrupt() { mutate { current in ((), current.finished == nil ? current.interrupt() : []) } }

    // --- [CONTEXT] ---------------------------------------------------------------------

    func connect(_ coordinator: MultitouchRecognizer) {
        mutate { current in
            current.coordinator = coordinator
            current.output.gestures = current.gestures
            return ((), [])
        }
    }

    func update(_ edit: @Sendable (inout TapContext) -> Void) {
        var pending = true
        while let (prior, revision) = state.withLock({ current in pending && current.finished == nil ? (current.machine.context, current.contextRevision) : nil }) {
            let next = prior.with(edit)
            pending = mutate { current in
                let stale = current.contextRevision != revision
                return (stale, stale || current.finished != nil ? [] : current.adopt(next))
            }
        }
    }

    func project(_ state: DesktopState, shortcuts: OrderedDictionary<SystemShortcut, SystemWindowCommand>) {
        let next = TapContext.Desktop(state, reusing: desktop)
        let readsPointer = state.readsPointer
        mutate { current in
            current.readsPointer = readsPointer
            let context = current.machine.context
            let changed = context.desktop != next || context.switcherShortcuts != shortcuts
            return ((), changed ? current.adopt(context.with { ($0.desktop, $0.switcherShortcuts) = (next, shortcuts) }) : [])
        }
    }

    func resolveRadial(_ input: RadialInput?, in state: DesktopState) {
        switch input {
        case let input? where state.interactionMode[case: \.radial]?.invocation != input.invocation:
            mutate { current in
                current.machine.dismiss(input.invocation)
                return ((), [])
            }
        default: ()
        }
    }

    func followPointer(_ follows: Bool) {
        mutate { current in
            current.readsPointer = follows
            return ((), [])
        }
    }

    // --- [ROUTING] ---------------------------------------------------------------------

    func pressSecured(_ shortcut: SystemShortcut) -> Bool {
        let accepts = acceptsHeldKeys()
        let now = client.uptime()
        return mutate { current in
            let events = accepts && current.receiving ? current.machine.pressSecured(shortcut, at: now) : nil
            return (events != nil, events ?? [])
        }
    }

    func recordAppGesture(_ gesture: TrackpadGestureEvent) {
        let coordinator = state.withLock(\.coordinator)
        let now = client.uptime()
        let claim = gesture.session.sender.flatMap { sender in coordinator?.claim(of: sender) }
        let currentGesture = coordinator?.isCurrent(gesture) == true && claim?.tracking == gesture.session.id
        mutate { current in
            let live = coordinator === current.coordinator && currentGesture && current.admitsKeys
            current.machine.record(gesture, isClaimable: live, at: now)
            return ((), [])
        }
    }

    func cancelSwitcher() { mutate { current in ((), current.machine.cancelSwitcher()) } }

    private func receive(_ event: CGEvent, source: UUID, at now: Duration, _ route: (inout TapDelivery?) -> (event: CGEvent?, notify: Bool)) -> CGEvent? {
        let result: (event: CGEvent?, notify: Bool)
        switch ring.write(route) {
        case let admitted?: result = admitted
        case nil:
            let missed = state.withLock { current in
                let live = current.machine.id == source && current.receiving
                current.outputs.missed = live ? current.outputs.missed ?? now : current.outputs.missed
                return live
            }
            result = (event, missed)
        }
        notify(signal, pending: result.notify)
        return result.event
    }

    private func observePointer(_ kind: CGEventType, _ event: CGEvent, source: UUID) {
        let now = client.uptime()
        let move = kind == .mouseMoved && !filters.excludes(event.getIntegerValueField(.eventSourceUserData))
        switch kind {
        case _ where move || kind.isDisableNotice:
            _ = receive(event, source: source, at: now) { slot in
                let notify = state.withLock { current in
                    let live = current.machine.id == source && current.followsPointer && current.receiving
                    switch current.pointer {
                    case .some where live:
                        let delivery = move ? current.pointerDelivery(event, at: now) : current.transition(at: now) { current in ((), current.interrupt()) }.1
                        return current.outputs.publish(delivery, to: &slot)
                    default: return false
                    }
                }
                return (event, notify)
            }
        default: ()
        }
    }

    private func route(_ kind: CGEventType, _ event: CGEvent, source: UUID) -> CGEvent? {
        let entered = client.uptime()
        let tag = kind.isDisableNotice ? nil : event.getIntegerValueField(.eventSourceUserData)
        let excluded = tag.map(filters.excludes) == true
        let bypass = tag == EventTapClient.replayMarker || excluded && !state.withLock(\.machine.replay.isOrdering)
        return bypass
            ? event
            : receive(event, source: source, at: entered) { slot in
                let observes = !excluded && (kind.isIncluded(in: filters.mask) || kind == DockSwipe.eventType || kind.isMouseCancellation)
                let input = observes ? TapFilters.Input(kind, event, at: entered) : nil
                let admission = state.withLock { $0.admit(input, source: source, at: entered) }
                return admission.map { process(kind, event, admission: $0, excluded: excluded, entered: entered, into: &slot) } ?? (event, false)
            }
    }

    private func process(_ kind: CGEventType, _ event: CGEvent, admission: Admission, excluded: Bool, entered: Duration, into slot: inout TapDelivery?) -> (event: CGEvent?, notify: Bool) {
        let input = admission.input
        var capture = admission.capture
        switch input {
        case .swipe, .gesture:
            switch capture.sender {
            case let sender? where admission.coordinator?.claim(of: sender) != nil: break
            default: return (event, state.withLock { $0.outputs.publish(nil, to: &slot) })
            }
        default: break
        }
        let flags = kind == .flagsChanged && capture.owner == .desktop ? TapEventSample(kind, event, deliveredAt: entered) : nil
        let output = input.map { filters.apply(event, input: $0, to: &capture) } ?? TapFilters.Output(event: event, excluded: excluded)
        let effective = output.event
        let sample: TapEventSample? =
            switch kind {
            case .tapDisabledByTimeout, .tapDisabledByUserInput: TapEventSample(kind: kind, timestamp: entered)
            case _ where !excluded && kind.isMouseCancellation: TapEventSample(kind: kind, location: event.location, buttonChange: .cancelled, timestamp: entered)
            default: flags ?? output.routed.flatMap { value in value.type.isIncluded(in: admission.mask) ? TapEventSample(value.type, value, deliveredAt: entered, input: input) : nil }
            }
        let accepts = sample == nil || acceptsHeldKeys()
        let now = client.uptime()
        let began = client.asynchronous ? SuspendingClock.now : nil
        let claim = capture.sender.flatMap { admission.coordinator?.claim(of: $0) }
        lazy var data = effective?.data.map { $0 as Data }
        func copy() -> Data? { data }
        func elapsed() -> Duration { now - entered + (began?.duration(to: .now) ?? .zero) }
        let result = state.withLock { current -> (TapRouting?, Bool) in
            let live = current.machine.id == admission.source && current.receiving
            switch capture.sender {
            case let sender? where claim == nil || sender != current.machine.context.gestureSenders[sender.id] || current.coordinator !== admission.coordinator:
                return (nil, current.outputs.publish(nil, to: &slot))
            case _ where !live: return (nil, current.outputs.publish(nil, to: &slot))
            default: break
            }
            let ordered = (input != nil || excluded) && current.machine.replay.isOrdering && effective != nil && effective?.getIntegerValueField(.eventSourceUserData) != EventTapClient.replayMarker
            let pointer = output.routed.flatMap { value in value.type == .mouseMoved && current.followsPointer ? current.pointerDelivery(value, at: entered) : nil }
            switch (input, sample) {
            case (.other?, nil) where !ordered && elapsed() < current.machine.policy.minimumHold: return (.passThrough, current.outputs.publish(pointer, to: &slot))
            default: break
            }
            let (decision, delivery) = current.transition(at: now) { current -> (TapRouting, [InputEvent]) in
                switch sample?.buttonChange {
                case .cancelled: current.captures.cancelButtons(in: &current.machine)
                default: break
                }
                switch kind {
                case .tapDisabledByTimeout, .tapDisabledByUserInput: current.cancel()
                default: break
                }
                current.output.move = pointer?.move
                let step = sample.map { sample in current.machine.step(sample, at: now, acceptsHeldKeys: accepts, claim: { $0 == capture.sender ? claim : nil }, copying: copy) }
                switch input {
                case let input?: current.captures.record(input, capture: capture, output: output, sample: sample, in: &current.machine)
                case nil: break
                }
                let route = step?.routing ?? .passThrough
                let routing = ordered && route == .passThrough ? current.machine.replay.order(copying: copy) : route
                let events = step?.events ?? pointer?.events ?? []
                let held = current.machine.recordHold(elapsed(), at: entered)
                return (routing, held.isEmpty ? events : events + held)
            }
            return (decision, current.outputs.publish(delivery, to: &slot))
        }
        let returned: CGEvent? =
            switch result.0 {
            case .swallow: nil
            case .passThrough: effective
            case nil: event
            }
        return (returned, result.1)
    }

    private func wake(_ alarm: TapDelivery.Alarm) {
        let entered = client.uptime()
        let flags = alarm.readsFlags ? client.heldFlags() : []
        let accepts = acceptsHeldKeys()
        mutate { current in
            switch current.timer?.alarm {
            case alarm?:
                current.timer = nil
                let due = current.tap != nil && alarm.source == current.machine.id && current.machine.deadline == alarm.deadline && alarm.deadline <= entered
                let sample = TapEventSample(kind: current.machine.context.secureInputActive ? .flagsChanged : .null, location: current.machine.pointer, flags: flags, timestamp: entered)
                return ((), due ? current.machine.step(sample, at: entered, acceptsHeldKeys: accepts).events : [])
            default: return ((), [])
            }
        }
    }

    // --- [RAISES] ----------------------------------------------------------------------

    func remaining(for request: Raise) -> Duration? {
        let now = client.uptime()
        return state.withLock { current in
            let isPending = request.tapID == current.machine.id && current.machine.replay.isPending(request, at: now)
            return isPending ? request.deadline.map { deadline in deadline - now } ?? .zero : nil
        }
    }

    private func confirm(_ request: Raise) -> Task<Void, Never> {
        Task { [weak self, raise, logger] in
            do { _ = try await raise(request) } catch { logger.error("Could not confirm the pointer raise: \(error)") }
            self?.mutate { current in
                current.machine.replay.decide(request.id)
                return ((), [])
            }
        }
    }

    // --- [DELIVERY] --------------------------------------------------------------------

    @discardableResult private func mutate<Value: Sendable>(notifying signal: (any DispatchSourceUserDataAdd)? = nil, _ change: (inout State) -> (Value, [InputEvent])) -> Value {
        let now = client.uptime()
        let (value, pending) = state.withLock { current in
            let (value, delivery) = current.transition(at: now, change)
            current.outputs.append(delivery)
            return (value, delivery != nil)
        }
        notify(signal, pending: pending)
        return value
    }

    private func notify(_ signal: (any DispatchSourceUserDataAdd)?, pending: Bool) {
        switch signal {
        case let signal? where pending: signal.add(data: 1)
        case nil where pending: drain()
        default: ()
        }
    }

    private func drain() {
        var owns = false
        while let delivery = state.withLock({ $0.next(&owns, from: ring) }) { deliver(delivery) }
    }

    private func deliver(_ delivery: TapDelivery) {
        delivery.retired?.active.client.setEnabled(false)
        delivery.retired?.pointer?.client.setEnabled(false)
        delivery.gestures?(client.uptime())
        switch delivery.cancellation {
        case let cancellation?:
            filters.cancel()
            cancellation()
            state.withLock { $0.cancellations -= 1 }
        case nil: ()
        }
        delivery.activation?()
        delivery.withdrawn?.cancel()
        switch delivery.replay {
        case let batch?: replay(batch)
        case nil: ()
        }
        broadcast.enqueue(delivery.events)?()
        switch delivery.move {
        case let move?: pointerMoves.yield(.pointerMoved(location: move.location, timestamp: move.timestamp))
        case nil: ()
        }
        switch delivery.alarm {
        case let alarm?: schedule(alarm)
        case nil: ()
        }
        delivery.finished?.resolve()
    }

    private func replay(_ batch: TapReplay.Batch) {
        let now = client.uptime()
        let (withdrawn, requested) = state.withLock { current in
            let withdrawn = batch.withdrawn.compactMap { id in current.raising.removeValue(forKey: id) }
            return (withdrawn, batch.raises.filter { request in current.machine.replay.isPending(request, at: now) })
        }
        withdrawn.forEach { task in task.cancel() }
        requested.forEach { request in
            let task = confirm(request)
            state.withLock { current in current.raising[request.id] = task }
        }
        let refused = batch.packets.count { packet in packet.post?(packet.data) != true }
        state.withLock { current in current.machine.replay.completed(batch.packets) }
        let lost = batch.missing + refused
        switch lost {
        case 0: break
        default: logger.error("Replayed \(batch.packets.count - refused) saved events and lost \(lost)")
        }
    }

    private func schedule(_ alarm: TapDelivery.Alarm) {
        let due = clock.now.advanced(by: max(.zero, alarm.deadline - client.uptime()))
        let task = Task { [weak self, clock, logger] in
            do {
                try await clock.sleep(until: due)
                self?.wake(alarm)
            } catch is CancellationError { return } catch { logger.error("Event tap timer failed: \(error)") }
        }
        let retired = state.withLock { current -> Task<Void, Never>? in
            switch current.timer?.alarm {
            case alarm?:
                current.timer?.task = task
                return nil
            default: return task
            }
        }
        retired?.cancel()
    }
}
