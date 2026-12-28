internal import CasePaths
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Keyboard
internal import OrderedCollections
internal import Pointer
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum SwitcherEvent: Hashable, Sendable {
    enum Origin: Hashable, Sendable {
        case panel(UInt64)
        case keys(SwitcherHold)
    }

    enum Action: Hashable, Sendable {
        case query(String)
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

    case began(SwitcherHold, slot: Int, SwitcherNavigation)
    case acted(Action, from: Origin)

    var choosesCandidate: Bool {
        switch self {
        case .acted(.commit, _), .acted(.activate, _): true
        case .began, .acted: false
        }
    }
}

struct SwitcherHold: Hashable, Sendable {
    let bindingID: UUID
    let shortcut: SystemShortcut
    let beganAt: Duration

    var modifiers: Set<Modifier> {
        let primary = shortcut.modifiers.subtracting([.shift])
        return primary.isEmpty ? shortcut.modifiers : primary
    }
}

struct ModifierTriggerEvent: Hashable, Sendable {
    let modifier: Modifier
    let phase: GesturePhase
    var isDoubleTap = false
    var cursorLocation = CGPoint.zero
    var activeModifiers: Set<Modifier> = []
}

struct MouseTriggerEvent: Hashable, Sendable {
    let phase: GesturePhase
    let location: CGPoint
    var delta = CGVector.zero
    var modifiers: Set<Modifier> = []
}

struct TrackpadGestureEvent: Hashable, Sendable {
    @CasePathable enum Kind: Hashable, Sendable {
        case swipe(direction: Direction, fingerCount: Int)
        case pinch(scale: Double, fingerCount: Int)
        case rotation(radians: Double, fingerCount: Int)
    }

    struct Session: Hashable, Sendable {
        let id: UUID
        let senderID: UInt64?
        let startedAt: Duration
    }

    let deviceID: UInt64
    let kind: Kind
    let phase: GesturePhase
    var velocity = 0.0
    var centroid = CGPoint.zero
    var timestamp = Duration.zero
    var pinchSteps = 0
    var session: Session?
}

struct ZonePreview: Hashable, Sendable {
    let layoutID: UUID
    let zoneIndices: [Int]
    let frame: CGRect
}

struct DragGrip: Hashable, Sendable {
    let window: WindowRecord
    let origin: CGPoint
    var kind = DragKind.move
    var isModifierDrag = false
    var creationRank: Int?

    var windowID: WindowSnapshot.ID { WindowSnapshot.ID(rawValue: window.id) }

    func matches(_ snapshot: WindowSnapshot) -> Bool { snapshot.matches(window) && (creationRank ?? snapshot.creationRank) == snapshot.creationRank }

    func travel(to cursor: CGPoint) -> CGVector { CGVector(dx: cursor.x - origin.x, dy: cursor.y - origin.y) }
}

struct DragHoverEvent: Hashable, Sendable {
    let grip: DragGrip
    let cursor: CGPoint
    var phase: GesturePhase
    var velocity = CGVector.zero
    var nativeResize: WindowRecord?
    var multiZoneSpanningRequested = false
    var snapPreview: EdgeSnap?
    var zonePreview: ZonePreview?
    var dropTarget: DragDropTarget?

    func settled(by window: WindowRecord?) -> Self {
        let travel = grip.travel(to: cursor)
        let isFollowed =
            switch (grip.window.bounds, window) {
            case (let start, let end?) where grip.window.sameOwner(as: end) && end.bounds.isFiniteNonEmpty:
                grip.kind != .move || (end.bounds.minX - start.minX) * travel.dx + (end.bounds.minY - start.minY) * travel.dy > 0
            default: false
            }
        var event = self
        event.phase = isFollowed ? phase : .cancelled
        event.nativeResize = isFollowed && grip.kind != .move ? window : nil
        return event
    }
}

struct DragConfirmation: Sendable {
    private enum Stage: Sendable {
        case confirmed
        case waiting(began: DragHoverEvent, askedAt: ContinuousClock.Instant?)
    }

    private var stage = Stage.confirmed

    mutating func admit(_ hover: DragHoverEvent, at now: ContinuousClock.Instant, askingEvery interval: Duration, for window: () -> WindowRecord?) -> [DragHoverEvent] {
        switch (hover.phase, stage) {
        case (.began, _) where hover.grip.kind == .move:
            stage = .waiting(began: hover, askedAt: nil)
            return []
        case (.began, _):
            stage = .confirmed
            return [hover]
        case (_, .waiting(let began, _)) where began.grip != hover.grip: return []
        case (.changed, .waiting(_, let askedAt?)) where askedAt.advanced(by: interval) > now: return []
        case (.changed, .waiting(let began, _)), (.ended, .waiting(let began, _)):
            let settled = hover.settled(by: window())
            let isFollowed = settled.phase == hover.phase
            stage = isFollowed || hover.phase == .ended ? .confirmed : .waiting(began: began, askedAt: now)
            return isFollowed ? [began, settled] : []
        case (_, .waiting):
            stage = .confirmed
            return []
        case (.ended, .confirmed): return [hover.settled(by: window())]
        case (_, .confirmed): return [hover]
        }
    }
}

@CasePathable enum InputEvent: Hashable, Sendable {
    case hotKeyAvailabilityChanged
    case eventTapCutOff(until: Duration)
    case eventTapRestored
    case hotKey(bindingID: UUID, shortcut: SystemShortcut, phase: GlobalHotKey.Phase)
    case switcher(SwitcherEvent)
    case modifierTrigger(ModifierTriggerEvent)
    case mouseTrigger(MouseTriggerEvent)
    case radialCycleAdvance
    case keyChord(SystemShortcut)
    case trackpadGesture(TrackpadGestureEvent)
    case dragHover(DragHoverEvent)
    case pointerMoved(location: CGPoint, timestamp: Duration)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SystemWindowCommand {
    static func switcherShortcuts(on layout: KeyboardLayout?) -> OrderedDictionary<SystemShortcut, Self> {
        let layouts = [layout].compactMap(\.self)
        return OrderedDictionary(
            allCases.compactMap { command in
                let binding = command.switcherShortcut
                return (try? KeyChord(Key(binding.key), binding.modifiers).shortcut(on: layouts)).map { ($0, command) }
            }, uniquingKeysWith: { first, _ in first })
    }

    var switcherShortcut: (key: Character, modifiers: Set<Modifier>) {
        switch self {
        case .close: ("w", [.command])
        case .minimize: ("m", [.command])
        case .minimizeOthers: ("m", [.command, .option])
        case .fullscreen: ("f", [.command])
        case .hide: ("h", [.command])
        case .quit: ("q", [.command])
        }
    }
}
