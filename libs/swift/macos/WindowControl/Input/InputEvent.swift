internal import CasePaths
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Keyboard
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum InputTriggerPhase: Hashable, Sendable {
    case began
    case changed
    case ended
    case cancelled
}

enum SwitcherKeyEvent: Hashable, Sendable {
    case begin(hold: SwitcherHold, binding: BindingLink<SystemShortcut>, direction: SwitcherNavigation)
    case cycle(hold: SwitcherHold, binding: BindingLink<SystemShortcut>, direction: SwitcherNavigation)
    case move(hold: SwitcherHold, direction: SwitcherNavigation)
    case perform(hold: SwitcherHold, command: SystemWindowCommand)
    case commit(SwitcherHold)
    case release(SwitcherHold)
    case latch(SwitcherHold)
    case cancel(SwitcherHold)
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
    let phase: InputTriggerPhase
    var isDoubleTap = false
    var cursorLocation = CGPoint.zero
    var activeModifiers: Set<Modifier> = []
}

struct MouseTriggerEvent: Hashable, Sendable {
    let phase: InputTriggerPhase
    let location: CGPoint
    var delta = CGVector.zero
    var modifiers: Set<Modifier> = []
}

struct TrackpadGestureEvent: Hashable, Sendable {
    @CasePathable enum Kind: Hashable, Sendable {
        case swipe(direction: DisplayDirection, fingerCount: Int)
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
    let phase: InputTriggerPhase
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

struct DragHoverEvent: Hashable, Sendable {
    let windowID: WindowSnapshot.ID?
    let cursor: CGPoint
    var phase: InputTriggerPhase
    var velocity = CGVector.zero
    var modifiers: Set<Modifier> = []
    var dragKind = DragKind.move
    var travel = CGVector.zero
    var isModifierDrag = false
    var pressed: WindowRecord?
    var nativeResize: WindowRecord?
    var multiZoneSpanningRequested = false
    var snapPreview: EdgeSnap?
    var zonePreview: ZonePreview?
    var dropTarget: DragDropTarget?

    func settled(by window: WindowRecord?) -> Self {
        let isFollowed =
            switch (pressed, window) {
            case (let start?, let end?) where start.ownerPID == end.ownerPID && end.bounds.isFiniteNonEmpty:
                dragKind != .move || (end.bounds.minX - start.bounds.minX) * travel.dx + (end.bounds.minY - start.bounds.minY) * travel.dy > 0
            default: false
            }
        var event = self
        event.phase = isFollowed ? phase : .cancelled
        event.nativeResize = isFollowed && dragKind != .move ? window : nil
        return event
    }
}

@CasePathable enum InputEvent: Hashable, Sendable {
    case hotKeyAvailabilityChanged
    case eventTapCutOff(until: Duration)
    case eventTapRestored
    case hotKey(bindingID: UUID, shortcut: SystemShortcut, phase: GlobalHotKey.Phase)
    case switcherKey(SwitcherKeyEvent)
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
