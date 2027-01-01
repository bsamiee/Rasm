public import CoreGraphics
public import Desktop
public import Encoding
internal import Foundation
public import Keyboard
internal import MemberwiseInit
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
    case cancel(TapEventSample?)

    var sample: TapEventSample? {
        switch self {
        case .tap(let sample): sample
        case .cancel(let sample): sample
        case .refresh: nil
        }
    }
}

@MemberwiseInit(.public) public struct DragMonitorPolicy: Codable, Equatable, Sendable {
    public static let `default` = Self()

    public var snapMode: EdgeSnap.Mode = .edgeAndCorner
    public var snapPolicy: EdgeSnap.Policy = .init()
    public var enableZoneSnap = true
    public var enableMultiZoneSpanning = false
    public var stackAtCenter = false
    public var centerHalfFraction: CGFloat = DropZone.centerHalfFraction
    public var titlebarHeight: CGFloat = 50
    public var resizeEdgeTolerance: CGFloat = 6
    public var dragThreshold: CGFloat = 6
    public var speedMinimumFraction = 0.4
    @Init @Seconds public var speedWindow: Duration = .milliseconds(50)
    @Init @Seconds public var confirmationInterval: Duration = .milliseconds(33)
    public var moveModifiers: Set<Modifier> = [.option]
    public var resizeModifiers: Set<Modifier> = [.command]
    public var spanModifiers: Set<Modifier> = [.shift, .control]
    public var spanButton: MouseButton? = .center

    mutating func clamp() {
        centerHalfFraction = centerHalfFraction.clamped(to: 0...0.5, fallback: Self.default.centerHalfFraction)
        titlebarHeight = titlebarHeight.clamped(fallback: Self.default.titlebarHeight)
        resizeEdgeTolerance = resizeEdgeTolerance.clamped(fallback: Self.default.resizeEdgeTolerance)
        dragThreshold = dragThreshold.clamped(fallback: Self.default.dragThreshold)
        speedMinimumFraction = speedMinimumFraction.clamped(to: 0...1, fallback: Self.default.speedMinimumFraction)
        speedWindow = max(.zero, speedWindow)
        confirmationInterval = max(.zero, confirmationInterval)
    }

    fileprivate func grip(for tap: TapEventSample, over desktop: DragEnvironmentSnapshot, copying: () -> Data?) -> (grip: DragGrip, press: Data?)? {
        let (cursor, reach, chord) = (tap.location, resizeEdgeTolerance, tap.modifiers)
        let window = desktop.windows.first { $0.bounds.contains(cursor) } ?? desktop.windows.first { $0.bounds.insetBy(dx: -reach, dy: -reach).contains(cursor) }
        return window.flatMap { window in desktop.target(for: window).map { target in (window, target) } }.flatMap { window, target in
            let frame = window.bounds
            let horizontal: Direction = cursor.x <= frame.midX ? .left : .right
            let vertical: Direction = cursor.y <= frame.midY ? .up : .down
            let isNear = (x: abs(abs(cursor.x - frame.midX) - frame.width / 2) <= reach, y: abs(abs(cursor.y - frame.midY) - frame.height / 2) <= reach)
            let edges = Set([isNear.x ? horizontal : nil, isNear.y ? vertical : nil].compactMap(\.self))
            let (kind, modified): (DragKind?, Bool) =
                switch chord {
                case resizeModifiers where !chord.isEmpty: (.resize(edges: [horizontal, vertical]), true)
                case moveModifiers where !chord.isEmpty: (.move, true)
                case _ where !edges.isEmpty: (.resize(edges: edges), false)
                case _ where cursor.y - frame.minY <= titlebarHeight: (.move, false)
                default: (nil, false)
                }
            let press = modified ? tap.data ?? copying() : nil
            return (modified && press == nil ? nil : kind).map { kind in
                (DragGrip(window: window, origin: cursor, beganAt: tap.timestamp, kind: kind, isModifierDrag: press != nil, creationRank: target.creationRank, target: target), press)
            }
        }
    }
}

struct DragEnvironmentSnapshot: Equatable, Sendable {
    enum DropPrecedence: Sendable {
        case alongside
        case preferred
    }

    let desktop: TapContext.Desktop
    let windows: [WindowRecord]

    fileprivate func target(for window: WindowRecord) -> WindowSnapshot? {
        desktop.projection.windows[.init(rawValue: window.id)].flatMap { row in row.isPointerTarget && row.matches(window) ? row : nil }
    }

    fileprivate func retains(_ target: WindowSnapshot?) -> Bool {
        target.map { target in desktop.projection.windows[target.id].map(target.matches) == true && windows.contains(where: target.matches) } == true
    }

    fileprivate func selection(at cursor: CGPoint, on display: Display) -> ZonePreview.Selection? {
        desktop.projection.surfaces[display.id].flatMap { surface in
            desktop.zones[display.id].flatMap { zones in zones.selectZone(at: cursor).map { index in ZonePreview.Selection(display: display, surface: surface, zones: zones, indices: [index]) } }
        }
    }

    fileprivate func retains(_ selection: ZonePreview.Selection) -> Bool {
        let id = selection.display.id
        return desktop.projection.displays[id: id] == selection.display && desktop.projection.surfaces[id] == selection.surface && desktop.zones[id] == selection.zones
    }
}

struct DragDropTarget: Hashable, Sendable {
    let window: WindowRecord
    let creationRank: Int?
    let target: WindowSnapshot?
    let zone: DropZone
    let centerHalfFraction: CGFloat

    init(_ window: WindowRecord, at cursor: CGPoint, using policy: DragMonitorPolicy, creationRank: Int? = nil, target: WindowSnapshot? = nil) {
        self.window = window
        self.creationRank = creationRank
        self.target = target
        centerHalfFraction = min(0.5, max(0, policy.centerHalfFraction))
        zone = DropZone(at: cursor, in: window.bounds, center: policy.stackAtCenter ? .centerStack : .centerSwap, centerHalfFraction: centerHalfFraction)
    }

    var id: WindowSnapshot.ID { .init(rawValue: window.id) }
    var bounds: CGRect { window.bounds }
}

struct DragMonitor: Sendable {
    private struct Drag: Sendable {
        let grip: DragGrip
        var press: Data?
        var latest: (cursor: CGPoint, timestamp: Duration, flags: CGEventFlags, spans: Bool)
        var isStarted = false
        var estimator: VelocityEstimator
        var display: Display?
        var snap: EdgeSnap.Candidate?
        var anchor: ZonePreview.Selection?

        mutating func advance(
            to sample: (cursor: CGPoint, timestamp: Duration, flags: CGEventFlags, spans: Bool), phase: GesturePhase, policy: DragMonitorPolicy, over desktop: DragEnvironmentSnapshot
        ) -> [DragHoverEvent] {
            let travel = grip.travel(to: sample.cursor)
            let starts = !isStarted && sample.cursor != grip.origin && hypot(travel.dx, travel.dy) >= policy.dragThreshold
            latest.spans = starts ? sample.spans : latest.spans
            press = starts ? nil : press
            let began = starts ? [hover(latest, phase: .began, policy: policy, over: desktop)] : []
            isStarted = isStarted || starts
            return began + (isStarted ? [hover(sample, phase: phase, policy: policy, over: desktop)] : [])
        }

        private mutating func hover(
            _ sample: (cursor: CGPoint, timestamp: Duration, flags: CGEventFlags, spans: Bool), phase: GesturePhase, policy: DragMonitorPolicy, over desktop: DragEnvironmentSnapshot
        ) -> DragHoverEvent {
            estimator = estimator.recording(sample.cursor, at: sample.timestamp, minimumSpan: policy.speedWindow * policy.speedMinimumFraction)
            latest = sample
            let spanning = policy.enableMultiZoneSpanning || sample.spans || !sample.flags.isDisjoint(with: policy.spanModifiers)
            let event = DragHoverEvent(grip: grip, cursor: sample.cursor, phase: phase, velocity: estimator.velocity, multiZoneSpanningRequested: spanning)
            return grip.kind == .move ? targeting(event, policy: policy, over: desktop) : event
        }

        private mutating func targeting(_ event: DragHoverEvent, policy: DragMonitorPolicy, over environment: DragEnvironmentSnapshot) -> DragHoverEvent {
            let (cursor, desktop) = (event.cursor, environment.desktop)
            let displays = desktop.projection.displays
            let selected = displays.display(at: cursor, leaving: display?.id, moving: event.velocity)
            let precedence = selected.flatMap { display in desktop.dropZones[display.id] }
            let drop = precedence.flatMap { _ in
                environment.windows.first { $0.id != grip.window.id && $0.bounds.isFiniteNonEmpty && $0.bounds.contains(cursor) }.flatMap { window in
                    environment.target(for: window).map { target in DragDropTarget(window, at: cursor, using: policy, creationRank: target.creationRank, target: target) }
                }
            }
            let previous = selected == display ? snap : nil
            snap = (precedence == .preferred && drop != nil ? nil : selected).flatMap { display in
                EdgeSnap.Candidate(at: cursor, on: display, among: displays, velocity: event.velocity, previous: previous, mode: policy.snapMode, policy: policy.snapPolicy)
            }
            display = selected ?? display
            let hovered = policy.enableZoneSnap ? selected.flatMap { display in environment.selection(at: cursor, on: display) } : nil
            anchor = anchor.flatMap { anchor in environment.retains(anchor) ? anchor : nil } ?? hovered
            var event = event
            (event.snapPreview, event.snapDisplay, event.dropTarget) = (snap, snap == nil ? nil : selected, drop)
            event.zonePreview = hovered.flatMap { end in spanning(to: end, isRequested: event.multiZoneSpanningRequested) }
            return event
        }

        private func spanning(to end: ZonePreview.Selection, isRequested: Bool) -> ZonePreview? {
            let selections: [ZonePreview.Selection] =
                switch (isRequested, anchor, anchor?.indices.first, end.indices.first) {
                case (true, let start?, _, _) where start.surface != end.surface: [start, end]
                case (true, _, let first?, let last?):
                    [ZonePreview.Selection(display: end.display, surface: end.surface, zones: end.zones, indices: end.zones.combinedZoneRange(from: first, to: last))]
                default: [end]
                }
            return ZoneLayout.Resolved.combinedZonesRect(across: selections.map { selection in (selection.zones, selection.indices) }).map { frame in ZonePreview(selections: selections, frame: frame)
            }
        }
    }

    private var drag: Drag?
    private var spanButtonHeld = false

    var isTracking: Bool { drag != nil }
    var pendingClick: Bool { drag?.press != nil }

    func restDeadline(policy: DragMonitorPolicy) -> Duration? { drag.flatMap { drag in drag.isStarted && drag.estimator.velocity != .zero ? drag.latest.timestamp + policy.speedWindow * 2 : nil } }

    func capturesSpanButton(_ change: MouseButton.Change?, policy: DragMonitorPolicy) -> Bool {
        switch change {
        case .button(let button, .down): button != .left && button == policy.spanButton && drag != nil
        case .button(let button, _): button == policy.spanButton && spanButtonHeld
        default: false
        }
    }

    mutating func advance(_ input: DragInput, policy: DragMonitorPolicy, over desktop: DragEnvironmentSnapshot, copying: () -> Data?) -> (events: [DragHoverEvent], swallow: Bool, returned: Data?) {
        switch input {
        case .cancel(let tap): return finish(at: tap, over: desktop)
        case .tap(let tap) where tap.buttonChange == .button(.left, .down):
            let cancelled = finish(at: tap, over: desktop)
            drag = policy.grip(for: tap, over: desktop, copying: copying).map { grip, press in
                Drag(grip: grip, press: press, latest: (tap.location, tap.timestamp, tap.flags, false), estimator: VelocityEstimator(.window(policy.speedWindow)))
            }
            return (cancelled.events, pendingClick, cancelled.returned)
        case .tap(let tap) where tap.buttonChange == .cancelled: return finish(at: tap, over: desktop)
        case .refresh where drag.map({ drag in !desktop.retains(drag.grip.target) }) == true: return finish(at: nil, over: desktop)
        case .refresh(let time):
            let sample = drag.flatMap { drag in drag.isStarted ? (drag.latest.cursor, time ?? drag.latest.timestamp, drag.latest.flags, drag.latest.spans) : nil }
            return (sample.flatMap { sample in drag?.advance(to: sample, phase: .changed, policy: policy, over: desktop) } ?? [], false, nil)
        case .tap(let tap):
            let isModified = drag?.grip.isModifierDrag == true
            let spans = capturesSpanButton(tap.buttonChange, policy: policy)
            let (phase, swallow): (GesturePhase?, Bool) =
                switch tap.buttonChange {
                case .button(.left, .dragged): (.changed, isModified)
                case .button(.left, .up): (.ended, isModified)
                case nil where tap.kind == .flagsChanged && drag?.isStarted == true: (.changed, false)
                case _ where spans: (drag?.isStarted == true ? .changed : nil, true)
                default: (nil, false)
                }
            spanButtonHeld = spans ? tap.buttonChange != policy.spanButton.map { button in .button(button, .up) } : spanButtonHeld
            let events = phase.flatMap { phase in drag?.advance(to: (tap.location, tap.timestamp, tap.flags, spanButtonHeld), phase: phase, policy: policy, over: desktop) } ?? []
            return phase == .ended ? finish(at: tap, over: desktop, ending: events) : (events, swallow, nil)
        }
    }

    private mutating func finish(at tap: TapEventSample?, over desktop: DragEnvironmentSnapshot, ending terminal: [DragHoverEvent]? = nil) -> (events: [DragHoverEvent], swallow: Bool, returned: Data?)
    {
        spanButtonHeld = false
        let active = drag.take()
        let events = terminal ?? active.flatMap { drag in drag.isStarted ? [DragHoverEvent(grip: drag.grip, cursor: drag.latest.cursor, phase: .cancelled, velocity: drag.estimator.velocity)] : nil }
        return (
            events ?? [], tap?.buttonChange == .button(.left, .up) && active?.grip.isModifierDrag == true,
            active.flatMap { drag in drag.press != nil && desktop.retains(drag.grip.target) ? drag.press : nil }
        )
    }
}
