public import CoreGraphics
package import Desktop
internal import Foundation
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

    public static let `default` = Self()

    public init(
        snapPolicy: EdgeSnapPolicy = .standard,
        enableEdgeSnap: Bool = true,
        enableZoneSnap: Bool = true,
        enableMultiZoneSpanning: Bool = false,
        compoundAreas: [CompoundSnapArea]? = nil,
    ) {
        self.snapPolicy = snapPolicy
        self.enableEdgeSnap = enableEdgeSnap
        self.enableZoneSnap = enableZoneSnap
        self.enableMultiZoneSpanning = enableMultiZoneSpanning
        self.compoundAreas = compoundAreas
    }
}

public struct DragEnvironmentSnapshot: Equatable, Sendable {
    public let displays: [EdgeSnapState<DisplayID>.DisplayTarget]
    public let zonesByDisplay: [DisplayID: ZoneLayout]
    public let draggingWindowID: CGWindowID?
    public let activeWindowFrame: CGRect?

    public init(
        displays: [EdgeSnapState<DisplayID>.DisplayTarget],
        zonesByDisplay: [DisplayID: ZoneLayout] = [:],
        draggingWindowID: CGWindowID? = nil,
        activeWindowFrame: CGRect? = nil,
    ) {
        self.displays = displays
        self.zonesByDisplay = zonesByDisplay
        self.draggingWindowID = draggingWindowID
        self.activeWindowFrame = activeWindowFrame
    }
}

public struct DragSample: Equatable, Sendable {
    public let phase: InputTriggerPhase
    public let cursor: CGPoint
    public let timestampSeconds: Double
    public let environment: DragEnvironmentSnapshot
    public let dragKind: DragKind
    public let multiZoneSpanningRequested: Bool
    public let preferDropZones: Bool

    public init(
        phase: InputTriggerPhase,
        cursor: CGPoint,
        timestampSeconds: Double,
        environment: DragEnvironmentSnapshot,
        dragKind: DragKind = .move,
        multiZoneSpanningRequested: Bool = false,
        preferDropZones: Bool = false,
    ) {
        self.phase = phase
        self.cursor = cursor
        self.timestampSeconds = timestampSeconds
        self.environment = environment
        self.dragKind = dragKind
        self.multiZoneSpanningRequested = multiZoneSpanningRequested
        self.preferDropZones = preferDropZones
    }
}

public struct DragSessionState: Equatable, Sendable {
    public var isDragging = false
    public var draggedWindowID: CGWindowID?
    public var dragKind: DragKind = .move
    public var lastCursor: CGPoint?
    public var lastTimestampSeconds: Double?
    public var lastEdgeSnap: EdgeSnapState<DisplayID>?
    public var lastZonePreview: ZonePreview?
    public var anchorZoneIndex: Int?
    public var lastDropZone: DropZone?

    public init() {}

    public mutating func step(_ sample: DragSample, policy: DragMonitorPolicy) -> DragHoverEvent? {
        switch sample.phase {
            case .began:
                isDragging = true
                draggedWindowID = sample.environment.draggingWindowID
                dragKind = sample.dragKind
                lastCursor = sample.cursor
                lastTimestampSeconds = sample.timestampSeconds
                anchorZoneIndex = nil
                let targets = evaluateTargets(for: sample, velocity: .zero, policy: policy)
                lastEdgeSnap = targets.snap
                lastZonePreview = targets.zone
                lastDropZone = targets.dropZone
                anchorZoneIndex = targets.zone?.zoneIndices.first
                return makeHoverEvent(sample: sample, phase: .began, velocity: .zero, targets: targets)

            case .changed:
                guard isDragging else { return nil }
                let velocity = computeVelocity(to: sample.cursor, at: sample.timestampSeconds)
                lastCursor = sample.cursor
                lastTimestampSeconds = sample.timestampSeconds
                if draggedWindowID == nil {
                    draggedWindowID = sample.environment.draggingWindowID
                }
                let targets = evaluateTargets(for: sample, velocity: velocity, policy: policy)
                lastEdgeSnap = targets.snap
                lastZonePreview = targets.zone
                lastDropZone = targets.dropZone
                if anchorZoneIndex == nil {
                    anchorZoneIndex = targets.zone?.zoneIndices.first
                }
                return makeHoverEvent(sample: sample, phase: .changed, velocity: velocity, targets: targets)

            case .ended, .cancelled:
                guard isDragging else { return nil }
                let velocity = computeVelocity(to: sample.cursor, at: sample.timestampSeconds)
                let targets =
                    if sample.phase == .ended {
                        evaluateTargets(for: sample, velocity: velocity, policy: policy)
                    } else {
                        (snap: nil as EdgeSnapState<DisplayID>?, zone: nil as ZonePreview?, dropZone: nil as DropZone?)
                    }
                let event = makeHoverEvent(sample: sample, phase: sample.phase, velocity: velocity, targets: targets)
                self = Self()
                return event
        }
    }

    private func makeHoverEvent(
        sample: DragSample,
        phase: InputTriggerPhase,
        velocity: CGVector,
        targets: (snap: EdgeSnapState<DisplayID>?, zone: ZonePreview?, dropZone: DropZone?),
    ) -> DragHoverEvent {
        DragHoverEvent(
            windowID: draggedWindowID,
            cursor: sample.cursor,
            phase: phase,
            velocity: velocity,
            snapPreview: targets.snap,
            zonePreview: targets.zone,
            dropZone: targets.dropZone,
        )
    }

    private func computeVelocity(to cursor: CGPoint, at timestampSeconds: Double) -> CGVector {
        guard let prevCursor = lastCursor, let prevTime = lastTimestampSeconds else { return .zero }
        let dt = timestampSeconds - prevTime
        guard dt > 1e-4 else { return .zero }
        return CGVector(dx: (cursor.x - prevCursor.x) / dt, dy: (cursor.y - prevCursor.y) / dt)
    }

    private func evaluateTargets(
        for sample: DragSample,
        velocity: CGVector,
        policy: DragMonitorPolicy,
    ) -> (snap: EdgeSnapState<DisplayID>?, zone: ZonePreview?, dropZone: DropZone?) {
        guard case .move = sample.dragKind else {
            return (nil, nil, nil)
        }
        guard let target = sample.environment.displays.first(where: { display in display.bounds.contains(sample.cursor) }) else {
            return (nil, nil, nil)
        }
        let others = sample.environment.displays.filter { display in display.displayID != target.displayID }

        let zone: ZonePreview? =
            if policy.enableZoneSnap, let layout = sample.environment.zonesByDisplay[target.displayID],
                let hoveredIndex = layout.selectZone(at: sample.cursor, in: target.usableBounds)
            {
                resolveZonePreview(
                    layout: layout,
                    hoveredIndex: hoveredIndex,
                    bounds: target.usableBounds,
                    spanning: sample.multiZoneSpanningRequested || policy.enableMultiZoneSpanning,
                )
            } else {
                nil
            }

        let snap: EdgeSnapState<DisplayID>? =
            if policy.enableEdgeSnap {
                EdgeSnapState.resolve(
                    cursor: sample.cursor,
                    on: target,
                    velocity: velocity,
                    otherDisplays: others,
                    compoundAreas: policy.compoundAreas,
                    previous: lastEdgeSnap,
                    policy: policy.snapPolicy,
                )
            } else {
                nil
            }

        let dropZone: DropZone? =
            if sample.preferDropZones, let activeFrame = sample.environment.activeWindowFrame, activeFrame.contains(sample.cursor) {
                TilingWorkspace<CGWindowID>.dropZone(at: sample.cursor, in: activeFrame)
            } else {
                nil
            }

        return (snap, zone, dropZone)
    }

    private func resolveZonePreview(
        layout: ZoneLayout,
        hoveredIndex: Int,
        bounds: CGRect,
        spanning: Bool,
    ) -> ZonePreview? {
        let indices: [Int] =
            if spanning, let anchor = anchorZoneIndex {
                layout.combinedZoneRange(from: anchor, to: hoveredIndex, in: bounds)
            } else {
                [hoveredIndex]
            }
        guard let frame = layout.combinedZonesRect(indices, in: bounds) else { return nil }
        return ZonePreview(layoutID: layout.id, zoneIndices: indices, frame: frame)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class DragMonitor: Sendable {
    // --- [TYPES]

    package typealias EnvironmentSnapshotProvider = @Sendable (CGPoint) -> DragEnvironmentSnapshot

    private struct MonitorState: Sendable {
        var session = DragSessionState()
    }

    // --- [PROPERTIES]

    public let policy: DragMonitorPolicy
    public let latestSamples = LatestSampleMailbox<DragSample>()
    private let snapshotProvider: EnvironmentSnapshotProvider
    private let state = Mutex(MonitorState())
    private let broadcaster = InputEventBroadcaster()

    // --- [INITIALIZATION]

    public convenience init(catalog: WindowCatalog, policy: DragMonitorPolicy = .default) {
        self.init(
            snapshotProvider: Self.liveEnvironment(catalog: catalog),
            policy: policy,
        )
    }

    package init(snapshotProvider: @escaping EnvironmentSnapshotProvider, policy: DragMonitorPolicy = .default) {
        self.policy = policy
        self.snapshotProvider = snapshotProvider
    }

    package static func liveEnvironment(
        catalog: WindowCatalog,
        workAreasProvider: (@Sendable () -> [Display.WorkArea])? = nil,
        zonesProvider: @escaping @Sendable () -> [DisplayID: ZoneLayout] = { [:] },
    ) -> EnvironmentSnapshotProvider {
        { cursor in
            let displays: [EdgeSnapState<DisplayID>.DisplayTarget] =
                if let areas = workAreasProvider?(), !areas.isEmpty {
                    areas.map { area in
                        EdgeSnapState<DisplayID>.DisplayTarget(
                            displayID: area.id,
                            bounds: area.bounds,
                            usableBounds: area.usableBounds,
                        )
                    }
                } else {
                    ((try? Display.active()) ?? []).map { display in
                        EdgeSnapState<DisplayID>.DisplayTarget(
                            displayID: display.id,
                            bounds: display.bounds,
                            usableBounds: display.bounds,
                        )
                    }
                }
            let draggingWindow =
                catalog.allWindows(options: [.spaces]).first { window in
                    window.level == DesktopCursor.draggingWindowLevel && window.alpha > 0 && !window.bounds.isEmpty
                }?.id ?? catalog.window(at: cursor)?.id
            return DragEnvironmentSnapshot(
                displays: displays,
                zonesByDisplay: zonesProvider(),
                draggingWindowID: draggingWindow,
            )
        }
    }

    // --- [PROCESSING]

    @discardableResult
    public func handleTapSample(_ sample: TapEventSample) -> DragHoverEvent? {
        let phase: InputTriggerPhase? =
            switch sample.kind {
                case .leftMouseDown: .began
                case .leftMouseDragged: .changed
                case .leftMouseUp: .ended
                default: nil
            }
        guard let phase else { return nil }
        let seconds = Double(sample.timestamp.components.seconds) + Double(sample.timestamp.components.attoseconds) * 1e-18
        let environment = snapshotProvider(sample.location)
        return process(DragSample(phase: phase, cursor: sample.location, timestampSeconds: seconds, environment: environment))
    }

    @discardableResult
    public func process(_ sample: DragSample) -> DragHoverEvent? {
        latestSamples.post(sample)
        let policy = policy
        let event = state.withLock { current in
            current.session.step(sample, policy: policy)
        }
        guard let event else { return nil }
        broadcaster.yield(.dragHover(event))
        return event
    }

    public func currentDropZone() -> DropZone? {
        state.withLock { current in current.session.lastDropZone }
    }

    public func events() -> AsyncStream<InputEvent> {
        broadcaster.events()
    }
}
