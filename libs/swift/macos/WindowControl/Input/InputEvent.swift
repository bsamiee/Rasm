public import CasePaths
public import CoreGraphics
public import Foundation
public import KeyLayout
internal import Synchronization
public import WindowLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum InputTriggerPhase: String, Hashable, Codable, Sendable {
    case began
    case changed
    case ended
    case cancelled
}

// --- [MODELS] --------------------------------------------------------------------------

public struct ModifierTriggerEvent: Equatable, Hashable, Sendable {
    public let modifier: Modifier
    public let phase: InputTriggerPhase
    public let isDoubleTap: Bool
    public let cursorLocation: CGPoint
    public let activeModifiers: Set<Modifier>

    public init(
        modifier: Modifier,
        phase: InputTriggerPhase,
        isDoubleTap: Bool = false,
        cursorLocation: CGPoint = .zero,
        activeModifiers: Set<Modifier> = [],
    ) {
        self.modifier = modifier
        self.phase = phase
        self.isDoubleTap = isDoubleTap
        self.cursorLocation = cursorLocation
        self.activeModifiers = activeModifiers
    }
}

public struct MouseTriggerEvent: Equatable, Hashable, Sendable {
    public let buttonNumber: Int64
    public let phase: InputTriggerPhase
    public let location: CGPoint
    public let delta: CGVector
    public let modifiers: Set<Modifier>

    public init(
        buttonNumber: Int64,
        phase: InputTriggerPhase,
        location: CGPoint,
        delta: CGVector = .zero,
        modifiers: Set<Modifier> = [],
    ) {
        self.buttonNumber = buttonNumber
        self.phase = phase
        self.location = location
        self.delta = delta
        self.modifiers = modifiers
    }
}

public struct TrackpadGestureEvent: Equatable, Hashable, Sendable {
    @CasePathable
    public enum Kind: Equatable, Hashable, Sendable {
        case swipe(direction: DisplayDirection, fingerCount: Int)
        case pinch(scale: Double, fingerCount: Int)
        case rotation(radians: Double, fingerCount: Int)
    }

    public let deviceID: UInt64
    public let kind: Kind
    public let phase: InputTriggerPhase
    public let velocity: Double
    public let centroid: CGPoint
    public let timestamp: Duration
    public let pinchSteps: Int

    public init(
        deviceID: UInt64,
        kind: Kind,
        phase: InputTriggerPhase,
        velocity: Double = 0,
        centroid: CGPoint = .zero,
        timestamp: Duration = .zero,
        pinchSteps: Int = 0,
    ) {
        self.deviceID = deviceID
        self.kind = kind
        self.phase = phase
        self.velocity = velocity
        self.centroid = centroid
        self.timestamp = timestamp
        self.pinchSteps = pinchSteps
    }
}

public struct ZonePreview: Equatable, Hashable, Sendable {
    public let layoutID: UUID
    public let zoneIndices: [Int]
    public let frame: CGRect

    public init(layoutID: UUID, zoneIndices: [Int], frame: CGRect) {
        self.layoutID = layoutID
        self.zoneIndices = zoneIndices
        self.frame = frame
    }
}

public struct DragHoverEvent: Equatable, Hashable, Sendable {
    public let windowID: CGWindowID?
    public let cursor: CGPoint
    public let velocity: CGVector
    public let phase: InputTriggerPhase
    public let modifiers: Set<Modifier>
    public let dragKind: DragKind
    public let deltaFromOrigin: CGVector
    public let isModifierDrag: Bool
    public let multiZoneSpanningRequested: Bool
    public let snapPreview: EdgeSnapState<UInt32>?
    public let zonePreview: ZonePreview?
    public let dropZone: DropZone?

    public init(
        windowID: CGWindowID?,
        cursor: CGPoint,
        phase: InputTriggerPhase,
        velocity: CGVector = .zero,
        modifiers: Set<Modifier> = [],
        dragKind: DragKind = .move,
        deltaFromOrigin: CGVector = .zero,
        isModifierDrag: Bool = false,
        multiZoneSpanningRequested: Bool = false,
        snapPreview: EdgeSnapState<UInt32>? = nil,
        zonePreview: ZonePreview? = nil,
        dropZone: DropZone? = nil,
    ) {
        self.windowID = windowID
        self.cursor = cursor
        self.velocity = velocity
        self.phase = phase
        self.modifiers = modifiers
        self.dragKind = dragKind
        self.deltaFromOrigin = deltaFromOrigin
        self.isModifierDrag = isModifierDrag
        self.multiZoneSpanningRequested = multiZoneSpanningRequested
        self.snapPreview = snapPreview
        self.zonePreview = zonePreview
        self.dropZone = dropZone
    }
}

@CasePathable
public enum InputEvent: Equatable, Hashable, Sendable {
    case hotKey(bindingID: String, event: GlobalHotKeyEvent)
    case modifierTrigger(ModifierTriggerEvent)
    case mouseTrigger(MouseTriggerEvent)
    case keyChord(SystemShortcut)
    case trackpadGesture(TrackpadGestureEvent)
    case dragHover(DragHoverEvent)
    case pointerMoved(location: CGPoint, timestamp: Duration)
    case secureInputChanged(enabled: Bool)
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class LatestSampleMailbox<Sample: Sendable>: Sendable {
    private let slot = Mutex<Sample?>(nil)

    public init() {}

    public func post(_ sample: Sample) {
        slot.withLock { current in
            current = sample
        }
    }

    public func take() -> Sample? {
        slot.withLock { current in current.take() }
    }

    public func peek() -> Sample? {
        slot.withLock { current in current }
    }
}
