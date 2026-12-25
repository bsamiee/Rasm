public import CoreGraphics
public import Desktop
internal import Encoding
internal import Foundation
public import Keyboard
public import Pointer
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum DragKind: Hashable, Sendable {
    case move
    case resize(edges: Set<DisplayDirection>)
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

    fileprivate func grip(at cursor: CGPoint, flags: CGEventFlags, among windows: [WindowRecord]) -> DragMonitor.Grip? {
        let reach = max(0, resizeEdgeTolerance)
        let window = windows.first { candidate in candidate.bounds.contains(cursor) } ?? windows.first { candidate in candidate.bounds.insetBy(dx: -reach, dy: -reach).contains(cursor) }
        return window.flatMap { window in
            let frame = window.bounds
            let horizontal: DisplayDirection = cursor.x <= frame.midX ? .left : .right
            let vertical: DisplayDirection = cursor.y <= frame.midY ? .up : .down
            let distances = [(horizontal, abs(abs(cursor.x - frame.midX) - frame.width / 2)), (vertical, abs(abs(cursor.y - frame.midY) - frame.height / 2))]
            let edges = Set(distances.filter { _, distance in distance <= reach }.map(\.0))
            let chord = flags.modifiers
            let isHeld = { (modifiers: Set<Modifier>) in !chord.isEmpty && chord == modifiers }
            return switch (isHeld(resizeModifiers), isHeld(moveModifiers), edges.isEmpty, cursor.y - frame.minY <= titlebarHeight) {
            case (true, _, _, _): DragMonitor.Grip(window: window, origin: cursor, kind: .resize(edges: [horizontal, vertical]), isModifierDrag: true)
            case (false, true, _, _): DragMonitor.Grip(window: window, origin: cursor, kind: .move, isModifierDrag: true)
            case (false, false, false, _): DragMonitor.Grip(window: window, origin: cursor, kind: .resize(edges: edges), isModifierDrag: false)
            case (false, false, true, true): DragMonitor.Grip(window: window, origin: cursor, kind: .move, isModifierDrag: false)
            case (false, false, true, false): nil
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
}

struct DragDropTarget: Hashable, Sendable {
    let id: WindowSnapshot.ID
    let ownerPID: pid_t
    let bounds: CGRect
    let zone: DropZone
    let centerHalfFraction: CGFloat

    init(_ window: WindowRecord, at cursor: CGPoint, using policy: DragMonitorPolicy) {
        id = .init(rawValue: window.id)
        ownerPID = window.ownerPID
        bounds = window.bounds
        centerHalfFraction = policy.centerHalfFraction
        zone = DropZone(at: cursor, in: window.bounds, center: policy.stackAtCenter ? .centerStack : .centerSwap, centerHalfFraction: policy.centerHalfFraction)
    }
}

struct DragMonitor: Sendable {
    fileprivate struct Grip: Sendable {
        let window: WindowRecord
        let origin: CGPoint
        let kind: DragKind
        let isModifierDrag: Bool
    }

    private struct Sample: Sendable {
        var cursor: CGPoint
        var timestamp: Duration
        var flags: CGEventFlags
        var spansZones = false
    }

    private struct Drag: Sendable {
        let grip: Grip
        var latest: Sample
        var trail: [Sample] = []
        var press: Data?
        var targets: (snap: EdgeSnap?, anchor: (displayID: Display.ID, index: Int)?)?

        func advance(to sample: Sample, phase: GesturePhase, policy: DragMonitorPolicy, over desktop: DragEnvironmentSnapshot) -> (next: Self?, hovers: [DragHoverEvent]) {
            let outcome = desktop.missionControlActive ? .cancelled : phase
            switch (targets, outcome) {
            case (nil, .changed) where hypot(sample.cursor.x - grip.origin.x, sample.cursor.y - grip.origin.y) >= policy.dragThreshold:
                var start = latest
                start.spansZones = sample.spansZones
                let (began, active) = hover(start, phase: .began, policy: policy, over: desktop)
                let (changed, next) = active.hover(sample, phase: .changed, policy: policy, over: desktop)
                return (next, [began, changed])
            case (nil, .changed): return (self, [])
            case (nil, _): return (nil, [])
            case (.some, _):
                let (event, next) = hover(sample, phase: outcome, policy: policy, over: desktop)
                return (outcome == .changed ? next : nil, [event])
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
                    DragDropTarget(window, at: cursor, using: policy)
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
            let event = DragHoverEvent(
                windowID: WindowSnapshot.ID(rawValue: grip.window.id), cursor: cursor, phase: phase, velocity: velocity, modifiers: sample.flags.modifiers, dragKind: grip.kind,
                travel: CGVector(dx: cursor.x - grip.origin.x, dy: cursor.y - grip.origin.y), isModifierDrag: grip.isModifierDrag, pressed: grip.window,
                nativeResize: phase == .began && grip.kind != .move && !grip.isModifierDrag ? grip.window : nil, multiZoneSpanningRequested: spanning, snapPreview: snap, zonePreview: zone,
                dropTarget: drop)
            return (event, Self(grip: grip, latest: sample, trail: trail, targets: (snap, anchor)))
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
            case (_, _, .tap(let tap)) where tap.buttonChange == .button(.left, .down): []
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
        case .button(.left, .down):
            let windows = desktop.missionControlActive ? [] : desktop.windows
            let grip = policy.grip(at: tap.location, flags: tap.flags, among: windows).flatMap { grip in grip.isModifierDrag && tap.data == nil ? nil : grip }
            drag = grip.map { grip in Drag(grip: grip, latest: Sample(cursor: tap.location, timestamp: tap.timestamp, flags: tap.flags), press: grip.isModifierDrag ? tap.data : nil) }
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
