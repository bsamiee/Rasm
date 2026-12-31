internal import CasePaths
internal import Clocks
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Keyboard
internal import MemberwiseInit
internal import OrderedCollections
internal import Pointer
internal import Tagged
internal import Trackpad
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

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
        default: nil
        }
    }

    func targeted(at focus: WindowSnapshot?) -> InputEvent? { press?.link.requiresWindow == true ? focus.flatMap { window in window.hasIdentity ? .targeted(window, self) : nil } : self }

    func keyPress(in bindings: BindingStore<SystemShortcut>, windows: [WindowSnapshot.ID: WindowSnapshot]) -> (link: BindingLink<SystemShortcut>, target: WindowSnapshot?)? {
        let (event, target): (InputEvent, WindowSnapshot?) =
            switch self {
            case .targeted(let target, let event): (event, target)
            default: (self, nil)
            }
        return event.press.flatMap { link, chord in
            let winner = chord.map(bindings.link(matching:)) ?? bindings.link(for: link.trigger)
            let live = target.flatMap { target in windows[target.id].flatMap { window in window.matches(target) ? window : nil } }
            return winner == link && link.requiresWindow == (target != nil) && (live != nil) == (target != nil) ? (link, live) : nil
        }
    }
}

// --- [SWITCHER]

struct SwitcherHold: Hashable, Sendable {
    let shortcut: SystemShortcut
    let link: BindingLink<SystemShortcut>
    let beganAt: Duration

    var modifiers: Set<Modifier> {
        let held = link.trigger.modifiers
        let primary = held.subtracting([.shift])
        return primary.isEmpty ? held : primary
    }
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
    let inventory: UInt64
}

@MemberwiseInit struct TrackpadGestureEvent: Hashable, Sendable {
    @CasePathable enum Kind: Hashable, Sendable {
        case swipe(direction: Direction, fingerCount: Int)
        case pinch(scale: Double, fingerCount: Int)
        case rotation(radians: Double, fingerCount: Int)

        init?(_ event: TouchRecognizer.Event) {
            let fingers = event.fingerCount
            let kind: Self? =
                switch (event.gesture, event.axis) {
                case (.swipe, .horizontal): .swipe(direction: event.translation.dx >= 0 ? .right : .left, fingerCount: fingers)
                case (.swipe, .vertical): .swipe(direction: event.translation.dy >= 0 ? .up : .down, fingerCount: fingers)
                case (.pinch, _): .pinch(scale: event.scale, fingerCount: fingers)
                case (.rotation, _): event.rotation.map { radians in .rotation(radians: radians, fingerCount: fingers) }
                }
            switch kind {
            case let kind?: self = kind
            case nil: return nil
            }
        }

        var binding: GestureBinding? {
            switch self {
            case .swipe(let direction, let fingers): .swipe(direction: direction, fingerCount: fingers)
            case .pinch(let scale, let fingers) where scale < 1: .pinchIn(fingerCount: fingers)
            case .pinch(let scale, let fingers) where scale > 1: .pinchOut(fingerCount: fingers)
            case .rotation(let angle, let fingers) where angle < 0: .rotateClockwise(fingerCount: fingers)
            case .rotation(let angle, let fingers) where angle > 0: .rotateCounterclockwise(fingerCount: fingers)
            case .pinch, .rotation: nil
            }
        }

        func pinchRing(using policy: MultitouchPolicy) -> Int {
            switch self {
            case .pinch(let scale, _) where scale.isFinite && policy.recognition.pinchThreshold > 0:
                let limit = policy.maximumPinchRing
                let quotient = (scale - 1) / policy.recognition.pinchThreshold
                return Int(exactly: quotient.rounded(.towardZero)).map { ring in min(limit, max(-limit, ring)) } ?? (quotient.sign == .minus ? -limit : limit)
            case .swipe, .pinch, .rotation: return 0
            }
        }
    }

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
        var radialInvocation: UUID?
        var focused: WindowSnapshot?
        var windows: [WindowSnapshot.ID: WindowSnapshot] = [:]
        var displays: [Display] = []
        var surfaces: [Display.ID: ZoneSurfaceKey] = [:]

        var admits: Bool { enabled && acceptsStart }

        func window(at location: CGPoint) -> WindowSnapshot? {
            windows.values.lazy.filter { window in window.frame.contains(location) }.min { lhs, rhs in (lhs.stackingOrder, lhs.id) < (rhs.stackingOrder, rhs.id) }.flatMap { first in
                first.hasIdentity && first.isVisible && first.nativeMembershipConfirmed && !first.isFullscreen ? first : nil
            }
        }

        func origin(at location: CGPoint, modifiers: Set<Modifier>, region: GestureActivationRegion) -> Origin? {
            let target: WindowSnapshot?? =
                switch region.height {
                case let height?: window(at: location).flatMap { window in (0...height).contains(location.y - window.frame.minY) ? .some(window) : nil }
                case nil: .some(focused)
                }
            return (admits && location.x.isFinite && location.y.isFinite ? target : nil).map { target in
                let display = target.map { window in displays[id: window.displayID] } ?? displays.display(at: location)
                return Origin(location: location, modifiers: modifiers, target: target, display: display, surface: display.flatMap { surfaces[$0.id] }, region: region)
            }
        }

        func claims(_ kind: Kind, at origin: Origin) -> Decision? {
            switch (radialInvocation, kind) {
            case _ where !admits: nil
            case (let invocation?, .swipe), (let invocation?, .pinch): .radial(invocation: invocation)
            case (_?, .rotation): nil
            case (nil, _): kind.binding.flatMap { binding in bindings[binding].map { action in Decision.binding(binding, action, origin) } }.flatMap { decision in accepts(decision) ? decision : nil }
            }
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
            case .binding(.swipe, .stripViewport, let origin) where origin.surface != nil: origin.region == .anywhere ? retainsSurface(of: origin) : accepts(origin)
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

    let deviceID: UInt64
    let kind: Kind
    let transition: TouchRecognizer.Transition
    let session: Session
    @Init(default: CGVector.zero) let translation: CGVector
    @Init(default: CGPoint.zero) let centroid: CGPoint
    @Init(default: Duration.zero) let timestamp: Duration
    @Init(default: Duration.zero) let receivedAt: Duration
    @Init(default: nil) let velocity: TouchRecognizer.Velocity?
    @Init(default: 0) let pinchSteps: Int

    var phase: GesturePhase { transition.phase }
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

struct DragGrip: Hashable, Sendable {
    let window: WindowRecord
    let origin: CGPoint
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
    let grip: DragGrip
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
        let travel = grip.travel(to: cursor)
        let start = grip.window.bounds
        let followed = window.flatMap { window in
            let end = window.bounds
            let moves = grip.kind != .move || (end.minX - start.minX) * travel.dx + (end.minY - start.minY) * travel.dy > 0
            return grip.matches(window) && end.isFiniteNonEmpty && moves ? window : nil
        }
        var event = self
        event.phase = followed == nil ? .cancelled : phase
        event.nativeResize = grip.kind == .move ? nil : followed
        return event
    }
}

struct DragConfirmation: Sendable {
    private enum Stage: Sendable {
        case idle
        case waiting(began: DragHoverEvent, askedAt: AnyClock<Duration>.Instant?)
        case confirmed(DragGrip)
    }

    private var stage = Stage.idle

    mutating func admit(_ hover: DragHoverEvent, at now: AnyClock<Duration>.Instant, askingEvery interval: Duration, for window: () -> WindowRecord?) -> [DragHoverEvent] {
        let (next, events): (Stage, [DragHoverEvent]) =
            switch (hover.phase, stage) {
            case _ where hover.grip.isModifierDrag: (stage, [hover])
            case (.began, _): hover.grip.kind == .move ? (.waiting(began: hover, askedAt: nil), []) : (.confirmed(hover.grip), [hover])
            case (_, .waiting(let began, _)) where began.grip != hover.grip: (stage, [])
            case (_, .confirmed(let grip)) where grip != hover.grip: (stage, [])
            case (.changed, .waiting(_, let askedAt?)) where askedAt.advanced(by: interval) > now: (stage, [])
            case (.changed, .waiting(let began, _)), (.ended, .waiting(let began, _)): Self.confirm(hover.settled(by: window()), of: hover, since: began, at: now)
            case (.ended, .confirmed): (.idle, [hover.settled(by: window())])
            case (.cancelled, .confirmed): (.idle, [hover])
            case (.changed, .confirmed): (stage, [hover])
            case (.cancelled, .waiting), (_, .idle): (.idle, [])
            }
        stage = next
        return events
    }

    private static func confirm(_ settled: DragHoverEvent, of hover: DragHoverEvent, since began: DragHoverEvent, at now: AnyClock<Duration>.Instant) -> (Stage, [DragHoverEvent]) {
        switch (hover.phase, settled.phase == hover.phase) {
        case (.changed, true): (.confirmed(hover.grip), [began, settled])
        case (.changed, false): (.waiting(began: began, askedAt: now), [])
        case (_, let isFollowed): (.idle, isFollowed ? [began, settled] : [])
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension GesturePhase { var isTerminal: Bool { self == .ended || self == .cancelled } }

extension SystemWindowCommand {
    var switcherShortcut: (key: Character, modifiers: Set<Modifier>)? {
        switch self {
        case .close: ("w", [.command])
        case .minimize: ("m", [.command])
        case .unminimize: nil
        case .minimizeOthers: ("m", [.command, .option])
        case .fullscreen: ("f", [.command])
        case .hide: ("h", [.command])
        case .quit: ("q", [.command])
        }
    }

    static func switcherShortcuts(on layouts: [KeyboardLayout]) -> OrderedDictionary<SystemShortcut, Self> {
        OrderedDictionary(
            allCases.compactMap { command in command.switcherShortcut.flatMap { binding in (try? KeyChord(Key(binding.key), binding.modifiers).shortcut(on: layouts)).map { ($0, command) } } },
            uniquingKeysWith: { first, _ in first })
    }
}
