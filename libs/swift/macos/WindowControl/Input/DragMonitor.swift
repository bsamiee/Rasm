public import CoreGraphics
public import Desktop
internal import Foundation
public import Keyboard
internal import Pointer
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum DragKind: Hashable, Sendable {
    case move
    case resize(edges: Set<DisplayDirection>)
}

enum DragInput: Sendable {
    case tap(TapEventSample)
    case sample(DragSample)
    case windowChanged(CGWindowID, WindowRecord?)
    case refresh
    case cancel
}

// --- [MODELS] --------------------------------------------------------------------------

public struct DragMonitorPolicy: Codable, Equatable, Sendable {
    // --- [DEFAULTS]

    public struct Defaults: Hashable, Codable, Sendable {
        public static let standard = Self()

        public var titlebarHeight: CGFloat = 50
        public var resizeEdgeTolerance: CGFloat = 6
        public var dragThreshold: CGFloat = 6

        public init() {}
    }

    // --- [SETTINGS]

    public static let `default` = Self()

    public var snapMode = SnapMode.edgeAndCorner
    public var snapPolicy = EdgeSnapPolicy.standard
    public var enableZoneSnap = true
    public var enableMultiZoneSpanning = false
    public var titlebarHeight = Defaults.standard.titlebarHeight
    public var resizeEdgeTolerance = Defaults.standard.resizeEdgeTolerance
    public var dragThreshold = Defaults.standard.dragThreshold
    public var moveModifiers: ModifierMask = .option
    public var resizeModifiers: ModifierMask = .command
    public var spanModifiers: ModifierMask = [.shift, .control]
    public var spanButtonNumber = Int64(MouseButton.center.rawValue)

    fileprivate var spanButton: MouseButton? { Int(exactly: spanButtonNumber).flatMap(MouseButton.init(rawValue:)) }

    mutating func clamp() {
        titlebarHeight = max(0, titlebarHeight)
        resizeEdgeTolerance = max(0, resizeEdgeTolerance)
        dragThreshold = max(0, dragThreshold)
    }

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
    var dropZonesByDisplay: [DisplayFrame.ID: DropPrecedence] = [:]
    var missionControlActive = false
}

struct DragDropTarget: Hashable, Sendable {
    let id: WindowSnapshot.ID
    let ownerPID: pid_t
    let bounds: CGRect
    let zone: DropZone
}

extension DragDropTarget {
    init(_ window: WindowRecord, at cursor: CGPoint, center: DropZone = .centerSwap) {
        self.init(id: .init(rawValue: window.id), ownerPID: window.ownerPID, bounds: window.bounds, zone: DropZone(at: cursor, in: window.bounds, center: center))
    }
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
        let latest: DragSample
        let targets: (snap: EdgeSnapState?, drop: DropZone?, anchor: (displayID: DisplayFrame.ID, index: Int)?)?

        var observesNativeMovement: Bool { !origin.isModifierDrag && targets != nil }

        private func window(in environment: DragEnvironmentSnapshot) -> WindowRecord? { environment.windows.first { $0.id == origin.windowID?.rawValue && $0.bounds.isFiniteNonEmpty } }

        func updatingWindow(_ id: CGWindowID, with record: WindowRecord?) -> Self {
            let windows = origin.dragKind == .move && id != origin.windowID?.rawValue ? latest.environment.windows : []
            return windows.firstIndex { $0.id == id }.map { index in
                let sample = latest.with { sample in
                    switch record {
                    case let record? where record.id == id && record.bounds.isFiniteNonEmpty: sample.environment.windows[index] = record
                    default: sample.environment.windows.remove(at: index)
                    }
                }
                return Self(origin: origin, latest: sample, targets: targets)
            } ?? self
        }

        func verifiedNativeMovement(in environment: DragEnvironmentSnapshot, toward cursor: CGPoint) -> Bool {
            switch (window(in: origin.environment), window(in: environment)) {
            case (let initial?, let current?) where initial.ownerPID == current.ownerPID:
                switch origin.dragKind {
                case .move: (current.bounds.minX - initial.bounds.minX) * (cursor.x - origin.cursor.x) + (current.bounds.minY - initial.bounds.minY) * (cursor.y - origin.cursor.y) > 0
                case .resize: true
                }
            default: false
            }
        }

        func advance(to sample: DragSample, policy: DragMonitorPolicy) -> (next: Self?, hovers: [DragHoverEvent]) {
            switch (targets, sample.outcome) {
            case (nil, .changed) where hypot(sample.cursor.x - origin.cursor.x, sample.cursor.y - origin.cursor.y) >= policy.dragThreshold:
                let start = origin.with { began in (began.environment, began.multiZoneSpanningRequested) = (sample.environment, sample.multiZoneSpanningRequested) }
                let (began, active) = hover(start, policy: policy)
                let (changed, next) = active.hover(sample, policy: policy)
                return (next, [began, changed])
            case (nil, .changed): return (Self(origin: origin, latest: sample, targets: nil), [])
            case (nil, .ended), (nil, .cancelled): return (nil, [])
            case (_, .began), (.some, .changed):
                let (event, next) = hover(sample, policy: policy)
                return (next, [event])
            case (.some, .ended), (.some, .cancelled): return (nil, [hover(sample, policy: policy).event])
            }
        }

        private func hover(_ sample: DragSample, policy: DragMonitorPolicy) -> (event: DragHoverEvent, next: Self) {
            let cursor = sample.cursor
            let elapsed = CGFloat((sample.timestamp - latest.timestamp) / .seconds(1))
            let velocity = elapsed > 0 ? CGVector(dx: (cursor.x - latest.cursor.x) / elapsed, dy: (cursor.y - latest.cursor.y) / elapsed) : .zero
            let spanning = policy.enableMultiZoneSpanning || sample.multiZoneSpanningRequested || !policy.spanModifiers.isDisjoint(with: sample.modifierMask)
            let desktop: DragEnvironmentSnapshot =
                switch (sample.outcome, origin.dragKind) {
                case (.began, .move), (.changed, .move), (.ended, .move): sample.environment
                case (.cancelled, _), (_, .resize): DragEnvironmentSnapshot()
                }
            let displays = desktop.displays.filter(\.isUsable)
            let display = DisplayFrame.containing(cursor, in: displays, previous: targets?.snap?.displayID, velocity: velocity)
            let precedence = display.flatMap { desktop.dropZonesByDisplay[$0.id] } ?? desktop.dropZones
            let drop = precedence.flatMap { _ in
                desktop.windows.first { window in window.id != origin.windowID?.rawValue && window.bounds.isFiniteNonEmpty && window.bounds.contains(cursor) }.map { DragDropTarget($0, at: cursor) }
            }
            let zones = policy.enableZoneSnap ? desktop.zonesByDisplay : [:]
            let surface = { (id: DisplayFrame.ID) -> (layout: ZoneLayout, bounds: CGRect)? in
                zones[id].flatMap { layout in displays.first { display in display.id == id }.map { display in (layout: layout, bounds: display.usableBounds) } }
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
            let snap = (precedence == .preferred && drop != nil ? nil : display).flatMap { display in
                EdgeSnapState.resolve(
                    cursor: cursor, on: display, mode: policy.snapMode, velocity: velocity, otherDisplays: displays.filter { other in other.id != display.id }, previous: targets?.snap,
                    policy: policy.snapPolicy)
            }
            let nativeResize: WindowRecord? =
                switch (origin.dragKind, origin.isModifierDrag, sample.outcome) {
                case (.resize, false, .began): window(in: origin.environment)
                case (.resize, false, .ended): window(in: sample.environment)
                default: nil
                }
            let event = DragHoverEvent(
                windowID: origin.windowID, cursor: cursor, phase: sample.outcome, velocity: velocity, modifiers: sample.modifierMask.modifiers, dragKind: origin.dragKind,
                deltaFromOrigin: CGVector(dx: cursor.x - origin.cursor.x, dy: cursor.y - origin.cursor.y), isModifierDrag: origin.isModifierDrag, nativeResize: nativeResize,
                multiZoneSpanningRequested: spanning, snapPreview: snap, zonePreview: zone, dropTarget: drop)
            return (event, Self(origin: origin, latest: sample, targets: (snap, drop?.zone, anchor)))
        }
    }

    // --- [STATE]

    private var drag: Drag?
    private var spanButtonHeld = false
    private(set) var latestSample: DragSample?

    var isDragging: Bool { drag?.targets != nil }
    var dropZone: DropZone? { drag?.targets?.drop }

    init(latestSample: DragSample? = nil) { self.latestSample = latestSample }

    mutating func takeLatestSample() -> DragSample? { latestSample.take() }

    // --- [TRANSITIONS]

    func capturesSpanButton(_ tap: TapEventSample, policy: DragMonitorPolicy) -> Bool {
        switch (tap.kind, tap.mouseButton, policy.spanButton) {
        case (.otherMouseDown, let button?, let span?) where button == span: drag != nil
        case (.otherMouseDragged, let button?, let span?) where button == span, (.otherMouseUp, let button?, let span?) where button == span: spanButtonHeld
        default: false
        }
    }

    mutating func advance(_ input: DragInput, policy: DragMonitorPolicy, in environment: (CGPoint) -> DragEnvironmentSnapshot) -> (events: [DragHoverEvent], swallow: Bool) {
        let (sample, swallow): (DragSample?, Bool) =
            switch input {
            case .tap(let tap): follow(tap, policy: policy, in: environment)
            case .sample(let sample): (sample, false)
            case .windowChanged: (nil, false)
            case .refresh: (drag?.latest.with { sample in (sample.phase, sample.environment) = (.changed, environment(sample.cursor)) }, false)
            case .cancel: (drag?.latest.with { sample in sample.phase = .cancelled }, false)
            }
        switch input {
        case .sample(let sample) where sample.outcome == .began: drag = Drag(origin: sample, latest: sample, targets: nil)
        case .windowChanged(let id, let record): drag = drag?.updatingWindow(id, with: record)
        case .tap, .sample, .refresh, .cancel: ()
        }
        latestSample = sample ?? latestSample
        let advanced = sample.flatMap { sample in drag?.advance(to: sample, policy: policy) }
        switch advanced {
        case let advanced?:
            drag = advanced.next
            spanButtonHeld = advanced.next != nil && spanButtonHeld
        case nil: ()
        }
        return (advanced?.hovers ?? [], swallow)
    }

    private mutating func follow(_ tap: TapEventSample, policy: DragMonitorPolicy, in environment: (CGPoint) -> DragEnvironmentSnapshot) -> (sample: DragSample?, swallow: Bool) {
        let captured = capturesSpanButton(tap, policy: policy)
        switch (tap.kind, tap.mouseButton, policy.spanButton) {
        case (.otherMouseDown, let button?, let span?) where button == span: spanButtonHeld = captured
        case (.otherMouseUp, let button?, let span?) where button == span: spanButtonHeld = false
        default: ()
        }
        switch tap.kind {
        case .leftMouseDown: drag = policy.press(tap, in: environment(tap.location)).map { Drag(origin: $0, latest: $0, targets: nil) }
        default: ()
        }
        let isModifierDrag = drag?.origin.isModifierDrag ?? false
        let (phase, swallow): (InputTriggerPhase?, Bool) =
            switch tap.kind {
            case .leftMouseDown: (nil, isModifierDrag)
            case .leftMouseDragged: (.changed, isModifierDrag)
            case .leftMouseUp: (.ended, isModifierDrag)
            case .flagsChanged where isDragging: (.changed, false)
            case .otherMouseDown, .otherMouseDragged, .otherMouseUp: (captured && isDragging ? .changed : nil, captured)
            default: (nil, false)
            }
        let sample = phase.flatMap { phase in
            drag.map { drag in
                let snapshot = phase == .ended && drag.observesNativeMovement ? environment(tap.location) : drag.latest.environment
                let outcome = phase == .ended && drag.observesNativeMovement && !drag.verifiedNativeMovement(in: snapshot, toward: tap.location) ? .cancelled : phase
                return drag.latest.with { sample in
                    (sample.phase, sample.cursor, sample.timestamp, sample.environment) = (outcome, tap.location, tap.timestamp, snapshot)
                    (sample.modifierMask, sample.multiZoneSpanningRequested) = (tap.modifierMask, spanButtonHeld)
                }
            }
        }
        return (sample, swallow)
    }
}
