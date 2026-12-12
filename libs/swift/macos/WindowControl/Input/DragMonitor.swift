public import CoreGraphics
internal import Foundation
public import KeyLayout
internal import Tagged
public import WindowLayout
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum DragKind: Hashable, Sendable {
    case move
    case resize(edges: Set<DisplayDirection>)
}

enum DragInput: Sendable {
    case tap(TapEventSample)
    case refresh
    case cancel
}

// --- [MODELS] --------------------------------------------------------------------------

public struct DragMonitorPolicy: Equatable, Sendable {
    // --- [SETTINGS]

    public static let `default` = Self()

    public var snapMode = SnapMode.edgeAndCorner
    public var snapPolicy = EdgeSnapPolicy.standard
    public var enableZoneSnap = true
    public var enableMultiZoneSpanning = false
    public var titlebarHeight: CGFloat = 50
    public var resizeEdgeTolerance: CGFloat = 6
    public var dragThreshold: CGFloat = 6
    public var moveModifiers: ModifierMask = .option
    public var resizeModifiers: ModifierMask = .command
    public var spanModifiers: ModifierMask = [.shift, .control]
    public var spanButtonNumber: Int64 = 2

    // --- [CLASSIFICATION]

    func press(_ tap: TapEventSample, in environment: DragEnvironmentSnapshot) -> DragSample? {
        let (cursor, reach) = (tap.location, max(0, resizeEdgeTolerance))
        let windows: [WindowRecord] = environment.missionControlActive ? [] : environment.windows
        let window: WindowRecord? = windows.first { candidate in candidate.bounds.contains(cursor) } ?? windows.first { candidate in candidate.bounds.insetBy(dx: -reach, dy: -reach).contains(cursor) }
        return window.flatMap { window in
            let frame = window.bounds
            let horizontal: DisplayDirection = cursor.x <= frame.midX ? .left : .right
            let vertical: DisplayDirection = cursor.y <= frame.midY ? .up : .down
            let distances: [(edge: DisplayDirection, distance: CGFloat)] = [
                (horizontal, abs(abs(cursor.x - frame.midX) - frame.width / 2)), (vertical, abs(abs(cursor.y - frame.midY) - frame.height / 2))
            ]
            let edges = Set(distances.filter { near in near.distance <= reach }.map(\.edge))
            let grip: (kind: DragKind, isModifierDrag: Bool)? =
                switch (!resizeModifiers.isDisjoint(with: tap.modifierMask), !moveModifiers.isDisjoint(with: tap.modifierMask), edges.isEmpty, cursor.y - frame.minY <= titlebarHeight) {
                case (true, _, _, _): (.resize(edges: [horizontal, vertical]), true)
                case (false, true, _, _): (.move, true)
                case (false, false, false, _): (.resize(edges: edges), false)
                case (false, false, true, true): (.move, false)
                case (false, false, true, false): nil
                }
            return grip.map { grip in
                DragSample(
                    phase: .began, cursor: cursor, timestamp: tap.timestamp, environment: environment, windowID: WindowSnapshot.ID(rawValue: window.id), dragKind: grip.kind,
                    modifierMask: tap.modifierMask, isModifierDrag: grip.isModifierDrag)
            }
        }
    }
}

struct DragEnvironmentSnapshot: Equatable, Sendable {
    enum DropPrecedence: Sendable {
        case alongside
        case preferred
    }

    var displays: [DisplayFrame] = []
    var zonesByDisplay: [DisplayFrame.ID: ZoneLayout] = [:]
    var windows: [WindowRecord] = []
    var dropZones: DropPrecedence?
    var missionControlActive = false
}

struct DragSample: Equatable, Sendable {
    var phase: InputTriggerPhase
    var cursor: CGPoint
    var timestamp: Duration
    var environment: DragEnvironmentSnapshot
    var windowID: WindowSnapshot.ID?
    var dragKind = DragKind.move
    var modifierMask: ModifierMask = []
    var multiZoneSpanningRequested = false
    var isModifierDrag = false

    var outcome: InputTriggerPhase { environment.missionControlActive ? .cancelled : phase }

    consuming func with(_ edit: (inout Self) -> Void) -> Self {
        edit(&self)
        return self
    }
}

struct DragMonitor: Sendable {
    // --- [DRAG]

    private struct Drag: Sendable {
        let origin: DragSample
        var latest: DragSample
        var targets: (snap: EdgeSnapState?, drop: DropZone?, anchor: (displayID: DisplayFrame.ID, index: Int)?)?

        mutating func advance(to sample: DragSample, policy: DragMonitorPolicy) -> (next: Self?, hovers: [DragHoverEvent]) {
            let travel = hypot(sample.cursor.x - origin.cursor.x, sample.cursor.y - origin.cursor.y)
            let steps: [DragSample] =
                switch (targets, sample.outcome) {
                case (nil, .changed) where travel >= policy.dragThreshold:
                    [origin.with { began in (began.environment, began.multiZoneSpanningRequested) = (sample.environment, sample.multiZoneSpanningRequested) }, sample]
                case (nil, .changed), (nil, .ended), (nil, .cancelled): []
                case (nil, .began), (_?, _): [sample]
                }
            let hovers = zip([latest] + steps, steps).map { previous, step in hover(step, after: previous, policy: policy) }
            latest = sample
            let next: Self? =
                switch sample.outcome {
                case .began, .changed: self
                case .ended, .cancelled: nil
                }
            return (next, hovers)
        }

        private mutating func hover(_ sample: DragSample, after previous: DragSample, policy: DragMonitorPolicy) -> DragHoverEvent {
            let cursor = sample.cursor
            let elapsed = CGFloat((sample.timestamp - previous.timestamp) / .seconds(1))
            let velocity = elapsed > 0 ? CGVector(dx: (cursor.x - previous.cursor.x) / elapsed, dy: (cursor.y - previous.cursor.y) / elapsed) : .zero
            let spanning = policy.enableMultiZoneSpanning || sample.multiZoneSpanningRequested || !policy.spanModifiers.isDisjoint(with: sample.modifierMask)
            let desktop: DragEnvironmentSnapshot =
                switch (sample.outcome, origin.dragKind) {
                case (.began, .move), (.changed, .move), (.ended, .move): sample.environment
                case (.cancelled, _), (_, .resize): DragEnvironmentSnapshot()
                }
            let drop: DropZone? = desktop.dropZones.flatMap { _ in
                desktop.windows.first { window in window.id != origin.windowID?.rawValue && window.bounds.contains(cursor) }.map { window in DropZone(at: cursor, in: window.bounds) }
            }
            let display: DisplayFrame? =
                switch (desktop.dropZones, drop) {
                case (.preferred, _?): nil
                case (.preferred, nil), (.alongside, _), (nil, _): desktop.displays.first { display in display.bounds.contains(cursor) }
                }
            let zones = policy.enableZoneSnap ? desktop.zonesByDisplay : [:]
            let surface = { (id: DisplayFrame.ID) -> (layout: ZoneLayout, bounds: CGRect)? in
                zones[id].flatMap { layout in desktop.displays.first { display in display.id == id }.map { display in (layout: layout, bounds: display.usableBounds) } }
            }
            let hovered: (displayID: DisplayFrame.ID, index: Int)? = display.flatMap { display in
                zones[display.id]?.selectZone(at: cursor, in: display.usableBounds).map { index in (displayID: display.id, index: index) }
            }
            let anchor = targets?.anchor ?? hovered
            let zone: ZonePreview? = hovered.flatMap { hovered in
                surface(hovered.displayID).flatMap { layout, bounds in
                    let selections: [(layout: ZoneLayout, bounds: CGRect, indices: [Int])] =
                        switch (spanning, anchor, anchor.flatMap { start in surface(start.displayID) }) {
                        case (true, let start?, _) where start.displayID == hovered.displayID: [(layout, bounds, layout.combinedZoneRange(from: start.index, to: hovered.index, in: bounds))]
                        case (true, let start?, let other?): [(other.layout, other.bounds, [start.index]), (layout, bounds, [hovered.index])]
                        case (true, nil, _), (true, _?, nil), (false, _, _): [(layout, bounds, [hovered.index])]
                        }
                    return ZoneLayout.combinedZonesRect(across: selections).map { frame in ZonePreview(layoutID: layout.id, zoneIndices: selections.flatMap(\.indices), frame: frame) }
                }
            }
            let snap = display.flatMap { display in
                EdgeSnapState.resolve(
                    cursor: cursor, on: display, mode: policy.snapMode, velocity: velocity, otherDisplays: desktop.displays.filter { other in other.id != display.id }, previous: targets?.snap,
                    policy: policy.snapPolicy)
            }
            targets = (snap, drop, anchor)
            return DragHoverEvent(
                windowID: origin.windowID, cursor: cursor, phase: sample.outcome, velocity: velocity, modifiers: sample.modifierMask.modifiers, dragKind: origin.dragKind,
                deltaFromOrigin: CGVector(dx: cursor.x - origin.cursor.x, dy: cursor.y - origin.cursor.y), isModifierDrag: origin.isModifierDrag, multiZoneSpanningRequested: spanning,
                snapPreview: snap, zonePreview: zone, dropZone: drop)
        }
    }

    // --- [STATE]

    private var drag: Drag?
    private var spanButtonHeld = false

    var isDragging: Bool { drag?.targets != nil }
    var dropZone: DropZone? { drag?.targets?.drop }

    // --- [TRANSITIONS]

    func capturesSpanButton(_ tap: TapEventSample, policy: DragMonitorPolicy) -> Bool {
        tap.buttonNumber == policy.spanButtonNumber && (drag != nil || (spanButtonHeld && tap.kind != .otherMouseDown))
    }

    mutating func advance(_ input: DragInput, policy: DragMonitorPolicy, in environment: (CGPoint) -> DragEnvironmentSnapshot) -> (events: [DragHoverEvent], swallow: Bool) {
        let (sample, swallow): (DragSample?, Bool) =
            switch input {
            case .tap(let tap): follow(tap, policy: policy, in: environment)
            case .refresh: (drag?.latest.with { sample in (sample.phase, sample.environment) = (.changed, environment(sample.cursor)) }, false)
            case .cancel: (drag?.latest.with { sample in sample.phase = .cancelled }, false)
            }
        let advanced = sample.flatMap { sample in drag?.advance(to: sample, policy: policy) }
        drag = advanced.map(\.next) ?? drag
        return (advanced?.hovers ?? [], swallow)
    }

    private mutating func follow(_ tap: TapEventSample, policy: DragMonitorPolicy, in environment: (CGPoint) -> DragEnvironmentSnapshot) -> (sample: DragSample?, swallow: Bool) {
        let captured = capturesSpanButton(tap, policy: policy)
        spanButtonHeld = (spanButtonHeld && tap.buttonNumber != policy.spanButtonNumber) || (captured && tap.kind != .otherMouseUp)
        let press: DragSample? = tap.kind == .leftMouseDown ? policy.press(tap, in: environment(tap.location)) : nil
        drag = press.map { press in Drag(origin: press, latest: press) } ?? drag
        let isModifierDrag = drag?.origin.isModifierDrag ?? false
        let (phase, swallow): (InputTriggerPhase?, Bool) =
            switch tap.kind {
            case .leftMouseDown: (nil, isModifierDrag)
            case .leftMouseDragged: (.changed, isModifierDrag)
            case .leftMouseUp: (.ended, isModifierDrag)
            case .flagsChanged: (.changed, false)
            case .otherMouseDown, .otherMouseDragged, .otherMouseUp: (.changed, captured)
            default: (nil, false)
            }
        let sample = phase.flatMap { phase in
            drag?.latest.with { sample in
                (sample.phase, sample.cursor, sample.timestamp) = (phase, tap.location, tap.timestamp)
                (sample.modifierMask, sample.multiZoneSpanningRequested) = (tap.modifierMask, spanButtonHeld)
            }
        }
        return (sample, swallow)
    }
}
