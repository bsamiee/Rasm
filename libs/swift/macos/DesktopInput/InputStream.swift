public import AsyncAlgorithms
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

    public init(
        deviceID: UInt64,
        kind: Kind,
        phase: InputTriggerPhase,
        velocity: Double = 0,
        centroid: CGPoint = .zero,
    ) {
        self.deviceID = deviceID
        self.kind = kind
        self.phase = phase
        self.velocity = velocity
        self.centroid = centroid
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
    public let snapPreview: EdgeSnapState<DisplayID>?
    public let zonePreview: ZonePreview?
    public let dropZone: DropZone?

    public init(
        windowID: CGWindowID?,
        cursor: CGPoint,
        phase: InputTriggerPhase,
        velocity: CGVector = .zero,
        snapPreview: EdgeSnapState<DisplayID>? = nil,
        zonePreview: ZonePreview? = nil,
        dropZone: DropZone? = nil,
    ) {
        self.windowID = windowID
        self.cursor = cursor
        self.velocity = velocity
        self.phase = phase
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

public enum InputEventStream: Sendable {
    public static func merge<S1: AsyncSequence, S2: AsyncSequence>(
        _ first: S1,
        _ second: S2,
    ) -> AsyncMerge2Sequence<S1, S2> where S1.Element == InputEvent, S2.Element == InputEvent {
        AsyncAlgorithms.merge(first, second)
    }

    public static func merge<S1: AsyncSequence, S2: AsyncSequence, S3: AsyncSequence>(
        _ first: S1,
        _ second: S2,
        _ third: S3,
    ) -> AsyncMerge3Sequence<S1, S2, S3> where S1.Element == InputEvent, S2.Element == InputEvent, S3.Element == InputEvent {
        AsyncAlgorithms.merge(first, second, third)
    }

    public static func mergeAll(_ streams: [AsyncStream<InputEvent>]) -> AsyncStream<InputEvent> {
        AsyncStream { continuation in
            let task = Task {
                await withDiscardingTaskGroup { group in
                    for stream in streams {
                        group.addTask {
                            for await event in stream {
                                continuation.yield(event)
                            }
                        }
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }

    public static func debounced<S: AsyncSequence & Sendable, ClockType: Clock & Sendable>(
        _ stream: S,
        for interval: Duration,
        clock: ClockType = ContinuousClock(),
    ) -> AsyncDebounceSequence<S, ClockType> where S.Element == InputEvent, ClockType.Duration == Duration {
        stream.debounce(for: interval, clock: clock)
    }
}

package final class InputEventBroadcaster: Sendable {
    private struct State: Sendable {
        var nextToken: UInt = 1
        var subscribers: [UInt: @Sendable (InputEvent) -> Void] = [:]
    }

    private let state = Mutex(State())

    package init() {}

    package func events() -> AsyncStream<InputEvent> {
        AsyncStream { continuation in
            let token = state.withLock { current -> UInt in
                let assigned = current.nextToken
                current.nextToken &+= 1
                current.subscribers[assigned] = { event in
                    continuation.yield(event)
                }
                return assigned
            }
            continuation.onTermination = { @Sendable [weak self] _ in
                _ = self?.state.withLock { current in current.subscribers.removeValue(forKey: token) }
            }
        }
    }

    package func yield(_ event: InputEvent) {
        let listeners = state.withLock { current in Array(current.subscribers.values) }
        for listener in listeners {
            listener(event)
        }
    }

    package func yield(_ events: [InputEvent]) {
        guard !events.isEmpty else { return }
        let listeners = state.withLock { current in Array(current.subscribers.values) }
        for event in events {
            for listener in listeners {
                listener(event)
            }
        }
    }
}
