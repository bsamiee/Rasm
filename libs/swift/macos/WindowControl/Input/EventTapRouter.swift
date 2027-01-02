internal import Algorithms
public import AppKit
internal import CasePathsCore
internal import Clocks
internal import Concurrency
internal import Containers
public import CoreGraphics
internal import DequeModule
internal import Desktop
internal import Dispatch
public import Encoding
internal import Foundation
internal import Interface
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
    public var triggerModifiers: Set<Modifier> = [.function]
    public var triggerButtons: Set<MouseButton> = [.center]
    public var selectionButton: MouseButton = .left
    public var reverseModifiers: Set<Modifier> = [.shift]
    @Init @Seconds public var doubleTapInterval: Duration = .seconds(NSEvent.doubleClickInterval)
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

    func holdsTrigger(_ modifiers: Set<Modifier>) -> Bool { !triggerModifiers.isEmpty && modifiers.isSuperset(of: triggerModifiers) }

    func cancels(_ press: SystemShortcut) -> Bool { escapeCancelsTrigger && press.keyCode == Key.Special.escape.codes.key }

    var eventMask: CGEventMask {
        let isTriggered = !triggerModifiers.isEmpty || !triggerButtons.isEmpty
        let initial = (drag?.eventMask ?? 0) | (isTriggered ? selectionButton.eventMask : 0)
        let mouse = chain(triggerButtons, clickThrough).reduce(initial) { mask, button in mask | button.eventMask }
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

    func reportsChange(of modifiers: Set<Modifier>) -> Bool { kind == .flagsChanged && (!modifiers.contains(.function) || Key.Special.byCode[keyCode]?.synthesizesFunctionModifier != true) }
}

extension TapEventSample {
    init(_ kind: CGEventType, _ event: CGEvent, deliveredAt entered: Duration, input: TapFilters.Input? = nil) {
        let timing = kind == .scrollWheel ? WheelEvent.Timing(scrollEvent: event, readAt: entered) : nil
        let movement = kind.isPointerMovement ? event.pointerDelta : .zero
        self.init(
            kind: kind, location: event.location, delta: CGVector(dx: movement.x, dy: movement.y), keyCode: event.keyCode(of: kind) ?? Key.unmappedCode,
            isAutoRepeat: kind == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0, buttonChange: kind.isMouseCancellation ? .cancelled : MouseButton.Change(event),
            flags: event.flags, timestamp: timing?.timestamp ?? event.uptime(readAt: entered), dockSwipe: kind == DockSwipe.eventType ? DockSwipe(event) : nil, wheel: timing,
            wheelSender: input?.traits.wheelSender ?? (timing == nil ? nil : event.senderID))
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
        var radialCommit = RadialMenuStyle.Commit.release()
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
                radialGestures: state.policy.radialGestures, radialInvocation: radial?.invocation, focused: state.resolveWindow(for: .focused),
                windows: Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) }), displays: displays, surfaces: surfaces), zones: Dictionary(uniqueKeysWithValues: zones),
            dropZones: surfaces.compactMapValues { surface in [.float, .strip].contains(state.layoutMode(for: state.workspaceKey(on: surface))) ? nil : .preferred },
            focusVerificationTimeout: state.policy.focusVerificationTimeout, radialCommit: state.policy.radialCommit, isLatched: radial?.menu.isLatched == true)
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
            let tap = try WindowControlError.catching {
                try unsafe EventTap(.location(location), eventsOfInterest: mask, options: options, enabled: false) { _, _, kind, event in handler(kind, event) }
            }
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
    final class Source: Sendable {
        let id = UUID()
        let missed = Atomic(false)
        let routing = Atomic(false)
    }

    let client: EventTapClient.Tap
    let source: Source

    init(_ client: EventTapClient.Tap, source: Source) { (self.client, self.source) = (client, source) }

    deinit { client.stop() }
}

private struct TapDelivery: Sendable {
    struct Alarm: Equatable, Sendable {
        let source: UUID
        let deadline: Duration
        let readsFlags: Bool
    }

    struct Activation: Sendable {
        let tap: InstalledTap?
        let pointer: InstalledTap?
        let enabled: Bool
        let follows: Bool
        let force: Bool

        func apply() {
            let changes = [(tap, enabled, force), (pointer, follows, false)]
            changes.filter { tap, enabled, force in force || tap?.client.isEnabled() != enabled }.forEach { tap, enabled, _ in tap?.client.setEnabled(enabled) }
        }
    }

    struct Cancellation: Sendable {
        let coordinator: MultitouchRecognizer?

        func deliver(to router: EventTapRouter) { router.cancelInput(coordinator) }
    }

    struct Gestures: Sendable {
        let coordinator: MultitouchRecognizer
        let projection: TrackpadGestureEvent.Projection
        let availability: MultitouchRecognizer.Availability

        func apply(at now: Duration) { coordinator.update(projection, availability: availability, at: now) }
    }

    var events: [InputEvent] = []
    var move: (location: CGPoint, timestamp: Duration)?
    var retired: [InstalledTap] = []
    var activation: Activation?
    var cancellation: Cancellation?
    var gestures: Gestures?
    var withdrawn: Task<Void, Never>?
    var alarm: Alarm?
    var replay: TapReplay.Batch?
    var finished: Deferred<Void, Never>?

    var isEmpty: Bool {
        events.isEmpty && move == nil && retired.isEmpty && activation == nil && cancellation == nil && gestures == nil && withdrawn == nil && alarm == nil && replay == nil && finished == nil
    }
}

private struct TapDeliveryQueue: Sendable {
    private var controls = Deque<(after: UInt64, delivery: TapDelivery)>()
    private var published: UInt64 = 0
    private var delivered: UInt64 = 0
    private var draining = false
    var writer: InstalledTap.Source?
    var routing: Bool { writer?.routing.load(ordering: .acquiring) == true }

    mutating func append(_ delivery: TapDelivery?) -> Bool {
        switch delivery {
        case nil: return false
        case let delivery?:
            controls.append((published, delivery))
            return true
        }
    }

    mutating func publish(_ delivery: TapDelivery?, to slot: inout TapDelivery?) -> Bool {
        writer = nil
        slot = delivery
        published &+= delivery == nil ? 0 : 1
        return delivered != published || !controls.isEmpty
    }

    mutating func next(_ owns: inout Bool, from ring: RingBuffer<TapDelivery>) -> TapDelivery? {
        let occupied = draining && !owns
        let next = occupied || routing ? nil : pop(from: ring)
        (owns, draining) = (next != nil, occupied || next != nil)
        return next
    }

    private mutating func pop(from ring: RingBuffer<TapDelivery>) -> TapDelivery? {
        let control = controls.first.flatMap { control in control.after == delivered ? controls.popFirst() : nil }
        let routed = control == nil && delivered != published ? ring.popFirst() : nil
        delivered &+= routed == nil ? 0 : 1
        return control?.delivery ?? routed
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

        var claim: GestureClaim? { capture.sender.flatMap { sender in coordinator?.claim(of: sender) } }

        var isClaimed: Bool {
            switch input {
            case .swipe?, .gesture?: claim != nil
            case .press?, .wheel?, .flags?, .cancelled?, .other?, nil: true
            }
        }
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
        var outputs = TapDeliveryQueue()
        var output = TapDelivery()
        var finished: Deferred<Void, Never>?

        var tap: InstalledTap? { machine.replay.origin }
        var admitted: Bool { unmet.isEmpty && finished == nil }
        var receiving: Bool { tap?.source.missed.load(ordering: .acquiring) == false && cancellations == 0 && !machine.isCutOff }
        var acceptsKeys: Bool { receiving && !machine.context.secureInputActive }
        var availability: MultitouchRecognizer.Availability {
            switch (unmet.contains(.onConsole), machine.isCovered) {
            case (true, _): .offline
            case (false, true): .contacts
            case (false, false): .gestures
            }
        }
        var followsPointer: Bool { machine.policy.trackPointerMovement && (readsPointer || machine.tracksPointer) }

        func activation(force: Bool = false) -> TapDelivery.Activation { .init(tap: tap, pointer: pointer, enabled: !machine.isCutOff, follows: followsPointer, force: force) }

        var gestures: TapDelivery.Gestures? { coordinator.map { .init(coordinator: $0, projection: machine.context.desktop.projection, availability: availability) } }

        mutating func cancellation(requested: Bool, preservingDesktop: Bool = false) -> TapDelivery.Cancellation? {
            switch output.cancellation {
            case nil where requested:
                captures.cancel(preservingDesktop: preservingDesktop)
                cancellations += 1
                return .init(coordinator: coordinator)
            case let prior: return prior
            }
        }

        mutating func interrupt() -> [InputEvent] {
            output.cancellation = cancellation(requested: true)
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
            captures.retireSenders(except: context.gestureSenders)
            let changed = machine.context.desktop.projection != context.desktop.projection
            let events = machine.adopt(context)
            output.gestures = changed ? gestures : nil
            return events
        }

        mutating func replace(
            _ tap: InstalledTap?, pointer: InstalledTap?, id: UUID = UUID(), policy: EventTapPolicy? = nil, mask: CGEventMask = 0, modifiers: NSEvent.ModifierFlags = []
        ) -> [InputEvent] {
            output.retired = [self.tap, self.pointer].compactMap(\.self)
            let preserve = self.tap != nil && tap != nil
            output.cancellation = cancellation(requested: self.tap != nil, preservingDesktop: preserve)
            let events = machine.replace(id: id, policy: policy ?? desired, origin: tap, preservingCaptures: preserve, modifiers: modifiers)
            (self.pointer, desktopMask, revision) = (pointer, mask, revision &+ 1)
            return events
        }

        mutating func transition<Value>(at now: Duration, cancelling: Bool = false, _ change: (inout Self) -> (Value, [InputEvent])) -> (Value, TapDelivery?) {
            let (id, followed, covered) = (machine.id, followsPointer, availability)
            let (secured, cutOff) = (machine.context.secureInputActive, machine.isCutOff)
            let (value, events) = change(&self)
            let disabled = !cutOff && machine.isCutOff
            let recovery: (enables: Bool, events: [InputEvent]) = tap == nil ? (false, []) : machine.takeRecovery(at: now)
            let interrupted = cancelling || disabled || !secured && machine.context.secureInputActive
            output.cancellation = cancellation(requested: interrupted && tap != nil)
            output.events = recovery.events.isEmpty ? events : events + recovery.events
            let force = disabled || recovery.enables
            let synchronize = force || id != machine.id || followed != followsPointer
            output.activation = synchronize ? activation(force: force) : output.activation
            output.gestures = covered != availability ? gestures : output.gestures
            output.replay = machine.replay.takeBatch()
            let alarm = tap == nil ? nil : machine.deadline.map { deadline in TapDelivery.Alarm(source: machine.id, deadline: deadline, readsFlags: machine.context.secureInputActive) }
            (output.withdrawn, output.alarm, timer) = timer?.alarm == alarm ? (nil, nil, timer) : (timer?.task, alarm, alarm.map { alarm in (alarm, nil) })
            let delivery = exchange(&output, with: TapDelivery())
            return (value, delivery.isEmpty ? nil : delivery)
        }

        mutating func accept(_ input: TapFilters.Input?, source: UUID, at now: Duration) -> Admission? {
            let isLive = machine.id == source && receiving
            let filtered = isLive && !machine.context.secureInputActive ? input : nil
            let capture = filtered.map { input in captures.capture(of: input, in: machine, at: now) } ?? TapFilters.Capture()
            outputs.writer = isLive ? tap?.source : outputs.writer
            outputs.writer?.routing.store(isLive, ordering: .releasing)
            return isLive ? Admission(source: source, mask: desktopMask, input: filtered, capture: capture, coordinator: capture.sender == nil ? nil : coordinator) : nil
        }

        mutating func pointerDelivery(_ event: CGEvent, at now: Duration) -> TapDelivery? {
            let location = event.location
            let moves = machine.tracksPointer ? machine.movePointer(to: location, holding: event.flags.modifiers) : []
            let move = machine.tracksPointer ? nil : (location, event.uptime(readAt: now))
            return moves.isEmpty && move == nil ? nil : TapDelivery(events: moves, move: move)
        }

        mutating func next(_ owns: inout Bool, from ring: RingBuffer<TapDelivery>, at now: Duration) -> TapDelivery? {
            let lost = !outputs.routing && tap?.source.missed.exchange(false, ordering: .acquiringAndReleasing) == true
            let interruption = lost ? transition(at: now) { current in ((), current.interrupt()) }.1 : nil
            _ = outputs.append(interruption)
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
    var acceptsHeldInput: Bool { acceptsHeldKeys() && state.withLock(\.acceptsKeys) }

    func capturedKey(_ code: CGKeyCode) -> Bool { state.withLock { current in current.acceptsKeys && (current.machine.captured(.key(code)) || current.captures.capturedKey(code)) } }

    // --- [LIFECYCLE] -------------------------------------------------------------------

    func start(policy: EventTapPolicy? = nil, secureInputActive: Bool) throws(WindowControlError) {
        let (source, active, pointer) = state.withLock { current in (current.machine.id, current.receiving ? current.tap : nil, current.followsPointer ? current.pointer : nil) }
        let disabled = active?.client.isEnabled() == false || pointer?.client.isEnabled() == false
        let replacement = mutate { current -> (Installation?, [InputEvent]) in
            current.revision &+= 1
            current.desired = policy ?? current.desired
            current.desired.clamp()
            let interrupted = disabled && source == current.machine.id && current.receiving ? current.interrupt() : []
            let secured = current.machine.context.secureInputActive != secureInputActive
            let events = secured ? current.adopt(current.machine.context.with { $0.secureInputActive = secureInputActive }) : []
            let isInstalled = current.tap != nil && current.machine.policy == current.desired
            let continuations: NSEvent.EventTypeMask = [.leftMouseDragged, .leftMouseUp, .rightMouseDragged, .rightMouseUp, .otherMouseDragged, .otherMouseUp, .mouseCancelled]
            let mask = current.desired.eventMask | (current.desktopMask & CGEventMask(continuations.rawValue))
            return (current.admitted && !isInstalled ? Installation(policy: current.desired, mask: mask, revision: current.revision) : nil, interrupted + events)
        }
        try replacement?.install(on: self)
    }

    private struct Installation {
        let policy: EventTapPolicy
        let mask: CGEventMask
        let revision: UInt64

        func install(on router: EventTapRouter) throws(WindowControlError) {
            let source = InstalledTap.Source()
            let passive = policy.trackPointerMovement && !CGEventType.mouseMoved.isIncluded(in: router.filters.mask)
            let pointer = try passive ? InstalledTap(router.pointerTap(at: policy.tapLocation, source: source), source: source) : nil
            let active = try InstalledTap(
                router.client.start(policy.tapLocation, mask | router.filters.mask, .defaultTap) { [weak router] kind, event in
                    router.map { router in router.route(kind, event, source: source) } ?? event
                }, source: source)
            let modifiers = router.client.initialModifiers()
            router.mutate { current in
                let install = current.admitted && current.revision == revision
                return ((), install ? current.replace(active, pointer: pointer, id: source.id, policy: policy, mask: mask, modifiers: modifiers) : [])
            }
        }
    }

    private func pointerTap(at location: CGEventTapLocation, source: InstalledTap.Source) throws(WindowControlError) -> EventTapClient.Tap {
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
        let presented = state.interactionMode[case: \.radial]?.invocation
        mutate { current in
            current.machine.dismiss(input.flatMap { input in input.invocation == presented ? nil : input.invocation })
            return ((), [])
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

    func recordAppGesture(_ gesture: TrackpadGestureEvent?) {
        let coordinator = state.withLock(\.coordinator)
        let now = client.uptime()
        let claim = gesture?.session.sender.flatMap { sender in coordinator?.claim(of: sender) }
        let isTracked = gesture.map { gesture in coordinator?.isCurrent(gesture) == true && claim?.tracking == gesture.session.id } == true
        mutate { current in
            let isLive = isTracked && coordinator === current.coordinator && current.acceptsKeys
            current.machine.record(gesture, isClaimable: isLive, at: now)
            return ((), [])
        }
    }

    func cancelSwitcher() { mutate { current in ((), current.machine.cancelSwitcher()) } }

    private func receive(_ event: CGEvent, source: InstalledTap.Source, _ route: (inout TapDelivery?) -> (CGEvent?, Bool)?) -> CGEvent? {
        let result =
            ring.write { slot in
                defer { source.routing.store(false, ordering: .releasing) }
                return route(&slot)
            } ?? nil
        switch result {
        case (let returned, let pending)?:
            notify(signal, pending: pending || source.missed.load(ordering: .acquiring))
            return returned
        case nil:
            source.missed.store(true, ordering: .releasing)
            notify(signal, pending: true)
            return event
        }
    }

    private func observePointer(_ kind: CGEventType, _ event: CGEvent, source: InstalledTap.Source) {
        let now = client.uptime()
        let isExcluded = filters.excludes(event.getIntegerValueField(.eventSourceUserData))
        _ = receive(event, source: source) { slot in
            let notify = state.withLockIfAvailable { current in
                let isLive = current.machine.id == source.id && current.followsPointer && current.receiving && current.pointer != nil
                let delivery: TapDelivery? =
                    switch kind {
                    case _ where !isLive: nil
                    case .mouseMoved: isExcluded ? nil : current.pointerDelivery(event, at: now)
                    case _ where kind.isDisableNotice: current.transition(at: now) { current in ((), current.interrupt()) }.1
                    default: nil
                    }
                return isLive && current.outputs.publish(delivery, to: &slot)
            }
            return notify.map { (event, $0) }
        }
    }

    private func route(_ kind: CGEventType, _ event: CGEvent, source: InstalledTap.Source) -> CGEvent? {
        let entered = client.uptime()
        let tag = kind.isDisableNotice ? nil : event.getIntegerValueField(.eventSourceUserData)
        let excluded = tag.map(filters.excludes) == true
        let bypass = tag == EventTapClient.replayMarker || excluded && state.withLockIfAvailable(\.machine.replay.isOrdering) == false
        return bypass
            ? event
            : receive(event, source: source) { slot in
                let observes = !excluded && (kind.isIncluded(in: filters.mask) || kind == DockSwipe.eventType || kind.isMouseCancellation)
                let input = observes ? TapFilters.Input(kind, event, at: entered) : nil
                switch state.withLockIfAvailable({ $0.accept(input, source: source.id, at: entered) }) {
                case nil: return nil
                case .some(nil): return (event, false)
                case let admission?? where admission.isClaimed: return process(kind, event, admission: admission, excluded: excluded, entered: entered, into: &slot)
                case .some(.some): return state.withLockIfAvailable { $0.outputs.publish(nil, to: &slot) }.map { (event, $0) }
                }
            }
    }

    private func process(_ kind: CGEventType, _ event: CGEvent, admission: Admission, excluded: Bool, entered: Duration, into slot: inout TapDelivery?) -> (event: CGEvent?, notify: Bool)? {
        let input = admission.input
        var capture = admission.capture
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
        let claim = admission.claim
        lazy var data = effective?.data.map { $0 as Data }
        func copy() -> Data? { data }
        func elapsed() -> Duration { now - entered + (began?.duration(to: .now) ?? .zero) }
        let result = state.withLockIfAvailable { current -> (TapRouting?, Bool) in
            let isSenderLive = capture.sender.map { sender in claim != nil && sender == current.machine.context.gestureSenders[sender.id] && current.coordinator === admission.coordinator } ?? true
            let isLive = isSenderLive && current.machine.id == admission.source && current.receiving
            let isOrdered =
                (input != nil || excluded) && current.machine.replay.isOrdering && effective.map { event in event.getIntegerValueField(.eventSourceUserData) != EventTapClient.replayMarker } == true
            let moved = output.routed.flatMap { value in isLive && value.type == .mouseMoved && current.followsPointer ? current.pointerDelivery(value, at: entered) : nil }
            switch input {
            case _ where !isLive: return (nil, current.outputs.publish(nil, to: &slot))
            case .other? where sample == nil && !isOrdered && elapsed() < current.machine.policy.minimumHold: return (.passThrough, current.outputs.publish(moved, to: &slot))
            case .press?, .wheel?, .swipe?, .gesture?, .flags?, .cancelled?, .other?, nil:
                let (decision, delivery) = current.transition(at: now, cancelling: kind.isDisableNotice) { current -> (TapRouting, [InputEvent]) in
                    current.captures.cancelButtons(after: sample?.buttonChange, in: &current.machine)
                    current.output.move = moved?.move
                    let step = sample.map { sample in current.machine.step(sample, at: now, acceptsHeldKeys: accepts, claim: { $0 == capture.sender ? claim : nil }, copying: copy) }
                    current.captures.record(input, capture: capture, output: output, sample: sample, in: &current.machine)
                    let route = step?.routing ?? .passThrough
                    let routing = isOrdered && route == .passThrough ? current.machine.replay.order(copying: copy) : route
                    let events = step?.events ?? moved?.events ?? []
                    let held = current.machine.recordHold(elapsed(), at: entered)
                    return (routing, held.isEmpty ? events : events + held)
                }
                return (decision, current.outputs.publish(delivery, to: &slot))
            }
        }
        return result.map { route, pending in
            switch route {
            case .swallow: (nil, pending)
            case .passThrough: (effective, pending)
            case nil: (event, pending)
            }
        }
    }

    private func wake(_ alarm: TapDelivery.Alarm) {
        let entered = client.uptime()
        let flags = alarm.readsFlags ? client.heldFlags() : []
        let accepts = acceptsHeldKeys()
        mutate { current in
            let isDue = current.timer?.alarm == alarm
            current.timer = isDue ? nil : current.timer
            let isLive = isDue && current.tap != nil && alarm.source == current.machine.id && current.machine.deadline == alarm.deadline && alarm.deadline <= entered
            let sample = TapEventSample(kind: current.machine.context.secureInputActive ? .flagsChanged : .null, location: current.machine.pointer, flags: flags, timestamp: entered)
            return ((), isLive ? current.machine.step(sample, at: entered, acceptsHeldKeys: accepts).events : [])
        }
    }

    // --- [RAISES] ----------------------------------------------------------------------

    func focusAction(for request: Raise) -> TapReplay.FocusAction? {
        let now = client.uptime()
        return state.withLock { current in request.tapID == current.machine.id ? current.machine.replay.focusAction(for: request, at: now) : nil }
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
            return (value, current.outputs.append(delivery))
        }
        notify(signal, pending: pending)
        return value
    }

    private func notify(_ signal: (any DispatchSourceUserDataAdd)?, pending: Bool) {
        switch signal {
        case let signal?: signal.add(data: pending ? 1 : 0)
        case nil: drain()
        }
    }

    private func drain() {
        let now = client.uptime()
        sequence(state: false) { [self] owns in state.withLock { $0.next(&owns, from: ring, at: now) } }.forEach(deliver)
    }

    fileprivate func cancelInput(_ coordinator: MultitouchRecognizer?) {
        filters.cancel()
        coordinator?.interrupt()
        state.withLock { current in current.cancellations -= 1 }
    }

    private func deliver(_ delivery: TapDelivery) {
        delivery.retired.forEach { tap in tap.client.setEnabled(false) }
        delivery.gestures?.apply(at: client.uptime())
        delivery.cancellation?.deliver(to: self)
        delivery.activation?.apply()
        delivery.withdrawn?.cancel()
        replay(delivery.replay)
        broadcast.enqueue(delivery.events)?()
        delivery.move.flatMap { move in pointerMoves.enqueue(element: .pointerMoved(location: move.location, timestamp: move.timestamp)) }?()
        schedule(delivery.alarm)
        delivery.finished?.resolve()
    }

    private func replay(_ batch: TapReplay.Batch?) {
        switch batch {
        case nil: return
        case let batch?:
            let now = client.uptime()
            let (withdrawn, requested) = state.withLock { current in
                let withdrawn = batch.withdrawn.compactMap { id in current.raising.removeValue(forKey: id) }
                return (withdrawn, batch.raises.filter { request in request.tapID == current.machine.id && current.machine.replay.focusAction(for: request, at: now) != nil })
            }
            withdrawn.forEach { task in task.cancel() }
            requested.forEach { request in
                let task = confirm(request)
                state.withLock { current in current.raising[request.id] = task }
            }
            let refused = batch.packets.count { packet in packet.post?(packet.data) != true }
            state.withLock { current in current.machine.replay.completed(batch.packets) }
            let lost = batch.missing + refused
            logger.log(level: lost == 0 ? .debug : .error, "Replayed \(batch.packets.count - refused) saved events and lost \(lost)")
        }
    }

    private func schedule(_ alarm: TapDelivery.Alarm?) {
        switch alarm {
        case nil: return
        case let alarm?:
            let due = clock.now.advanced(by: max(.zero, alarm.deadline - client.uptime()))
            let task = Task { [weak self, clock, logger] in
                do {
                    try await clock.sleep(until: due)
                    self?.wake(alarm)
                } catch is CancellationError { return } catch { logger.error("Event tap timer failed: \(error)") }
            }
            let retired = state.withLock { current -> Task<Void, Never>? in
                let isCurrent = current.timer?.alarm == alarm
                current.timer = isCurrent ? (alarm, task) : current.timer
                return isCurrent ? nil : task
            }
            retired?.cancel()
        }
    }
}
