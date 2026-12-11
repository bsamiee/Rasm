internal import Concurrency
public import CoreGraphics
package import Desktop
internal import Foundation
public import KeyLayout
internal import Synchronization
public import WindowLayout
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public enum DragKind: Equatable, Hashable, Sendable {
    case move
    case resize(edges: Set<LayoutEdge>)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct DragMonitorPolicy: Equatable, Sendable {
    public let snapPolicy: EdgeSnapPolicy
    public let enableEdgeSnap: Bool
    public let enableZoneSnap: Bool
    public let enableMultiZoneSpanning: Bool
    public let compoundAreas: [CompoundSnapArea]?
    public let titlebarHeight: CGFloat
    public let resizeEdgeTolerance: CGFloat
    public let dragThreshold: CGFloat
    public let moveModifier: Modifier?
    public let resizeModifier: Modifier?
    public let spanModifiers: ModifierMask
    public let spanButtonNumber: Int64

    public static let `default` = Self()

    public init(
        snapPolicy: EdgeSnapPolicy = .standard,
        enableEdgeSnap: Bool = true,
        enableZoneSnap: Bool = true,
        enableMultiZoneSpanning: Bool = false,
        compoundAreas: [CompoundSnapArea]? = nil,
        titlebarHeight: CGFloat = 50,
        resizeEdgeTolerance: CGFloat = 6,
        dragThreshold: CGFloat = 6,
        moveModifier: Modifier? = .option,
        resizeModifier: Modifier? = .command,
        spanModifiers: ModifierMask = [.shift, .control],
        spanButtonNumber: Int64 = 2,
    ) {
        self.snapPolicy = snapPolicy
        self.enableEdgeSnap = enableEdgeSnap
        self.enableZoneSnap = enableZoneSnap
        self.enableMultiZoneSpanning = enableMultiZoneSpanning
        self.compoundAreas = compoundAreas
        self.titlebarHeight = max(0, titlebarHeight)
        self.resizeEdgeTolerance = max(0, resizeEdgeTolerance)
        self.dragThreshold = max(0, dragThreshold)
        self.moveModifier = moveModifier
        self.resizeModifier = resizeModifier
        self.spanModifiers = spanModifiers
        self.spanButtonNumber = spanButtonNumber
    }

    package func classify(
        at cursor: CGPoint,
        in frame: CGRect,
        modifiers: ModifierMask,
    ) -> (kind: DragKind, isModifierDrag: Bool)? {
        let horizontal: LayoutEdge = cursor.x <= frame.midX ? .minX : .maxX
        let vertical: LayoutEdge = cursor.y <= frame.midY ? .minY : .maxY
        let distances = [
            (horizontal, min(abs(cursor.x - frame.minX), abs(cursor.x - frame.maxX))),
            (vertical, min(abs(cursor.y - frame.minY), abs(cursor.y - frame.maxY))),
        ]
        let edges = Set(distances.filter { distance in distance.1 <= resizeEdgeTolerance }.map(\.0))
        let moving = moveModifier.map { modifiers.contains(ModifierMask(modifiers: CollectionOfOne($0))) } ?? false
        let resizing = resizeModifier.map { modifiers.contains(ModifierMask(modifiers: CollectionOfOne($0))) } ?? false
        return switch (resizing, moving, edges.isEmpty, cursor.y - frame.minY <= titlebarHeight) {
            case (true, _, _, _): (.resize(edges: [horizontal, vertical]), true)
            case (false, true, _, _): (.move, true)
            case (false, false, false, _): (.resize(edges: edges), false)
            case (false, false, true, true): (.move, false)
            case (false, false, true, false): nil
        }
    }
}

public struct DragEnvironmentSnapshot: Equatable, Sendable {
    public let displays: [EdgeSnapState<UInt32>.DisplayTarget]
    public let zonesByDisplay: [UInt32: ZoneLayout]
    public let draggingWindowID: CGWindowID?
    public let draggingWindowFrame: CGRect?
    public let activeWindowFrame: CGRect?
    public let windows: [WindowRecord]
    public let prefersDropZones: Bool
    public let missionControlActive: Bool

    public init(
        displays: [EdgeSnapState<UInt32>.DisplayTarget],
        zonesByDisplay: [UInt32: ZoneLayout] = [:],
        draggingWindowID: CGWindowID? = nil,
        activeWindowFrame: CGRect? = nil,
        draggingWindowFrame: CGRect? = nil,
        windows: [WindowRecord] = [],
        prefersDropZones: Bool = false,
        missionControlActive: Bool = false,
    ) {
        self.displays = displays
        self.zonesByDisplay = zonesByDisplay
        self.draggingWindowID = draggingWindowID
        self.draggingWindowFrame = draggingWindowFrame
        self.activeWindowFrame = activeWindowFrame
        self.windows = windows
        self.prefersDropZones = prefersDropZones
        self.missionControlActive = missionControlActive
    }

    fileprivate func window(at cursor: CGPoint, tolerance: CGFloat) -> (id: CGWindowID, frame: CGRect)? {
        if let id = draggingWindowID,
            let frame = draggingWindowFrame ?? windows.first(where: { window in window.id == id })?.bounds,
            frame.insetBy(dx: -tolerance, dy: -tolerance).contains(cursor)
        {
            return (id, frame)
        }
        return windows.first { window in window.bounds.insetBy(dx: -tolerance, dy: -tolerance).contains(cursor) }.map { window in (window.id, window.bounds) }
    }
}

public struct DragSample: Equatable, Sendable {
    public let phase: InputTriggerPhase
    public let cursor: CGPoint
    public let timestampSeconds: Double
    public let environment: DragEnvironmentSnapshot
    public let dragKind: DragKind
    public let modifierMask: ModifierMask
    public let multiZoneSpanningRequested: Bool
    public let preferDropZones: Bool
    public let isModifierDrag: Bool

    public var modifiers: Set<Modifier> { modifierMask.modifiers }

    public init(
        phase: InputTriggerPhase,
        cursor: CGPoint,
        timestampSeconds: Double,
        environment: DragEnvironmentSnapshot,
        dragKind: DragKind = .move,
        modifiers: Set<Modifier> = [],
        multiZoneSpanningRequested: Bool = false,
        preferDropZones: Bool = false,
        isModifierDrag: Bool = false,
    ) {
        self.init(
            phase: phase,
            cursor: cursor,
            timestampSeconds: timestampSeconds,
            environment: environment,
            modifierMask: ModifierMask(modifiers: modifiers),
            dragKind: dragKind,
            multiZoneSpanningRequested: multiZoneSpanningRequested,
            preferDropZones: preferDropZones,
            isModifierDrag: isModifierDrag,
        )
    }

    public init(
        phase: InputTriggerPhase,
        cursor: CGPoint,
        timestampSeconds: Double,
        environment: DragEnvironmentSnapshot,
        modifierMask: ModifierMask,
        dragKind: DragKind = .move,
        multiZoneSpanningRequested: Bool = false,
        preferDropZones: Bool = false,
        isModifierDrag: Bool = false,
    ) {
        self.phase = phase
        self.cursor = cursor
        self.timestampSeconds = timestampSeconds
        self.environment = environment
        self.dragKind = dragKind
        self.modifierMask = modifierMask
        self.multiZoneSpanningRequested = multiZoneSpanningRequested
        self.preferDropZones = preferDropZones
        self.isModifierDrag = isModifierDrag
    }
}

public struct DragSessionState: Equatable, Sendable {
    // --- [STATE]

    private struct Anchor: Equatable, Sendable {
        let displayID: UInt32
        let index: Int
    }

    private struct Active: Equatable, Sendable {
        let windowID: CGWindowID?
        let kind: DragKind
        let origin: CGPoint
        let isModifierDrag: Bool
        var cursor: CGPoint
        var timestamp: Double
        var snap: EdgeSnapState<UInt32>?
        var anchor: Anchor?
        var dropZone: DropZone?
    }

    private var active: Active?

    public var isDragging: Bool { active != nil }
    public var lastDropZone: DropZone? { active?.dropZone }

    public init() {}

    // --- [TRANSITIONS]

    public mutating func step(_ sample: DragSample, policy: DragMonitorPolicy) -> DragHoverEvent? {
        let phase: InputTriggerPhase = sample.environment.missionControlActive ? .cancelled : sample.phase
        let session: Active? =
            switch phase {
                case .began:
                    Active(
                        windowID: sample.environment.draggingWindowID,
                        kind: sample.dragKind,
                        origin: sample.cursor,
                        isModifierDrag: sample.isModifierDrag,
                        cursor: sample.cursor,
                        timestamp: sample.timestampSeconds,
                    )
                case .changed, .ended, .cancelled:
                    active
            }
        guard var session else { return nil }
        let elapsed = sample.timestampSeconds - session.timestamp
        let velocity =
            if elapsed > 0 {
                CGVector(
                    dx: (sample.cursor.x - session.cursor.x) / elapsed,
                    dy: (sample.cursor.y - session.cursor.y) / elapsed,
                )
            } else {
                CGVector.zero
            }
        let spanning = policy.enableMultiZoneSpanning || sample.multiZoneSpanningRequested || !policy.spanModifiers.isDisjoint(with: sample.modifierMask)
        let targets =
            if phase == .cancelled {
                (snap: nil as EdgeSnapState<UInt32>?, zone: nil as ZonePreview?, drop: nil as DropZone?, anchor: nil as Anchor?)
            } else {
                evaluateTargets(for: sample, session: session, velocity: velocity, spanning: spanning, policy: policy)
            }
        session.cursor = sample.cursor
        session.timestamp = sample.timestampSeconds
        session.snap = targets.snap
        session.anchor = targets.anchor
        session.dropZone = targets.drop
        active =
            switch phase {
                case .began, .changed: session
                case .ended, .cancelled: nil
            }
        return DragHoverEvent(
            windowID: session.windowID,
            cursor: sample.cursor,
            phase: phase,
            velocity: velocity,
            modifiers: sample.modifiers,
            dragKind: session.kind,
            deltaFromOrigin: CGVector(dx: sample.cursor.x - session.origin.x, dy: sample.cursor.y - session.origin.y),
            isModifierDrag: session.isModifierDrag,
            multiZoneSpanningRequested: spanning,
            snapPreview: targets.snap,
            zonePreview: targets.zone,
            dropZone: targets.drop,
        )
    }

    // --- [TARGETS]

    private func evaluateTargets(
        for sample: DragSample,
        session: Active,
        velocity: CGVector,
        spanning: Bool,
        policy: DragMonitorPolicy,
    ) -> (snap: EdgeSnapState<UInt32>?, zone: ZonePreview?, drop: DropZone?, anchor: Anchor?) {
        guard case .move = session.kind,
            let target = sample.environment.displays.first(where: { display in display.bounds.contains(sample.cursor) })
        else { return (nil, nil, nil, session.anchor) }

        let dropFrame =
            sample.environment.windows.first { window in
                window.id != session.windowID && window.bounds.contains(sample.cursor)
            }?.bounds ?? sample.environment.activeWindowFrame
        let dropZone =
            if sample.preferDropZones || sample.environment.prefersDropZones,
                let frame = dropFrame, frame.contains(sample.cursor)
            {
                TilingWorkspace<CGWindowID>.dropZone(at: sample.cursor, in: frame)
            } else {
                nil as DropZone?
            }
        if sample.environment.prefersDropZones, dropZone != nil {
            return (nil, nil, dropZone, session.anchor)
        }
        let layout = policy.enableZoneSnap ? sample.environment.zonesByDisplay[target.displayID] : nil
        let hoveredIndex = layout?.selectZone(at: sample.cursor, in: target.usableBounds)
        let anchor = session.anchor ?? hoveredIndex.map { Anchor(displayID: target.displayID, index: $0) }
        let zone = layout.flatMap { layout in
            hoveredIndex.flatMap { index in
                resolveZonePreview(
                    layout: layout,
                    hoveredIndex: index,
                    target: target,
                    anchor: spanning ? anchor : nil,
                    environment: sample.environment,
                )
            }
        }
        let snap =
            if policy.enableEdgeSnap {
                EdgeSnapState.resolve(
                    cursor: sample.cursor,
                    on: target,
                    velocity: velocity,
                    otherDisplays: sample.environment.displays.filter { display in display.displayID != target.displayID },
                    compoundAreas: policy.compoundAreas,
                    previous: session.snap,
                    policy: policy.snapPolicy,
                )
            } else {
                nil as EdgeSnapState<UInt32>?
            }
        return (snap, zone, dropZone, anchor)
    }

    private func resolveZonePreview(
        layout: ZoneLayout,
        hoveredIndex: Int,
        target: EdgeSnapState<UInt32>.DisplayTarget,
        anchor: Anchor?,
        environment: DragEnvironmentSnapshot,
    ) -> ZonePreview? {
        if let anchor, anchor.displayID != target.displayID,
            let anchorLayout = environment.zonesByDisplay[anchor.displayID],
            let anchorDisplay = environment.displays.first(where: { display in display.displayID == anchor.displayID }),
            let frame = ZoneLayout.combinedZonesRect(across: [
                (layout: anchorLayout, bounds: anchorDisplay.usableBounds, indices: [anchor.index]),
                (layout: layout, bounds: target.usableBounds, indices: [hoveredIndex]),
            ])
        {
            return ZonePreview(layoutID: layout.id, zoneIndices: [anchor.index, hoveredIndex], frame: frame)
        }
        let indices =
            anchor.map { anchor in layout.combinedZoneRange(from: anchor.index, to: hoveredIndex, in: target.usableBounds) } ?? [hoveredIndex]
        return layout.combinedZonesRect(indices, in: target.usableBounds).map { frame in
            ZonePreview(layoutID: layout.id, zoneIndices: indices, frame: frame)
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class DragMonitor: Sendable {
    // --- [TYPES]

    private struct PointerDrag: Sendable {
        let origin: TapEventSample
        let windowID: CGWindowID
        let frame: CGRect
        let kind: DragKind
        let isModifierDrag: Bool
        var environment: DragEnvironmentSnapshot
        var latest: TapEventSample
        var spanButtonHeld = false

        func sample(_ tap: TapEventSample, phase: InputTriggerPhase) -> DragSample {
            let duration = tap.timestamp.components
            return DragSample(
                phase: phase,
                cursor: tap.location,
                timestampSeconds: Double(duration.seconds) + Double(duration.attoseconds) * 1e-18,
                environment: DragEnvironmentSnapshot(
                    displays: environment.displays,
                    zonesByDisplay: environment.zonesByDisplay,
                    draggingWindowID: windowID,
                    activeWindowFrame: environment.activeWindowFrame,
                    draggingWindowFrame: frame,
                    windows: environment.windows,
                    prefersDropZones: environment.prefersDropZones,
                    missionControlActive: environment.missionControlActive,
                ),
                modifierMask: tap.modifierMask,
                dragKind: kind,
                multiZoneSpanningRequested: spanButtonHeld,
                preferDropZones: environment.prefersDropZones,
                isModifierDrag: isModifierDrag,
            )
        }
    }

    private struct MonitorState: Sendable {
        var session = DragSessionState()
        var pointer: PointerDrag?
        var missionControlActive = false
        var spanButtonCaptured = false
    }

    // --- [PROPERTIES]

    public let policy: DragMonitorPolicy
    public let latestSamples = LatestSampleMailbox<DragSample>()
    private let snapshotProvider: @Sendable (CGPoint) -> DragEnvironmentSnapshot
    private let state = Mutex(MonitorState())
    private let broadcaster = Broadcast<InputEvent>()

    // --- [INITIALIZATION]

    public convenience init(catalog: WindowCatalog, policy: DragMonitorPolicy = .default) {
        self.init(snapshotProvider: Self.liveEnvironment(catalog: catalog), policy: policy)
    }

    package init(snapshotProvider: @escaping @Sendable (CGPoint) -> DragEnvironmentSnapshot, policy: DragMonitorPolicy = .default) {
        self.policy = policy
        self.snapshotProvider = snapshotProvider
    }

    package static func liveEnvironment(
        catalog: WindowCatalog,
        workAreasProvider: (@Sendable () -> [Display.WorkArea])? = nil,
        zonesProvider: @escaping @Sendable () -> [UInt32: ZoneLayout] = { [:] },
    ) -> @Sendable (CGPoint) -> DragEnvironmentSnapshot {
        { cursor in
            let displayTargets: [EdgeSnapState<UInt32>.DisplayTarget] =
                if let areas = workAreasProvider?(), !areas.isEmpty {
                    areas.map { area in .init(displayID: area.id, bounds: area.bounds, usableBounds: area.usableBounds) }
                } else {
                    ((try? Display.active()) ?? []).map { display in .init(displayID: display.id, bounds: display.bounds, usableBounds: display.bounds) }
                }
            let windows = catalog.windows(matching: .standard)
            let dragging = windows.first { window in window.bounds.contains(cursor) }
            return DragEnvironmentSnapshot(
                displays: displayTargets,
                zonesByDisplay: zonesProvider(),
                draggingWindowID: dragging?.id,
                draggingWindowFrame: dragging?.bounds,
                windows: windows,
            )
        }
    }

    // --- [ENVIRONMENT]

    public func refreshEnvironment() {
        guard let pointer = state.withLock({ current in current.pointer }) else { return }
        let snapshot = snapshotProvider(pointer.latest.location)
        state.withLock { current in
            guard current.pointer?.origin == pointer.origin else { return }
            current.pointer?.environment = snapshot
        }
        if snapshot.missionControlActive {
            cancel()
        }
    }

    public func setMissionControlActive(_ active: Bool) {
        state.withLock { current in current.missionControlActive = active }
        if active { cancel() }
    }

    package func capturesSpanButton(_ sample: TapEventSample) -> Bool {
        sample.buttonNumber == policy.spanButtonNumber
            && state.withLock { current in
                switch sample.kind {
                    case .otherMouseDown: current.pointer != nil
                    case .otherMouseDragged, .otherMouseUp: current.spanButtonCaptured
                    default: false
                }
            }
    }

    package func cancel() {
        let event = state.withLock { current -> DragHoverEvent? in
            guard let pointer = current.pointer.take() else { return nil }
            return current.session.step(pointer.sample(pointer.latest, phase: .cancelled), policy: policy)
        }
        if let event { broadcaster.yield(.dragHover(event)) }
    }

    // --- [PROCESSING]

    @discardableResult
    public func handleTapSample(_ sample: TapEventSample) -> DragHoverEvent? {
        routeTapSample(sample).event
    }

    package func routeTapSample(_ sample: TapEventSample) -> (event: DragHoverEvent?, swallow: Bool) {
        let snapshot: DragEnvironmentSnapshot? =
            if sample.kind == .leftMouseDown, !state.withLock({ current in current.missionControlActive }) {
                snapshotProvider(sample.location)
            } else {
                nil
            }
        let transition = state.withLock { current -> (samples: [DragSample], events: [DragHoverEvent], swallow: Bool) in
            let (samples, swallow) = Self.route(sample, snapshot: snapshot, state: &current, policy: policy)
            let events = samples.compactMap { current.session.step($0, policy: policy) }
            return (samples, events, swallow)
        }
        _ = transition.samples.last.map(latestSamples.post)
        transition.events.map(InputEvent.dragHover).forEach(broadcaster.yield)
        return (transition.events.last, transition.swallow)
    }

    private static func route(
        _ sample: TapEventSample,
        snapshot: DragEnvironmentSnapshot?,
        state current: inout MonitorState,
        policy: DragMonitorPolicy,
    ) -> (samples: [DragSample], swallow: Bool) {
        guard !current.missionControlActive else { return ([], false) }
        switch sample.kind {
            case .leftMouseDown:
                guard let snapshot, !snapshot.missionControlActive,
                    let window = snapshot.window(at: sample.location, tolerance: policy.resizeEdgeTolerance),
                    let classification = policy.classify(at: sample.location, in: window.frame, modifiers: sample.modifierMask)
                else { return ([], false) }
                current.pointer = PointerDrag(
                    origin: sample,
                    windowID: window.id,
                    frame: window.frame,
                    kind: classification.kind,
                    isModifierDrag: classification.isModifierDrag,
                    environment: snapshot,
                    latest: sample,
                )
                return ([], classification.isModifierDrag)

            case .leftMouseDragged:
                guard var pointer = current.pointer else { return ([], false) }
                let distance = hypot(sample.location.x - pointer.origin.location.x, sample.location.y - pointer.origin.location.y)
                pointer.latest = sample
                current.pointer = pointer
                guard current.session.isDragging || distance >= policy.dragThreshold else {
                    return ([], pointer.isModifierDrag)
                }
                let begin = current.session.isDragging ? [] : [pointer.sample(pointer.origin, phase: .began)]
                return (begin + [pointer.sample(sample, phase: .changed)], pointer.isModifierDrag)

            case .leftMouseUp:
                guard let pointer = current.pointer.take() else { return ([], false) }
                let ended = current.session.isDragging ? [pointer.sample(sample, phase: .ended)] : []
                return (ended, pointer.isModifierDrag)

            case .flagsChanged:
                guard var pointer = current.pointer else { return ([], false) }
                pointer.latest = sample
                current.pointer = pointer
                let changed = current.session.isDragging ? [pointer.sample(sample, phase: .changed)] : []
                return (changed, false)

            case .otherMouseDown, .otherMouseDragged, .otherMouseUp:
                guard sample.buttonNumber == policy.spanButtonNumber,
                    current.pointer != nil || current.spanButtonCaptured
                else { return ([], false) }
                current.spanButtonCaptured = sample.kind != .otherMouseUp
                current.pointer?.spanButtonHeld = current.spanButtonCaptured
                guard var pointer = current.pointer else { return ([], true) }
                pointer.latest = sample
                current.pointer = pointer
                let changed = current.session.isDragging ? [pointer.sample(sample, phase: .changed)] : []
                return (changed, true)

            case .keyDown, .keyUp, .mouseMoved, .systemGesture, .tapDisabledByTimeout, .tapDisabledByUserInput:
                return ([], false)
        }
    }

    @discardableResult
    public func process(_ sample: DragSample) -> DragHoverEvent? {
        latestSamples.post(sample)
        let event = state.withLock { current in current.session.step(sample, policy: policy) }
        if let event { broadcaster.yield(.dragHover(event)) }
        return event
    }

    public var isDragging: Bool { state.withLock { current in current.session.isDragging } }

    public func currentDropZone() -> DropZone? {
        state.withLock { current in current.session.lastDropZone }
    }

    public func events() -> AsyncStream<InputEvent> {
        broadcaster.stream()
    }
}
