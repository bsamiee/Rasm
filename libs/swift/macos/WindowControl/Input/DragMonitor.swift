public import CoreGraphics
public import Desktop
public import Encoding
internal import Foundation
internal import Interface
public import Keyboard
internal import MemberwiseInit
public import Pointer
internal import SwiftUI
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
    case cancel(TapEventSample?, returningClick: Bool = true)

    var sample: TapEventSample? {
        switch self {
        case .tap(let sample): sample
        case .cancel(let sample, _): sample
        case .refresh: nil
        }
    }
}

@MemberwiseInit(.public) public struct DragBinding: Codable, Hashable, Sendable {
    public enum ResizeHandle: String, CaseIterable, Codable, Sendable {
        case corner
        case side
    }

    public enum Action: Codable, Hashable, Sendable {
        case move
        case resize(from: ResizeHandle = .corner)
        case edges(Set<Direction>)
    }

    @Init(label: "_") public var action: Action
    public var modifiers: Set<Modifier>
    public var button: MouseButton = .left

    fileprivate func kind(at cursor: CGPoint, in frame: CGRect) -> DragKind {
        func nearest(_ axis: LayoutAxis) -> Direction { cursor[keyPath: axis.coordinate] <= frame[keyPath: axis.center] ? axis.edges.near : axis.edges.far }
        return switch action {
        case .move: .move
        case .resize(.corner): .resize(edges: Set(LayoutAxis.allCases.lazy.map(nearest)))
        case .resize(.side): .resize(edges: [nearest(LayoutAxis(splitting: frame, at: cursor))])
        case .edges(let edges): .resize(edges: edges)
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
    public var titlebarEdge: Direction = .up
    public var titlebarHeight: CGFloat = 50
    public var resizeEdgeTolerance: CGFloat = 6
    public var dragThreshold: CGFloat = 6
    public var speedMinimumFraction = 0.4
    @Init @Seconds public var speedWindow: Duration = .milliseconds(50)
    @Init @Seconds public var restTimeout: Duration = .milliseconds(100)
    @Init @Seconds public var confirmationInterval: Duration = .milliseconds(33)
    public var bindings: [DragBinding] = [DragBinding(.resize(), modifiers: [.command]), DragBinding(.move, modifiers: [.option])]
    public var spanModifiers: Set<Modifier> = [.shift, .control]
    public var spanButton: MouseButton? = .center

    var eventMask: CGEventMask { bindings.reduce(MouseButton.left.eventMask | (spanButton?.eventMask ?? 0)) { mask, binding in mask | binding.button.eventMask } }

    mutating func clamp() {
        centerHalfFraction = centerHalfFraction.clamped(to: 0...0.5, fallback: Self.default.centerHalfFraction)
        titlebarHeight = titlebarHeight.clamped(fallback: Self.default.titlebarHeight)
        resizeEdgeTolerance = resizeEdgeTolerance.clamped(fallback: Self.default.resizeEdgeTolerance)
        dragThreshold = dragThreshold.clamped(fallback: Self.default.dragThreshold)
        speedMinimumFraction = speedMinimumFraction.clamped(to: 0...1, fallback: Self.default.speedMinimumFraction)
        speedWindow = max(.zero, speedWindow)
        restTimeout = max(.zero, restTimeout)
        confirmationInterval = max(.zero, confirmationInterval)
    }

    fileprivate func source(of tap: TapEventSample, pressing button: MouseButton, over desktop: DragEnvironmentSnapshot, copying: () -> Data?) -> (source: DragSource, press: TapReplay.Press?)? {
        let (cursor, reach, chord) = (tap.location, resizeEdgeTolerance, tap.modifiers)
        let window = desktop.windows.first { $0.bounds.contains(cursor) } ?? desktop.windows.first { $0.bounds.insetBy(dx: -reach, dy: -reach).contains(cursor) }
        return window.flatMap { window in desktop.target(for: window).map { target in (window, target) } }.flatMap { window, target in
            let binding = bindings.first { binding in binding.button == button && binding.modifiers == chord }
            let press = binding.flatMap { _ in (tap.data ?? copying()).map { data in TapReplay.Press(button: button, data: data) } }
            let kind = binding.map { binding in binding.kind(at: cursor, in: window.bounds) } ?? (button == .left ? nativeKind(at: cursor, in: window.bounds) : nil)
            return (binding != nil && press == nil ? nil : kind).map { kind in
                let source = DragSource(
                    window: window, origin: cursor, button: button, beganAt: tap.timestamp, kind: kind, isModifierDrag: binding != nil, creationRank: target.creationRank, target: target)
                return (source, press)
            }
        }
    }

    private func nativeKind(at cursor: CGPoint, in frame: CGRect) -> DragKind? {
        let edges = Set(Direction.allCases.lazy.filter { edge in abs(edge.distance(from: cursor, to: frame)) <= resizeEdgeTolerance })
        let title = (0...titlebarHeight).contains(titlebarEdge.distance(from: cursor, to: frame))
        return edges.isEmpty ? (title ? .move : nil) : .resize(edges: edges)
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

    fileprivate func dropTarget(at cursor: CGPoint, excluding moved: CGWindowID, using policy: DragMonitorPolicy) -> DragDropTarget? {
        windows.first { $0.id != moved && $0.bounds.isFiniteNonEmpty && $0.bounds.contains(cursor) }.flatMap { window in
            target(for: window).map { target in DragDropTarget(window, at: cursor, using: policy, creationRank: target.creationRank, target: target) }
        }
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
    fileprivate struct Sample: Sendable {
        let cursor: CGPoint
        let timestamp: Duration
        let flags: CGEventFlags
        var spans: Bool
    }

    private struct Drag: Sendable {
        enum Stage: Sendable {
            case pending(TapReplay.Press?)
            case started
        }

        let source: DragSource
        var stage: Stage
        var latest: Sample
        var estimator: VelocityEstimator<CGPoint.AnimatableData>
        var display: Display?
        var snap: EdgeSnap.Candidate?
        var anchor: ZonePreview.Selection?

        var progress: (press: TapReplay.Press?, isStarted: Bool) {
            switch stage {
            case .pending(let press): (press, false)
            case .started: (nil, true)
            }
        }

        mutating func advance(to sample: Sample, phase: GesturePhase, policy: DragMonitorPolicy, over desktop: DragEnvironmentSnapshot) -> [DragHoverEvent] {
            let travel = source.travel(to: sample.cursor)
            switch stage {
            case .pending where sample.cursor == source.origin || hypot(travel.dx, travel.dy) < policy.dragThreshold: return []
            case .pending:
                stage = .started
                latest.spans = sample.spans
                return [hover(latest, phase: .began, policy: policy, over: desktop), hover(sample, phase: phase, policy: policy, over: desktop)]
            case .started: return [hover(sample, phase: phase, policy: policy, over: desktop)]
            }
        }

        private mutating func hover(_ sample: Sample, phase: GesturePhase, policy: DragMonitorPolicy, over desktop: DragEnvironmentSnapshot) -> DragHoverEvent {
            estimator = estimator.recording(sample.cursor, at: sample.timestamp, minimumSpan: policy.speedWindow * policy.speedMinimumFraction)
            latest = sample
            let spanning = policy.enableMultiZoneSpanning || sample.spans || !sample.flags.isDisjoint(with: policy.spanModifiers)
            let event = DragHoverEvent(source: source, cursor: sample.cursor, phase: phase, velocity: estimator.velocity, multiZoneSpanningRequested: spanning)
            return source.kind == .move ? targeting(event, policy: policy, over: desktop) : event
        }

        private mutating func targeting(_ event: DragHoverEvent, policy: DragMonitorPolicy, over environment: DragEnvironmentSnapshot) -> DragHoverEvent {
            let (cursor, desktop) = (event.cursor, environment.desktop)
            let displays = desktop.projection.displays
            let selected = displays.display(at: cursor, leaving: display?.id, moving: event.velocity)
            let precedence = selected.flatMap { display in desktop.dropZones[display.id] }
            let drop = precedence.flatMap { _ in environment.dropTarget(at: cursor, excluding: source.window.id, using: policy) }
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
                case (false, _, _, _), (true, nil, _, _), (true, _, nil, _), (true, _, _, nil): [end]
                }
            return ZoneLayout.Resolved.combinedZonesRect(across: selections.map { selection in (selection.zones, selection.indices) }).map { frame in ZonePreview(selections: selections, frame: frame)
            }
        }
    }

    private var drag: Drag?
    private var spanButtonHeld = false

    var button: MouseButton? { drag?.source.button }
    var pendingButton: MouseButton? { drag?.progress.press?.button }

    func restDeadline(policy: DragMonitorPolicy) -> Duration? {
        drag.flatMap { drag in drag.progress.isStarted && drag.estimator.velocity != .zero ? drag.latest.timestamp + policy.restTimeout : nil }
    }

    func capturesSpanButton(_ change: MouseButton.Change?, policy: DragMonitorPolicy) -> Bool {
        switch change {
        case .button(let pressed, .down): pressed == policy.spanButton && drag != nil && pressed != button
        case .button(let pressed, .dragged), .button(let pressed, .up): pressed == policy.spanButton && spanButtonHeld
        case .cancelled, nil: false
        }
    }

    mutating func advance(
        _ input: DragInput, policy: DragMonitorPolicy, over desktop: DragEnvironmentSnapshot, copying: () -> Data?
    ) -> (events: [DragHoverEvent], swallow: Bool, returned: TapReplay.Press?) {
        switch input {
        case .cancel(let tap, let returningClick): return finish(at: tap, over: desktop, returningClick: returningClick)
        case .refresh where drag.map({ drag in !desktop.retains(drag.source.target) }) == true: return finish(at: nil, over: desktop)
        case .refresh(let time):
            let sample = drag.flatMap { drag in
                drag.progress.isStarted ? Sample(cursor: drag.latest.cursor, timestamp: time ?? drag.latest.timestamp, flags: drag.latest.flags, spans: drag.latest.spans) : nil
            }
            return (sample.flatMap { sample in drag?.advance(to: sample, phase: .changed, policy: policy, over: desktop) } ?? [], false, nil)
        case .tap(let tap):
            switch tap.buttonChange {
            case .cancelled: return finish(at: tap, over: desktop, returningClick: false)
            case .button(let pressed, .down) where (drag == nil || pressed == button) && (pressed == .left || policy.bindings.contains { $0.button == pressed }):
                let cancelled = finish(at: tap, over: desktop)
                drag = policy.source(of: tap, pressing: pressed, over: desktop, copying: copying).map { source, press in
                    Drag(
                        source: source, stage: .pending(press), latest: Sample(cursor: tap.location, timestamp: tap.timestamp, flags: tap.flags, spans: false),
                        estimator: VelocityEstimator<CGPoint.AnimatableData>(.window(policy.speedWindow)))
                }
                return (cancelled.events, pendingButton != nil, cancelled.returned)
            case .button, nil: return follow(tap, policy: policy, over: desktop)
            }
        }
    }

    private mutating func follow(_ tap: TapEventSample, policy: DragMonitorPolicy, over desktop: DragEnvironmentSnapshot) -> (events: [DragHoverEvent], swallow: Bool, returned: TapReplay.Press?) {
        let (isModified, isStarted) = (drag?.source.isModifierDrag == true, drag?.progress.isStarted == true)
        let spans = capturesSpanButton(tap.buttonChange, policy: policy)
        let (phase, swallow): (GesturePhase?, Bool) =
            switch tap.buttonChange {
            case .button(let pressed, .dragged) where pressed == button: (.changed, isModified)
            case .button(let pressed, .up) where pressed == button: (.ended, isModified)
            case .button where spans: (isStarted ? .changed : nil, true)
            case nil where tap.kind == .flagsChanged && isStarted: (.changed, false)
            case .button, .cancelled, nil: (nil, false)
            }
        spanButtonHeld = spans ? tap.buttonChange != policy.spanButton.map { button in .button(button, .up) } : spanButtonHeld
        let sample = Sample(cursor: tap.location, timestamp: tap.timestamp, flags: tap.flags, spans: spanButtonHeld)
        let events = phase.flatMap { phase in drag?.advance(to: sample, phase: phase, policy: policy, over: desktop) } ?? []
        return phase == .ended ? finish(at: tap, over: desktop, ending: events) : (events, swallow, nil)
    }

    private mutating func finish(
        at tap: TapEventSample?, over desktop: DragEnvironmentSnapshot, ending terminal: [DragHoverEvent]? = nil, returningClick: Bool = true
    ) -> (events: [DragHoverEvent], swallow: Bool, returned: TapReplay.Press?) {
        spanButtonHeld = false
        let active = drag.take()
        let isReleased = active.map { drag in drag.source.isModifierDrag && tap?.buttonChange == .button(drag.source.button, .up) } == true
        switch active?.stage {
        case .started?:
            let events = terminal ?? active.map { drag in [DragHoverEvent(source: drag.source, cursor: drag.latest.cursor, phase: .cancelled, velocity: drag.estimator.velocity)] } ?? []
            return (events, isReleased, nil)
        case .pending(let press)?: return ([], isReleased, returningClick && desktop.retains(active?.source.target) ? press : nil)
        case nil: return ([], false, nil)
        }
    }
}
