internal import CasePaths
internal import CoreGraphics
internal import Foundation
internal import KeyLayout
internal import Tagged
internal import WindowLayout

// --- [TYPES] ---------------------------------------------------------------------------

enum InputTriggerPhase: Hashable, Sendable { case began, changed, ended, cancelled }

// --- [MODELS] --------------------------------------------------------------------------

struct ModifierTriggerEvent: Hashable, Sendable {
    let modifier: Modifier
    let phase: InputTriggerPhase
    var isDoubleTap = false
    var cursorLocation = CGPoint.zero
    var activeModifiers: Set<Modifier> = []
}

struct MouseTriggerEvent: Hashable, Sendable {
    let buttonNumber: Int64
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

    let deviceID: UInt64
    let kind: Kind
    let phase: InputTriggerPhase
    var velocity = 0.0
    var centroid = CGPoint.zero
    var timestamp = Duration.zero
    var pinchSteps = 0
}

struct ZonePreview: Hashable, Sendable {
    let layoutID: UUID
    let zoneIndices: [Int]
    let frame: CGRect
}

struct DragHoverEvent: Hashable, Sendable {
    let windowID: WindowSnapshot.ID?
    let cursor: CGPoint
    let phase: InputTriggerPhase
    var velocity = CGVector.zero
    var modifiers: Set<Modifier> = []
    var dragKind = DragKind.move
    var deltaFromOrigin = CGVector.zero
    var isModifierDrag = false
    var multiZoneSpanningRequested = false
    var snapPreview: EdgeSnapState?
    var zonePreview: ZonePreview?
    var dropZone: DropZone?
}

@CasePathable enum InputEvent: Hashable, Sendable {
    case hotKey(bindingID: UUID, shortcut: SystemShortcut, kind: GlobalHotKeyEventKind)
    case modifierTrigger(ModifierTriggerEvent)
    case mouseTrigger(MouseTriggerEvent)
    case keyChord(SystemShortcut)
    case trackpadGesture(TrackpadGestureEvent)
    case dragHover(DragHoverEvent)
    case pointerMoved(location: CGPoint, timestamp: Duration)
}
