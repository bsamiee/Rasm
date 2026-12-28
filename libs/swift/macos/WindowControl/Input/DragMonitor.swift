public import CoreGraphics
public import Desktop
public import Encoding
internal import Foundation
public import Keyboard
public import Pointer
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum DragKind: Hashable, Sendable {
    case move
    case resize(edges: Set<Direction>)
}

enum DragInput: Sendable {
    case tap(TapEventSample)
    case refresh(at: Duration?)
    case cancel
}

public struct DragMonitorPolicy: Codable, Equatable, Sendable {
    public static let `default` = Self()

    public var snapMode = EdgeSnap.Mode.edgeAndCorner
    public var snapPolicy = EdgeSnap.Policy()
    public var enableZoneSnap = true
    public var enableMultiZoneSpanning = false
    public var stackAtCenter = false
    public var centerHalfFraction = DropZone.centerHalfFraction
    public var titlebarHeight: CGFloat = 50
    public var resizeEdgeTolerance: CGFloat = 6
    public var dragThreshold: CGFloat = 6
    @Seconds public var speedWindow = Duration.milliseconds(50)
    @Seconds public var confirmationInterval = Duration.milliseconds(33)
    public var moveModifiers: Set<Modifier> = [.option]
    public var resizeModifiers: Set<Modifier> = [.command]
    public var spanModifiers: Set<Modifier> = [.shift, .control]
    public var spanButton: MouseButton? = .center

    mutating func clamp() {
        centerHalfFraction = min(0.5, max(0, centerHalfFraction))
        titlebarHeight = max(0, titlebarHeight)
        resizeEdgeTolerance = max(0, resizeEdgeTolerance)
        dragThreshold = max(0, dragThreshold)
        speedWindow = max(.zero, speedWindow)
        confirmationInterval = max(.zero, confirmationInterval)
    }

    fileprivate func grip(for tap: TapEventSample, over desktop: DragEnvironmentSnapshot) -> (grip: DragGrip, press: Data?)? {
        let cursor = tap.location
        let reach = max(0, resizeEdgeTolerance)
        let window = desktop.windows.first { $0.bounds.contains(cursor) } ?? desktop.windows.first { $0.bounds.insetBy(dx: -reach, dy: -reach).contains(cursor) }
        return window.flatMap { window in
            let frame = window.bounds
            let horizontal: Direction = cursor.x <= frame.midX ? .left : .right
            let vertical: Direction = cursor.y <= frame.midY ? .up : .down
            let distances = [(horizontal, abs(abs(cursor.x - frame.midX) - frame.width / 2)), (vertical, abs(abs(cursor.y - frame.midY) - frame.height / 2))]
            let edges = Set(distances.filter { _, distance in distance <= reach }.map(\.0))
            let chord = tap.modifiers
            let action: (kind: DragKind, press: Data?)? =
                switch chord {
                case resizeModifiers where !chord.isEmpty: tap.data.map { (.resize(edges: [horizontal, vertical]), $0) }
                case moveModifiers where !chord.isEmpty: tap.data.map { (.move, $0) }
                case _ where !edges.isEmpty: (.resize(edges: edges), nil)
                case _ where cursor.y - frame.minY <= titlebarHeight: (.move, nil)
                default: nil
                }
            return action.map { kind, press in
                let grip = DragGrip(window: window, origin: cursor, beganAt: tap.timestamp, kind: kind, isModifierDrag: press != nil, creationRank: desktop.creationRanks[.init(rawValue: window.id)])
                return (grip, press)
            }
        }
    }
}

struct DragEnvironmentSnapshot: Equatable, Sendable {
    enum DropPrecedence: Sendable {
        case alongside
        case preferred
    }

    var displays: [Display] = []
    var zonesByDisplay: [Display.ID: ZoneLayout] = [:]
    var windows: [WindowRecord] = []
    var dropZones: DropPrecedence?
    var dropZonesByDisplay: [Display.ID: DropPrecedence] = [:]
    var missionControlActive = false
    var creationRanks: [WindowSnapshot.ID: Int] = [:]

    fileprivate func retired(_ window: WindowRecord, rank: Int?, on input: DragInput, awaitingDrag: Bool = false) -> Bool {
        switch input {
        case _ where creationRanks[.init(rawValue: window.id)] != rank: true
        case .refresh(nil), .cancel: windows.first { $0.id == window.id }.map { !window.sameOwner(as: $0) } ?? awaitingDrag
        case .tap, .refresh: false
        }
    }
}

struct DragDropTarget: Hashable, Sendable {
    let window: WindowRecord
    let creationRank: Int?
    let zone: DropZone
    let centerHalfFraction: CGFloat

    var id: WindowSnapshot.ID { .init(rawValue: window.id) }
    var bounds: CGRect { window.bounds }

    init(_ window: WindowRecord, at cursor: CGPoint, using policy: DragMonitorPolicy, creationRank: Int? = nil) {
        self.window = window
        self.creationRank = creationRank
        centerHalfFraction = policy.centerHalfFraction
        zone = DropZone(at: cursor, in: window.bounds, center: policy.stackAtCenter ? .centerStack : .centerSwap, centerHalfFraction: policy.centerHalfFraction)
    }
}

struct DragMonitor: Sendable {
    private struct Sample: Sendable {
        var cursor: CGPoint
        var timestamp: Duration
        var flags: CGEventFlags
        var spansZones = false
    }

    private struct Drag: Sendable {
        let grip: DragGrip
        var latest: Sample
        var trail: [Sample] = []
        var press: Data?
        var targets: (snap: EdgeSnap?, anchor: (displayID: Display.ID, index: Int)?, drop: DragDropTarget?)?

        func advance(to sample: Sample, phase: GesturePhase, policy: DragMonitorPolicy, over desktop: DragEnvironmentSnapshot) -> (next: Self?, hovers: [DragHoverEvent]) {
            switch (targets, phase) {
            case (nil, _) where phase != .cancelled && sample.cursor != grip.origin && hypot(sample.cursor.x - grip.origin.x, sample.cursor.y - grip.origin.y) >= policy.dragThreshold:
                var start = latest
                start.spansZones = sample.spansZones
                let (began, active) = hover(start, phase: .began, policy: policy, over: desktop)
                let (event, next) = active.hover(sample, phase: phase, policy: policy, over: desktop)
                return (phase == .changed ? next : nil, [began, event])
            case (nil, .changed): return (self, [])
            case (nil, _): return (nil, [])
            case (.some, .changed):
                let (event, next) = hover(sample, phase: phase, policy: policy, over: desktop)
                return (next, [event])
            case (.some, _): return (nil, [hover(sample, phase: phase, policy: policy, over: desktop).event])
            }
        }

        private func hover(_ sample: Sample, phase: GesturePhase, policy: DragMonitorPolicy, over surroundings: DragEnvironmentSnapshot) -> (event: DragHoverEvent, next: Self) {
            let cursor = sample.cursor
            let trail = (self.trail + [sample]).filter { earlier in earlier.timestamp + policy.speedWindow >= sample.timestamp }
            let first = trail.first ?? sample
            let elapsed = sample.timestamp - first.timestamp
            let seconds = CGFloat(elapsed / .seconds(1))
            let velocity = elapsed > .zero && elapsed * 5 >= policy.speedWindow * 2 ? CGVector(dx: (cursor.x - first.cursor.x) / seconds, dy: (cursor.y - first.cursor.y) / seconds) : .zero
            let spanning = policy.enableMultiZoneSpanning || sample.spansZones || !sample.flags.isDisjoint(with: policy.spanModifiers)
            let desktop = grip.kind == .move && phase != .cancelled ? surroundings : DragEnvironmentSnapshot()
            let displays = desktop.displays.filter(\.isUsable)
            let display = displays.display(at: cursor, leaving: targets?.snap?.displayID, moving: velocity)
            let precedence = display.flatMap { desktop.dropZonesByDisplay[$0.id] } ?? desktop.dropZones
            let drop = precedence.flatMap { _ in
                desktop.windows.first { window in window.id != grip.window.id && window.bounds.isFiniteNonEmpty && window.bounds.contains(cursor) }.map { window in
                    DragDropTarget(window, at: cursor, using: policy, creationRank: desktop.creationRanks[.init(rawValue: window.id)])
                }
            }
            let zones = policy.enableZoneSnap ? desktop.zonesByDisplay : [:]
            let surface = { (id: Display.ID) -> (layout: ZoneLayout, bounds: CGRect)? in
                zones[id].flatMap { layout in displays.first { display in display.id == id }.map { display in (layout: layout, bounds: display.usableBounds) } }
            }
            let hovered: (displayID: Display.ID, index: Int)? = display.flatMap { display in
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
                EdgeSnap(at: cursor, on: display, among: displays, velocity: velocity, previous: targets?.snap, mode: policy.snapMode, policy: policy.snapPolicy)
            }
            let event = DragHoverEvent(grip: grip, cursor: cursor, phase: phase, velocity: velocity, multiZoneSpanningRequested: spanning, snapPreview: snap, zonePreview: zone, dropTarget: drop)
            return (event, Self(grip: grip, latest: sample, trail: trail, targets: (snap, anchor, drop)))
        }
    }

    private var drag: Drag?
    private var spanButtonHeld = false

    var isDragging: Bool { drag?.targets != nil }

    func restDeadline(policy: DragMonitorPolicy) -> Duration? {
        let rest = policy.speedWindow * 2
        return drag.flatMap { drag in drag.trail.count > 1 && rest > .zero ? rest * Int((drag.latest.timestamp / rest).rounded(.down) + 2) : nil }
    }

    func capturesSpanButton(_ change: MouseButton.Change?, policy: DragMonitorPolicy) -> Bool {
        switch change {
        case .button(let button, .down): button != .left && button == policy.spanButton && drag != nil
        case .button(let button, _): button == policy.spanButton && spanButtonHeld
        default: false
        }
    }

    mutating func advance(_ input: DragInput, policy: DragMonitorPolicy, over desktop: DragEnvironmentSnapshot) -> (events: [DragHoverEvent], swallow: Bool, replay: [Data]) {
        switch drag {
        case let active?
        where desktop.missionControlActive || desktop.retired(active.grip.window, rank: active.grip.creationRank, on: input, awaitingDrag: active.press != nil)
            || active.targets?.drop.map({ desktop.retired($0.window, rank: $0.creationRank, on: input) }) == true:
            (drag, spanButtonHeld) = (nil, false)
            return (active.advance(to: active.latest, phase: .cancelled, policy: policy, over: desktop).hovers, false, [])
        default: ()
        }
        let held = drag?.press
        let (step, swallow): ((sample: Sample, phase: GesturePhase)?, Bool) =
            switch input {
            case .tap(let tap): follow(tap, policy: policy, over: desktop)
            case .refresh(let time):
                (isDragging ? (drag?.latest).map { last in (Sample(cursor: last.cursor, timestamp: time ?? last.timestamp, flags: last.flags, spansZones: last.spansZones), .changed) } : nil, false)
            case .cancel: ((drag?.latest).map { sample in (sample, .cancelled) }, false)
            }
        let advanced = step.flatMap { step in drag?.advance(to: step.sample, phase: step.phase, policy: policy, over: desktop) }
        drag = advanced.map(\.next) ?? drag
        spanButtonHeld = spanButtonHeld && drag != nil
        let replay: [Data] =
            switch (held, drag, input) {
            case (_, _, .tap(let tap)) where tap.buttonChange == .button(.left, .down) || advanced?.hovers.isEmpty == false: []
            case (let press?, nil, .tap(let tap)) where tap.buttonChange == .button(.left, .up): tap.data.map { release in [press, release] } ?? []
            case (let press?, nil, _): [press]
            case (_, _, _): []
            }
        return (advanced?.hovers ?? [], swallow, replay)
    }

    private mutating func follow(_ tap: TapEventSample, policy: DragMonitorPolicy, over desktop: DragEnvironmentSnapshot) -> (step: (sample: Sample, phase: GesturePhase)?, swallow: Bool) {
        let change = tap.buttonChange
        let captured = capturesSpanButton(change, policy: policy)
        switch change {
        case .button(.left, .down) where !desktop.missionControlActive:
            drag = policy.grip(for: tap, over: desktop).map { grip, press in Drag(grip: grip, latest: Sample(cursor: tap.location, timestamp: tap.timestamp, flags: tap.flags), press: press) }
        case .button(_, .down) where captured: spanButtonHeld = true
        case .button(_, .up) where captured: spanButtonHeld = false
        default: ()
        }
        let isModifierDrag = drag?.grip.isModifierDrag ?? false
        let (phase, swallow): (GesturePhase?, Bool) =
            switch change {
            case .button(.left, .down): (nil, isModifierDrag)
            case .button(.left, .dragged): (.changed, isModifierDrag)
            case .button(.left, .up): (.ended, isModifierDrag)
            case nil where tap.kind == .flagsChanged && isDragging: (.changed, false)
            case _ where captured: (isDragging ? .changed : nil, true)
            default: (nil, false)
            }
        let sample = Sample(cursor: tap.location, timestamp: tap.timestamp, flags: tap.flags, spansZones: spanButtonHeld)
        return (phase.flatMap { phase in drag == nil ? nil : (sample, phase) }, swallow)
    }
}
