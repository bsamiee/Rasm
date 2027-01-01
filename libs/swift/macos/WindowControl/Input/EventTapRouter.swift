internal import Algorithms
internal import AppKit
internal import CasePathsCore
internal import Clocks
internal import Concurrency
internal import Containers
public import CoreGraphics
internal import Desktop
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

    func eventMask(keeping capturedButtons: Set<MouseButton>) -> CGEventMask {
        let usesLeft = triggerModifier != nil || triggerButton != nil || drag != nil
        let configured: [MouseButton?] = [triggerButton, drag?.spanButton, usesLeft ? .left : nil]
        let buttons = capturedButtons.union(clickThrough).union(configured.compactMap(\.self))
        let kinds: [CGEventType?] = [.keyDown, .keyUp, .flagsChanged, systemGestureHoldDuration > .zero ? DockSwipe.eventType : nil, scrollToRaise ? .scrollWheel : nil]
        let mask = kinds.lazy.compactMap(\.self).reduce(CGEventMask.zero) { mask, kind in mask | 1 << kind.rawValue }
        return buttons.reduce(mask) { mask, button in mask | button.eventMask }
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

    var modifiers: Set<Modifier> { flags.modifiers }

    func reportsChange(of modifier: Modifier?) -> Bool { kind == .flagsChanged && (modifier != .function || Key.Special.byCode[keyCode]?.synthesizesFunctionModifier != true) }
}

extension TapEventSample {
    init(_ kind: CGEventType, _ event: CGEvent, deliveredAt entered: Duration) {
        let isKey = [.keyDown, .keyUp, .flagsChanged].contains(kind)
        let isMotion = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged].contains(kind)
        self.init(
            kind: kind, location: event.location, delta: isMotion ? CGVector(dx: event.getDoubleValueField(.mouseEventDeltaX), dy: event.getDoubleValueField(.mouseEventDeltaY)) : .zero,
            keyCode: (isKey ? CGKeyCode(exactly: event.getIntegerValueField(.keyboardEventKeycode)) : nil) ?? Key.unmappedCode,
            isAutoRepeat: kind == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0, buttonChange: MouseButton.Change(event), flags: event.flags,
            timestamp: kind == .scrollWheel ? entered : event.uptime(readAt: entered), dockSwipe: kind == DockSwipe.eventType ? DockSwipe(event) : nil,
            wheel: kind == .scrollWheel ? WheelEvent.Timing(scrollEvent: event, readAt: entered) : nil)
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

    fileprivate static let replayMarker = Int64.random(in: 1 ... .max)

    static let live = Self(
        start: { location, mask, options, handler throws(WindowControlError) in
            let tap = try WindowControlError.catching {
                try EventTap(.location(location), eventsOfInterest: mask, options: options, enabled: false) { _, kind, event in handler(kind, event) ? nil : event }
            }
            return Tap(
                stop: { tap.invalidate() }, setEnabled: { isEnabled in tap.isEnabled = isEnabled }, isEnabled: { tap.isEnabled },
                replay: { data in
                    let event = CGEvent(withDataAllocator: nil, data: data as CFData)
                    event?.setIntegerValueField(.eventSourceUserData, value: replayMarker)
                    event?.post(tap: location)
                    return event != nil
                })
        }, initialModifiers: { PhysicalKeys.heldModifiers }, heldFlags: { CGEventSource.flagsState(.hidSystemState) }, uptime: { SuspendingClock().systemEpoch.duration(to: .now) })

    var start: @Sendable (CGEventTapLocation, CGEventMask, CGEventTapOptions, @escaping @Sendable (CGEventType, CGEvent) -> Bool) throws(WindowControlError) -> Tap
    var initialModifiers: @Sendable () -> NSEvent.ModifierFlags = { [] }
    var heldFlags: @Sendable () -> CGEventFlags = { [] }
    var uptime: @Sendable () -> Duration
}

final class InstalledTap: Sendable {
    let client: EventTapClient.Tap

    init(_ client: EventTapClient.Tap) { self.client = client }

    deinit { client.stop() }
}

final class EventTapRouter: Sendable {
    struct Raise: Equatable, Sendable {
        let id: UUID
        let tapID: UUID
        let window: WindowSnapshot
        let location: CGPoint
        let deadline: Duration?
    }

    private struct State {
        var machine: TapRouterState
        var desired: EventTapPolicy
        var revision: UInt64 = 0
        var pointer: InstalledTap?
        var coordinator: MultitouchRecognizer?
        var readsPointer = false
        var followsPointer: Bool { readsPointer || machine.tracksPointer }
        var unmet: Set<TapCondition> = []
        var timer: (source: UUID, deadline: Duration, task: Task<Void, Never>)?
        var raising: [UUID: Task<Void, Never>] = [:]
        var outputs = SerialQueue<@Sendable () -> Void>()

        var tap: InstalledTap? { machine.replay.origin }
        var admitsKeys: Bool { tap != nil && machine.admitsKeys }
        var isBlocked: Bool { machine.isCovered || unmet.contains(.onConsole) }

        mutating func replace(_ tap: InstalledTap?, pointer: InstalledTap?, id: UUID = UUID(), policy: EventTapPolicy? = nil, modifiers: NSEvent.ModifierFlags = []) -> [InputEvent] {
            let former = [self.tap, self.pointer].compactMap(\.self)
            let events = machine.replace(id: id, policy: policy ?? desired, origin: tap, preservingCaptures: self.tap != nil && tap != nil, modifiers: modifiers)
            (self.pointer, revision) = (pointer, revision &+ 1)
            outputs.append { former.forEach { tap in tap.client.setEnabled(false) } }
            return events
        }

        mutating func synchronize() {
            let taps = [(tap, !machine.isCutOff), (pointer, followsPointer)]
            outputs.append { taps.filter { tap, enabled in tap.map { $0.client.isEnabled() != enabled } == true }.forEach { tap, enabled in tap?.client.setEnabled(enabled) } }
        }

        mutating func step(_ sample: TapEventSample, at now: Duration, acceptsHeldKeys: Bool, copying: () -> Data? = { nil }) -> (events: [InputEvent], routing: TapRouting) {
            machine.step(sample, at: now, acceptsHeldKeys: acceptsHeldKeys, claim: { [coordinator] sender in coordinator?.claim(of: sender) }, copying: copying)
        }
    }

    let pointerMoves = Broadcast<InputEvent>()
    private let client: EventTapClient
    private let broadcast: Broadcast<InputEvent>
    private let acceptsHeldKeys: @Sendable () -> Bool
    private let raise: @Sendable (Raise) async throws(WindowControlError) -> Bool
    private let clock: AnyClock<Duration>
    private let state: Mutex<State>
    private let logger = Logger()

    init(
        broadcast: Broadcast<InputEvent>, policy: EventTapPolicy = .default, context: TapContext = TapContext(), acceptsHeldKeys: @escaping @Sendable () -> Bool = { true },
        clock: any Clock<Duration> = SuspendingClock(), client: EventTapClient = .live, raise: @escaping @Sendable (Raise) async throws(WindowControlError) -> Bool = { _ in false }
    ) {
        (self.client, self.broadcast, self.acceptsHeldKeys, self.raise, self.clock) = (client, broadcast, acceptsHeldKeys, raise, AnyClock(clock))
        let machine = TapRouterState(policy: policy, context: context)
        state = Mutex(State(machine: machine, desired: machine.policy))
    }

    deinit { stop() }

    var id: UUID { state.withLock(\.machine.id) }
    var desktop: TapContext.Desktop { state.withLock(\.machine.context.desktop) }
    var isRunning: Bool { state.withLock { current in current.tap != nil } }
    var isAdmitted: Bool { state.withLock(\.unmet.isEmpty) }
    var admitsHeldInput: Bool { acceptsHeldKeys() && state.withLock(\.admitsKeys) }

    func capturedKey(_ code: CGKeyCode) -> Bool { state.withLock { current in current.admitsKeys && current.machine.capturedKey(code) } }

    // --- [LIFECYCLE]

    func start(policy: EventTapPolicy? = nil, secureInputActive: Bool) throws(WindowControlError) {
        let (next, revision, buttons) = mutate { current -> ((EventTapPolicy?, UInt64, Set<MouseButton>), [InputEvent]) in
            current.revision &+= 1
            current.desired = policy ?? current.desired
            current.desired.clamp()
            let events = current.machine.adopt(current.machine.context.with { context in context.secureInputActive = secureInputActive })
            current.synchronize()
            let isCurrent = current.tap != nil && current.machine.policy == current.desired
            return ((isCurrent || !current.unmet.isEmpty ? nil : current.desired, current.revision, current.machine.buttons), events)
        }
        switch next {
        case let policy?: try install(policy, keeping: buttons, at: revision)
        case nil: ()
        }
    }

    private func install(_ policy: EventTapPolicy, keeping buttons: Set<MouseButton>, at revision: UInt64) throws(WindowControlError) {
        let id = UUID()
        let pointer = try policy.trackPointerMovement ? InstalledTap(pointerTap(at: policy.tapLocation, source: id)) : nil
        let filter = try InstalledTap(client.start(policy.tapLocation, policy.eventMask(keeping: buttons), .defaultTap) { [weak self] kind, event in self?.route(kind, event, source: id) == .swallow })
        let modifiers = client.initialModifiers()
        let claimed = mutate { current -> (Set<MouseButton>?, [InputEvent]) in
            let isCurrent = current.revision == revision && current.unmet.isEmpty
            let claimed = isCurrent && !current.machine.buttons.isSubset(of: buttons) ? current.machine.buttons : nil
            return (claimed, isCurrent && claimed == nil ? current.replace(filter, pointer: pointer, id: id, policy: policy, modifiers: modifiers) : [])
        }
        switch claimed {
        case let claimed?: try install(policy, keeping: claimed, at: revision)
        case nil: ()
        }
    }

    private func pointerTap(at location: CGEventTapLocation, source: UUID) throws(WindowControlError) -> EventTapClient.Tap {
        try client.start(location, 1 << CGEventType.mouseMoved.rawValue, .listenOnly) { [weak self] kind, event in
            self?.observePointer(kind, event, source: source)
            return false
        }
    }

    private func observePointer(_ kind: CGEventType, _ event: CGEvent, source: UUID) {
        let isReplay = kind == .mouseMoved && event.getIntegerValueField(.eventSourceUserData) == EventTapClient.replayMarker
        let move = kind == .mouseMoved && !isReplay ? InputEvent.pointerMoved(location: event.location, timestamp: event.uptime(readAt: client.uptime())) : nil
        let deliver = state.withLock { current -> (@Sendable () -> Void)? in
            let follows = current.machine.id == source && current.followsPointer && current.unmet.isEmpty
            switch move {
            case .pointerMoved(let location, _) where follows && current.machine.tracksPointer: return broadcast.enqueue(current.machine.movePointer(to: location, holding: event.flags.modifiers))
            case let move? where follows: return pointerMoves.enqueue([move])
            case nil where follows && kind.isDisableNotice:
                let pointer = current.pointer
                return { pointer?.client.setEnabled(true) }
            default: return nil
            }
        }
        deliver?()
    }

    func setCondition(_ condition: TapCondition, isMet: Bool) {
        mutate { current in
            let isChanged = isMet ? current.unmet.remove(condition) != nil : current.unmet.insert(condition).inserted
            current.revision &+= isChanged ? 1 : 0
            return ((), isMet || !isChanged ? [] : current.replace(nil, pointer: nil))
        }
    }

    func stop() {
        mutate { current in
            current.revision &+= 1
            return ((), current.tap == nil && current.timer == nil ? [] : current.replace(nil, pointer: nil))
        }
    }

    // --- [CONTEXT]

    func connect(_ coordinator: MultitouchRecognizer) {
        mutate(updatingGestures: true) { current in
            current.coordinator = coordinator
            return ((), [])
        }
    }

    func update(_ edit: @Sendable (inout TapContext) -> Void) { mutate(updatingGestures: true) { current in ((), current.machine.adopt(current.machine.context.with(edit))) } }

    func project(_ state: DesktopState, shortcuts: OrderedDictionary<SystemShortcut, SystemWindowCommand>) {
        let (prior, keys, followed) = self.state.withLock { current in (current.machine.context.desktop, current.machine.context.switcherShortcuts, current.readsPointer) }
        let desktop = TapContext.Desktop(state, reusing: prior)
        let readsPointer = state.readsPointer
        switch (desktop, shortcuts, readsPointer) {
        case (prior, keys, followed): ()
        case (prior, keys, _): followPointer(readsPointer)
        default:
            mutate(updatingGestures: desktop.projection != prior.projection) { current in
                current.readsPointer = readsPointer
                return ((), current.machine.adopt(current.machine.context.with { context in (context.desktop, context.switcherShortcuts) = (desktop, shortcuts) }))
            }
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

    // --- [ROUTING]

    func pressSecured(_ shortcut: SystemShortcut) -> Bool {
        let accepts = acceptsHeldKeys()
        return mutate { current in
            let events = accepts && current.tap != nil ? current.machine.pressSecured(shortcut, at: client.uptime()) : nil
            return (events != nil, events ?? [])
        }
    }

    func recordAppGesture(_ gesture: TrackpadGestureEvent) {
        mutate { current in
            let claim = gesture.session.sender.flatMap { sender in current.coordinator?.claim(of: sender) }
            current.machine.record(gesture, isClaimable: claim?.tracking == gesture.session.id && current.tap != nil, at: client.uptime())
            return ((), [])
        }
    }

    func cancelSwitcher() { mutate { current in ((), current.machine.cancelSwitcher()) } }

    private func route(_ kind: CGEventType, _ event: CGEvent, source: UUID) -> TapRouting {
        let entered = client.uptime()
        let accepts = acceptsHeldKeys()
        return mutate { current in
            let sample: TapEventSample
            switch kind {
            case _ where current.tap == nil || current.machine.id != source: return (.passThrough, [])
            case _ where kind.isDisableNotice: sample = TapEventSample(kind: kind, location: current.machine.pointer, timestamp: entered)
            case _ where event.getIntegerValueField(.eventSourceUserData) == EventTapClient.replayMarker: return (.passThrough, [])
            default: sample = TapEventSample(kind, event, deliveredAt: entered)
            }
            let step = current.step(sample, at: client.uptime(), acceptsHeldKeys: accepts) { event.data.map { data in data as Data } }
            return (step.routing, step.events + current.machine.recordHold(client.uptime() - entered, at: entered))
        }
    }

    private func wake(source: UUID, deadline: Duration, flags: CGEventFlags) {
        let entered = client.uptime()
        let accepts = acceptsHeldKeys()
        mutate { current in
            switch current.timer {
            case let timer? where timer.source == source && timer.deadline == deadline:
                current.timer = nil
                let due = current.tap != nil && source == current.machine.id && current.machine.deadline == deadline && deadline <= entered
                let sample = TapEventSample(kind: current.machine.context.secureInputActive ? .flagsChanged : .null, location: current.machine.pointer, flags: flags, timestamp: entered)
                return ((), due ? current.step(sample, at: client.uptime(), acceptsHeldKeys: accepts).events : [])
            default: return ((), [])
            }
        }
    }

    // --- [RAISES]

    func remaining(for request: Raise) -> Duration? {
        state.withLock { current in
            let now = client.uptime()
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

    // --- [DELIVERY]

    @discardableResult private func mutate<Value: Sendable>(updatingGestures: Bool = false, _ change: (inout State) -> (Value, [InputEvent])) -> Value {
        let value = state.withLock { current -> Value in
            let opening = (isBlocked: current.isBlocked, isCutOff: current.machine.isCutOff)
            let (source, followed) = (current.machine.id, current.followsPointer)
            let (value, events) = change(&current)
            switch (current.machine.id, current.followsPointer) {
            case (source, followed): ()
            default: current.synchronize()
            }
            settle(&current, since: opening, emitting: events, updatingGestures: updatingGestures)
            return value
        }
        sequence(state: false) { owns in self.state.withLock { current in current.outputs.next(&owns) } }.forEach { work in work() }
        return value
    }

    private func settle(_ current: inout State, since opening: (isBlocked: Bool, isCutOff: Bool), emitting events: [InputEvent], updatingGestures: Bool) {
        let recovery: (enables: Bool, events: [InputEvent]) = current.tap == nil ? (false, []) : current.machine.takeRecovery(at: client.uptime())
        let enabled: Bool? = current.machine.isCutOff && !opening.isCutOff ? false : recovery.enables ? true : nil
        let (tap, coordinator, projection, isBlocked) = (enabled == nil ? nil : current.tap, current.coordinator, current.machine.context.desktop.projection, current.isBlocked)
        let gestures = updatingGestures || isBlocked != opening.isBlocked ? coordinator?.update(projection, isBlocked: isBlocked, at: client.uptime()) : nil
        let packets = current.machine.replay.takeReady()
        let missing = exchange(&current.machine.replay.missingCopies, with: 0)
        let withdrawn = withdrawRaises(&current)
        let (retired, replay, deliver) = (reschedule(&current), replaying(packets, missing: missing), broadcast.enqueue(events + recovery.events))
        current.outputs.append {
            tap?.client.setEnabled(enabled == true)
            gestures?()
            withdrawn.forEach { task in task.cancel() }
            replay?()
            retired?.cancel()
            deliver?()
        }
    }

    private func withdrawRaises(_ current: inout State) -> [Task<Void, Never>] {
        let withdrawn = current.raising.keys.filter { id in !current.machine.replay.isRaising(id) }.compactMap { id in current.raising.removeValue(forKey: id) }
        exchange(&current.machine.replay.raises, with: []).filter { request in current.machine.replay.isRaising(request.id) }.forEach { request in current.raising[request.id] = confirm(request) }
        return withdrawn
    }

    private func replaying(_ packets: [TapReplay.Packet], missing: Int) -> (@Sendable () -> Void)? {
        let replay: @Sendable () -> Void = { [weak self, logger] in
            let refused: Int = packets.count { packet in packet.origin?.client.replay(packet.data) != true }
            self?.state.withLock { current in packets.forEach { packet in current.machine.replay.completed(packet.sequence) } }
            let lost: Int = missing + refused
            let level: OSLogType = lost == 0 ? .debug : .error
            logger.log(level: level, "Replayed \(packets.count - refused) saved events and lost \(lost)")
        }
        return packets.isEmpty && missing == 0 ? nil : replay
    }

    private func reschedule(_ current: inout State) -> Task<Void, Never>? {
        let deadline = current.tap == nil ? nil : current.machine.deadline
        let isCurrent = current.timer?.deadline == deadline && (deadline == nil || current.timer?.source == current.machine.id)
        let next = (isCurrent ? nil : deadline).map { deadline in
            let (source, due) = (current.machine.id, clock.now.advanced(by: max(.zero, deadline - client.uptime())))
            let readsFlags = current.machine.context.secureInputActive
            return (
                source, deadline,
                Task { [weak self, clock, client] in
                    do {
                        try await clock.sleep(until: due)
                        self?.wake(source: source, deadline: deadline, flags: readsFlags ? client.heldFlags() : [])
                    } catch {}
                }
            )
        }
        return isCurrent ? nil : exchange(&current.timer, with: next)?.task
    }
}
