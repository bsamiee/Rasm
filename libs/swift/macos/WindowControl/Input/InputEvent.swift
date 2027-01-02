internal import CasePaths
internal import Clocks
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Dispatch
internal import Foundation
public import Keyboard
internal import MemberwiseInit
internal import OrderedCollections
internal import Pointer
internal import Synchronization
internal import Tagged
internal import Trackpad
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

final class InputBuffer<Element: Sendable>: Sendable {
    private let ring: RingBuffer<Element>
    private let interrupted = Atomic(false)
    private let signal = DispatchSource.makeUserDataAddSource(queue: .global(qos: .userInteractive))

    init(capacity: Int) { ring = RingBuffer(capacity: capacity) }

    deinit { signal.cancel() }

    func start(_ receive: @escaping @Sendable (Element?) -> Void) {
        signal.setEventHandler { [weak self] in self?.drain(receive) }
        signal.activate()
    }

    func submit(_ value: Element?) {
        switch value {
        case nil: return
        case let value? where !interrupted.load(ordering: .acquiring) && ring.write({ $0 = value }) != nil: signal.add(data: 1)
        case .some: interrupt()
        }
    }

    func interrupt() {
        interrupted.store(true, ordering: .releasing)
        signal.add(data: 1)
    }

    private func drain(_ receive: (Element?) -> Void) {
        sequence(state: ring) { [self] buffer -> Element?? in
            switch buffer.popFirst() {
            case let value?: .some(value)
            case nil where interrupted.exchange(false, ordering: .acquiringAndReleasing): .some(nil)
            case nil: nil
            }
        }.forEach(receive)
    }
}

@CasePathable enum InputEvent: Hashable, Sendable {
    case hotKeyAvailabilityChanged
    case eventTapCutOff(until: Duration)
    case eventTapRestored
    case hotKey(BindingLink<SystemShortcut>, phase: GlobalHotKey.Phase)
    case keyChord(SystemShortcut, match: BindingLink<SystemShortcut>?)
    indirect case targeted(WindowSnapshot, InputEvent)
    case switcher(SwitcherEvent)
    case radial(RadialInput)
    case trackpadGesture(TrackpadGestureEvent)
    case dragHover(DragHoverEvent)
    case pointerMoved(location: CGPoint, timestamp: Duration)

    private var press: (link: BindingLink<SystemShortcut>, chord: SystemShortcut?)? {
        switch self {
        case .hotKey(let link, .pressed): (link, nil)
        case .keyChord(let chord, let link?): (link, chord)
        case .hotKey, .keyChord, .hotKeyAvailabilityChanged, .eventTapCutOff, .eventTapRestored, .targeted, .switcher, .radial, .trackpadGesture, .dragHover, .pointerMoved: nil
        }
    }

    var repeated: Self? {
        switch self {
        case .switcher(.began(let hold, let direction)): hold.link.openedSlot.map { slot in .switcher(.acted(.cycle(slot: slot, direction), from: .keys(hold))) }
        case .switcher(.acted(.cycle, from: .keys)), .switcher(.acted(.navigate, from: .keys)): self
        case .radial(let input) where input.action == .step(.forward) || input.action == .step(.reverse): self
        case .switcher, .radial, .hotKeyAvailabilityChanged, .eventTapCutOff, .eventTapRestored, .hotKey, .keyChord, .targeted, .trackpadGesture, .dragHover, .pointerMoved: nil
        }
    }

    func targeted(at focus: WindowSnapshot?) -> InputEvent? { press?.link.requiresWindow == true ? focus.flatMap { window in window.hasIdentity ? .targeted(window, self) : nil } : self }

    func keyPress(in bindings: BindingStore<SystemShortcut>, windows: [WindowSnapshot.ID: WindowSnapshot]) -> (link: BindingLink<SystemShortcut>, target: WindowSnapshot?)? {
        let addressed = self[case: \.targeted]
        let live = addressed.flatMap { target, _ in windows[target.id].flatMap { window in window.matches(target) ? window : nil } }
        return (addressed?.1 ?? self).press.flatMap { link, chord in
            let winner = chord.map(bindings.link(matching:)) ?? bindings.link(for: link.trigger)
            return winner == link && link.requiresWindow == (addressed != nil) && (live != nil) == (addressed != nil) ? (link, live) : nil
        }
    }
}

// --- [SWITCHER]

struct SwitcherHold: Hashable, Sendable {
    let shortcut: SystemShortcut
    let link: BindingLink<SystemShortcut>
    let beganAt: Duration
    var reversing: Set<Modifier> = [.shift]

    var modifiers: Set<Modifier> {
        let held = link.trigger.modifiers
        let primary = held.subtracting(reversing)
        return primary.isEmpty ? held : primary
    }

    func direction(of pressed: Set<Modifier>) -> SwitcherNavigation { pressed.isSuperset(of: reversing) && !modifiers.isSuperset(of: reversing) ? .previous : .next }
}

enum SwitcherEvent: Hashable, Sendable {
    enum Origin: Hashable, Sendable {
        case panel(UInt64)
        case keys(SwitcherHold)
    }

    enum Action: Hashable, Sendable {
        case query(String, ordinal: UInt64)
        case columns(Int)
        case profile(Int)
        case search
        case navigate(SwitcherNavigation)
        case cycle(slot: Int, SwitcherNavigation)
        case commit
        case activate(SwitcherCandidate.Target)
        case perform(SystemWindowCommand, on: SwitcherCandidate.Target? = nil)
        case cancel

        static let keys: [Key.Special: Self] = [
            .left: .navigate(.left), .right: .navigate(.right), .up: .navigate(.up), .down: .navigate(.down), .home: .navigate(.first), .end: .navigate(.last), .escape: .cancel, .return: .commit,
            .enter: .commit
        ]
    }

    case began(SwitcherHold, SwitcherNavigation)
    case acted(Action, from: Origin)

    var choosesCandidate: Bool {
        switch self {
        case .acted(.commit, _), .acted(.activate, _): true
        case .began, .acted: false
        }
    }
}

// --- [RADIAL_MENU]

struct RadialInput: Hashable, Sendable {
    enum Action: Hashable, Sendable {
        case open(target: WindowSnapshot?, isDoubleTap: Bool = false)
        case move(by: CGVector? = nil)
        case release
        case click
        case advance
        case step(SortOrder)
        case activate(Int? = nil)
        case cancel

        static let latchedKeys: [Key.Special: Self] = [
            .left: .step(.reverse), .up: .step(.reverse), .right: .step(.forward), .down: .step(.forward), .return: .activate(), .enter: .activate(), .escape: .cancel
        ]
    }

    let invocation: UUID
    let action: Action
    var location: CGPoint?
    var modifiers: Set<Modifier> = []
}

// --- [TRACKPAD]

struct GestureSender: Hashable, Sendable {
    let id: UInt64
    let registrationID: UUID
    let generation: UInt64
}

@MemberwiseInit @dynamicMemberLookup struct TrackpadGestureEvent: Hashable, Sendable {
    @MemberwiseInit struct Origin: Hashable, Sendable {
        let location: CGPoint
        let modifiers: Set<Modifier>
        let target: WindowSnapshot?
        let display: Display?
        let surface: ZoneSurfaceKey?
        let region: GestureActivationRegion
        @Init(default: nil) let sequenceOrigin: UUID?

        var shiftHeld: Bool { modifiers.contains(.shift) }
    }

    enum Decision: Hashable, Sendable {
        case binding(GestureBinding, GestureBinding.Action, Origin)
        case radial(invocation: UUID)
    }

    struct Projection: Equatable, Sendable {
        var enabled = true
        var acceptsStart = true
        var bindings: [GestureBinding: GestureBinding.Action] = [:]
        var radialGestures = DesktopPolicy.standard.radialGestures
        var radialInvocation: UUID?
        var focused: WindowSnapshot?
        var windows: [WindowSnapshot.ID: WindowSnapshot] = [:]
        var displays: [Display] = []
        var surfaces: [Display.ID: ZoneSurfaceKey] = [:]

        var admits: Bool { enabled && acceptsStart }

        func claims(_ motion: DockSwipe.Motion) -> Bool { enabled && (radialInvocation != nil || bindings.keys.contains { binding in binding.dockMotion == motion }) }

        func window(at location: CGPoint) -> WindowSnapshot? {
            windows.values.lazy.filter { window in window.frame.contains(location) }.min { lhs, rhs in (lhs.stackingOrder, lhs.id) < (rhs.stackingOrder, rhs.id) }.flatMap { first in
                first.isPointerTarget ? first : nil
            }
        }

        func origin(at location: CGPoint, modifiers: Set<Modifier>, region: GestureActivationRegion) -> Origin? {
            let target = region == .anywhere ? focused : window(at: location)
            let display = target.flatMap { window in displays[id: window.displayID] } ?? displays.display(at: location)
            let accepts = region == .anywhere || target.map { region.contains(location, in: $0.frame) } == true
            return admits && location.isFinite && accepts
                ? Origin(location: location, modifiers: modifiers, target: target, display: display, surface: display.flatMap { surfaces[$0.id] }, region: region) : nil
        }

        func decision(for event: TouchRecognizer.Event, at origin: Origin) -> Decision? {
            let claimed: Decision? =
                switch radialInvocation {
                case let invocation?: radialGestures.contains(event.gesture) ? .radial(invocation: invocation) : nil
                case nil: GestureBinding(event).flatMap { binding in bindings[binding].map { action in .binding(binding, action, origin) } }
                }
            return claimed.flatMap { decision in admits && accepts(decision) ? decision : nil }
        }

        func accepts(_ origin: Origin) -> Bool {
            let retained = origin.target.flatMap { target in
                windows[target.id].flatMap { current in current.matches(target) && (current.displayID, current.spaceID) == (target.displayID, target.spaceID) ? target : nil }
            }
            return retainsSurface(of: origin) && retained.map { target in origin.region == .anywhere || window(at: origin.location)?.matches(target) == true } == true
        }

        func accepts(_ decision: Decision) -> Bool {
            switch decision {
            case _ where !enabled: false
            case .radial(let invocation): radialInvocation == invocation
            case .binding(let binding, let action, _) where radialInvocation != nil || bindings[binding] != action: false
            case .binding(let binding, .stripViewport, let origin) where binding.edge != nil && origin.surface != nil: origin.region == .anywhere ? retainsSurface(of: origin) : accepts(origin)
            case .binding(_, .execute(let command), let origin), .binding(_, .stripViewport(let command?), let origin):
                origin.region == .anywhere && !command.requiresTargetWindow(shiftHeld: origin.shiftHeld) || accepts(origin)
            case .binding(_, .stripViewport(nil), _): false
            }
        }

        private func retainsSurface(of origin: Origin) -> Bool {
            origin.display.map { display in displays[id: display.id] == display && surfaces[display.id] == origin.surface && !display.isRetired } ?? true
        }
    }

    @MemberwiseInit struct Session: Hashable, Sendable {
        let id: UUID
        let registrationID: UUID
        @Init(default: nil) let sender: GestureSender?
        @Init(default: 0) let inputRevision: UInt64
        @Init(default: 0) let recognitionRevision: UInt64
        @Init(default: Duration.zero) let onset: Duration
        @Init(default: Duration.zero) let threshold: Duration
        let decision: Decision

        func matches(_ other: Self) -> Bool { (registrationID, id) == (other.registrationID, other.id) }
    }

    let recognized: TouchRecognizer.Event
    let session: Session
    @Init(default: Duration.zero) let receivedAt: Duration
    @Init(default: 0) let pinchSteps: Int

    var phase: GesturePhase { recognized.phase }

    func continues(as next: Self) -> Bool {
        session.matches(next.session)
            && (recognized.deviceID, session.inputRevision, session.recognitionRevision) == (next.recognized.deviceID, next.session.inputRevision, next.session.recognitionRevision)
    }

    var dockMotion: DockSwipe.Motion? { GestureBinding(recognized)?.dockMotion }

    subscript<Value>(dynamicMember field: KeyPath<TouchRecognizer.Event, Value>) -> Value { recognized[keyPath: field] }
}

// --- [DRAGGING]

struct ZonePreview: Hashable, Sendable {
    struct Selection: Hashable, Sendable {
        let display: Display
        let surface: ZoneSurfaceKey
        let zones: ZoneLayout.Resolved
        let indices: [Int]
    }

    let selections: [Selection]
    let frame: CGRect
}

struct DragSource: Hashable, Sendable {
    let window: WindowRecord
    let origin: CGPoint
    var button = MouseButton.left
    var beganAt: Duration?
    var kind = DragKind.move
    var isModifierDrag = false
    var creationRank: Int?
    var target: WindowSnapshot?

    var windowID: WindowSnapshot.ID { WindowSnapshot.ID(rawValue: window.id) }

    func matches(_ snapshot: WindowSnapshot) -> Bool { snapshot.matches(window) && retains { target in snapshot.matches(target) } }
    func matches(_ record: WindowRecord) -> Bool { window.sameOwner(as: record) && retains { target in target.matches(record) } }

    func travel(to cursor: CGPoint) -> CGVector { CGVector(dx: cursor.x - origin.x, dy: cursor.y - origin.y) }

    private func retains(_ matches: (WindowSnapshot) -> Bool) -> Bool { target.map { target in creationRank == target.creationRank && matches(target) } ?? (beganAt == nil && creationRank == nil) }
}

struct DragHoverEvent: Hashable, Sendable {
    let source: DragSource
    let cursor: CGPoint
    var phase: GesturePhase
    var velocity = CGVector.zero
    var nativeResize: WindowRecord?
    var multiZoneSpanningRequested = false
    var snapPreview: EdgeSnap.Candidate?
    var snapDisplay: Display?
    var zonePreview: ZonePreview?
    var dropTarget: DragDropTarget?

    var withoutTargets: Self {
        var event = self
        (event.snapPreview, event.snapDisplay, event.zonePreview, event.dropTarget) = (nil, nil, nil, nil)
        return event
    }

    func settled(by window: WindowRecord?) -> Self {
        let travel = source.travel(to: cursor)
        let start = source.window.bounds
        let followed = window.flatMap { window in
            let end = window.bounds
            let moves = source.kind != .move || (end.minX - start.minX) * travel.dx + (end.minY - start.minY) * travel.dy > 0
            return source.matches(window) && end.isFiniteNonEmpty && moves ? window : nil
        }
        var event = self
        event.phase = followed == nil ? .cancelled : phase
        event.nativeResize = source.kind == .move ? nil : followed
        return event
    }
}

enum DragConfirmation: Sendable {
    case idle
    case waiting(began: DragHoverEvent, askedAt: AnyClock<Duration>.Instant?)
    case confirmed(DragSource)

    init() { self = .idle }

    mutating func accept(_ hover: DragHoverEvent, at now: AnyClock<Duration>.Instant, askingEvery interval: Duration, for window: () -> WindowRecord?) -> [DragHoverEvent] {
        func confirm(_ began: DragHoverEvent) -> (Self, [DragHoverEvent]) {
            let settled = hover.settled(by: window())
            let followed = settled.phase == hover.phase
            let next: Self = followed ? .confirmed(hover.source) : .waiting(began: began, askedAt: now)
            return (hover.phase.isTerminal ? .idle : next, followed ? [began, settled] : [])
        }
        let (next, events): (Self, [DragHoverEvent]) =
            switch (hover.phase, self) {
            case _ where hover.source.isModifierDrag: (self, [hover])
            case (.began, _): hover.source.kind == .move ? (.waiting(began: hover, askedAt: nil), []) : (.confirmed(hover.source), [hover])
            case (_, .waiting(let began, _)) where began.source != hover.source: (self, [])
            case (_, .confirmed(let source)) where source != hover.source: (self, [])
            case (.changed, .waiting(_, let askedAt?)) where askedAt.advanced(by: interval) > now: (self, [])
            case (.changed, .waiting(let began, _)), (.ended, .waiting(let began, _)): confirm(began)
            case (.changed, .confirmed): (self, [hover])
            case (.ended, .confirmed): (.idle, [hover.settled(by: window())])
            case (.cancelled, .confirmed): (.idle, [hover])
            case (.cancelled, .waiting), (_, .idle): (.idle, [])
            }
        self = next
        return events
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MultitouchPolicy {
    func pinchStep(of event: TouchRecognizer.Event) -> Int {
        let isScaled = event.gesture == .pinch && event.scale.isFinite && recognition.pinchThreshold > 0
        let steps = isScaled ? ((event.scale - 1) / recognition.pinchThreshold).rounded(.towardZero) : 0
        let limit = max(0, maximumPinchSteps)
        let count = Int(exactly: steps) ?? (steps < 0 ? -limit : limit)
        return min(limit, max(-limit, count))
    }
}

extension WindowSnapshot { var isPointerTarget: Bool { hasIdentity && isVisible && nativeMembershipConfirmed && !isFullscreen } }

extension SwitcherConfiguration {
    func shortcuts(on layouts: [KeyboardLayout]) -> OrderedDictionary<SystemShortcut, SystemWindowCommand> {
        let available = SystemWindowCommand.allCases.compactMap { command in (try? shortcuts[command]?.shortcut(on: layouts)).map { shortcut in (shortcut, command) } }
        return OrderedDictionary(available, uniquingKeysWith: { first, _ in first })
    }
}
