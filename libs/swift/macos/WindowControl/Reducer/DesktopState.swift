public import CasePaths
public import CoreGraphics
internal import Encoding
public import Foundation
public import KeyLayout
public import Tagged
public import WindowLayout
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public enum LayoutMode: String, Hashable, Codable, Sendable, CaseIterable {
    case float
    case bsp
    case dwindle
    case containers
    case strip
}

public enum VirtualWorkspace: Sendable {}

@TaggedCodable public enum WindowTarget: Equatable, Hashable, Sendable {
    case focused
    case window(id: WindowSnapshot.ID)
    case frontmost
    case underCursor(point: CGPoint)
    case application(bundleID: String)
}

@CasePathable public enum InteractionMode: Equatable, Sendable {
    case idle
    case radial(RadialState)
    case dragging(DragSession)
    case switcher(SwitcherState<WindowSnapshot.ID>)
    case zoneEditing(ZoneEditState)

    public var wireName: String {
        switch self {
        case .idle: "idle"
        case .radial: "radial"
        case .dragging: "dragging"
        case .switcher: "switcher"
        case .zoneEditing: "zoneEditing"
        }
    }

    public var isModal: Bool {
        switch self {
        case .switcher, .zoneEditing: true
        case .idle, .radial, .dragging: false
        }
    }
}

public enum GestureBinding: Hashable, Codable, Sendable {
    public enum Action: Hashable, Codable, Sendable {
        case execute(WindowCommand)
        case stripViewport(fallback: WindowCommand?)
    }

    case swipe(direction: DisplayDirection, fingerCount: Int)
    case pinchIn(fingerCount: Int)
    case pinchOut(fingerCount: Int)
    case rotateClockwise(fingerCount: Int)
    case rotateCounterclockwise(fingerCount: Int)

    init?(_ kind: TrackpadGestureEvent.Kind) {
        switch kind {
        case .swipe(let direction, let fingers): self = .swipe(direction: direction, fingerCount: fingers)
        case .pinch(let scale, let fingers) where scale < 1: self = .pinchIn(fingerCount: fingers)
        case .pinch(let scale, let fingers) where scale > 1: self = .pinchOut(fingerCount: fingers)
        case .rotation(let angle, let fingers) where angle < 0: self = .rotateClockwise(fingerCount: fingers)
        case .rotation(let angle, let fingers) where angle > 0: self = .rotateCounterclockwise(fingerCount: fingers)
        case .pinch, .rotation: return nil
        }
    }
}

@CasePathable public enum DesktopEvent: Equatable, Sendable {
    case execute(command: WindowCommand, target: WindowTarget = .focused, shiftHeld: Bool = false)
    case input(InputEvent)
    case windowServer(WindowServerEvent)
    case windowObserved(WindowSnapshot)
    case focusObserved(WindowSnapshot.ID?)
    case displaysChanged(displays: [DisplayFrame], activeDisplayID: DisplayFrame.ID?, spacesByDisplay: [UUID: Tagged<Space, UInt64>])
    case radialMoved(pointer: CGPoint)
    case radialMultitouch(delta: CGVector, magnification: Double)
    case radialCycleAdvance
    case radialCommit
    case radialCancel
    case dragUpdated(event: DragHoverEvent, modifiers: Set<Modifier>)
    case cooperativeResize(windowID: WindowSnapshot.ID, proposedFrame: CGRect)
    case switcherOpen(slot: Int)
    case switcherQueryChanged(String)
    case switcherSelect(WindowSnapshot.ID)
    case switcherCommit
    case switcherCancel
    case stripCentered(columnID: UUID)
    case zoneQuickSwitch(hotkey: Int, displayID: DisplayFrame.ID?)
    case zoneAssignLayout(layout: ZoneLayout, surface: ZoneSurfaceKey)
    case zoneEditBegin(surface: ZoneSurfaceKey)
    case zoneEditUpdate(layout: ZoneLayout, selectedIndices: Set<Int>)
    case zoneEditCommit
    case zoneEditCancel
    case zoneCycleTab(surface: ZoneSurfaceKey, zoneIndex: Int, forward: Bool)
    case stashHover(cursor: CGPoint, at: Duration)
    case stashRevealDue(windowID: WindowSnapshot.ID)
    case stashDrop(windowID: WindowSnapshot.ID, ontoWindowID: WindowSnapshot.ID)
    case applicationActivated(pid: pid_t, bundleID: String?)
    case workspaceLayoutCapture(name: String, id: UUID = UUID())
    case workspaceLayoutApply(id: UUID)
    case workspaceLayoutSave(WorkspaceLayoutSnapshot)
    case workspaceLayoutDelete(id: UUID)
    case virtualWorkspaceSwitch(slot: Tagged<VirtualWorkspace, Int>)
    case toggleScratchpad(name: String)
    case setSpaceLayoutMode(spaceID: Tagged<Space, UInt64>, mode: LayoutMode)
    case shutdown
}

@CasePathable public enum DesktopEffect: Equatable, Sendable {
    case writeFrames([FrameWriteRequest])
    case focusWindow(windowID: WindowSnapshot.ID, pid: pid_t, sameAppHandoff: Bool)
    case warpCursor(CGPoint)
    case setWindowAlpha(windowID: WindowSnapshot.ID, alpha: Float)
    case setWindowTransform(windowID: WindowSnapshot.ID, transform: CGAffineTransform)
    case performSystemCommand(windowID: WindowSnapshot.ID, pid: pid_t, bundleID: String, command: SystemWindowCommand)
    case parkWindow(windowID: WindowSnapshot.ID, pid: pid_t, originalFrame: CGRect, displayBounds: CGRect, currentSpaceID: Tagged<Space, UInt64>?)
    case unparkWindow(windowID: WindowSnapshot.ID, pid: pid_t, targetSpaceID: Tagged<Space, UInt64>?)
    case switchNativeSpace(NativeSpaceTarget)
    case presentRadialMenu(state: RadialState, pointer: CGPoint, displayBounds: CGRect, isCenterSelected: Bool)
    case hideRadialMenu
    case presentZonePreview(snapshot: ZonePreviewSnapshot, cursor: CGPoint?)
    case hideZonePreview
    case presentFocusBorder(FocusBorderTarget)
    case hideFocusBorder
    case presentStripEdgePeeks(workspace: StripWorkspace<WindowSnapshot.ID>, displayBounds: CGRect, otherDisplayBounds: [CGRect], gap: Double)
    case hideStripEdgePeeks
    case presentSwitcher(SwitcherState<WindowSnapshot.ID>)
    case hideSwitcher
    case presentZoneEditor(ZoneEditState)
    case hideZoneEditor
    case flashToast(title: String, subtitle: String?, displayID: DisplayFrame.ID?, duration: Duration)
    case launchTarget(target: WorkspaceLaunchTarget, bundleID: String)
    case persistWorkspaceLayout(WorkspaceLayoutSnapshot)
    case deleteWorkspaceLayout(id: UUID)
    case syncWindowNotifications([WindowSnapshot.ID])
    case scheduleStashReveal(windowID: WindowSnapshot.ID, delay: Duration)
    case cancelStashReveal(windowID: WindowSnapshot.ID)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct WindowSnapshot: Identifiable, Equatable, Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let id: Tagged<Self, CGWindowID>
    public let pid: pid_t
    public let bundleID: String
    public let appName: String
    public var title: String
    public var role: String?
    public var subrole: String?
    public var frame: CGRect
    public var displayID: DisplayFrame.ID
    public var spaceID: Tagged<Space, UInt64>
    public var cornerRadii: BezelRadii
    public var isMinimized: Bool
    public var isHidden: Bool
    public var isFullscreen: Bool
    public var isSticky: Bool
    public var opacity: Float
    public var mruRank: Int
    public var creationRank: Int
    public var tabGroupID: String?

    // --- [INITIALIZATION]

    public init(
        id: ID, pid: pid_t, bundleID: String, appName: String, title: String, frame: CGRect, displayID: DisplayFrame.ID, spaceID: Tagged<Space, UInt64>, role: String? = nil, subrole: String? = nil,
        cornerRadii: BezelRadii = .uniform(BezelRadii.standardWindowCorner), isMinimized: Bool = false, isHidden: Bool = false, isFullscreen: Bool = false, isSticky: Bool = false, opacity: Float = 1,
        mruRank: Int = 0, creationRank: Int = 0, tabGroupID: String? = nil
    ) {
        self.id = id
        self.pid = pid
        self.bundleID = bundleID
        self.appName = appName
        self.title = title
        self.role = role
        self.subrole = subrole
        self.frame = frame
        self.displayID = displayID
        self.spaceID = spaceID
        self.cornerRadii = cornerRadii
        self.isMinimized = isMinimized
        self.isHidden = isHidden
        self.isFullscreen = isFullscreen
        self.isSticky = isSticky
        self.opacity = opacity
        self.mruRank = mruRank
        self.creationRank = creationRank
        self.tabGroupID = tabGroupID
    }

    // --- [PROJECTIONS]

    public var ruleTarget: RuleTarget { RuleTarget(appBundleID: bundleID, title: title, role: role, subrole: subrole) }

    public var switcherCandidate: SwitcherCandidate<ID> {
        SwitcherCandidate(
            id: id, appBundleID: bundleID, appName: appName, title: title, tabGroupID: tabGroupID, spaceID: spaceID, displayID: displayID, mruRank: mruRank, creationRank: creationRank,
            isMinimized: isMinimized, isHidden: isHidden, isFullscreen: isFullscreen, isWindowless: false)
    }

    public consuming func with<E: Error>(_ edit: (inout Self) throws(E) -> Void) throws(E) -> Self {
        try edit(&self)
        return self
    }
}

public struct DragSession: Equatable, Hashable, Sendable {
    public let windowID: WindowSnapshot.ID
    public let originFrame: CGRect
    public let originCursor: CGPoint
    public let cooperativeResizeFrames: [WindowSnapshot.ID: CGRect]
    public let isModifierDrag: Bool
    public var currentCursor: CGPoint
    public var velocity: CGVector
    public var dragKind: DragKind
    public var activeDisplayID: DisplayFrame.ID?
    public var snapPreview: EdgeSnapState<DisplayFrame.ID>?
    public var zonePreview: ZonePreview?
    public var anchorZoneIndex: Int?
    public var anchorDisplayID: DisplayFrame.ID?
    public var dropZone: DropZone?
    public let originalOpacity: Float?
    public var restoredOnDragStart: Bool
    public var hoveredStashWindowID: WindowSnapshot.ID?

    public init(
        windowID: WindowSnapshot.ID, originFrame: CGRect, currentCursor: CGPoint, originCursor: CGPoint? = nil, cooperativeResizeFrames: [WindowSnapshot.ID: CGRect] = [:],
        isModifierDrag: Bool = false, velocity: CGVector = .zero, dragKind: DragKind = .move, activeDisplayID: DisplayFrame.ID? = nil, snapPreview: EdgeSnapState<DisplayFrame.ID>? = nil,
        zonePreview: ZonePreview? = nil, anchorZoneIndex: Int? = nil, anchorDisplayID: DisplayFrame.ID? = nil, dropZone: DropZone? = nil, originalOpacity: Float? = nil,
        restoredOnDragStart: Bool = false, hoveredStashWindowID: WindowSnapshot.ID? = nil
    ) {
        self.windowID = windowID
        self.originFrame = originFrame
        self.originCursor = originCursor ?? currentCursor
        self.cooperativeResizeFrames = cooperativeResizeFrames
        self.isModifierDrag = isModifierDrag
        self.currentCursor = currentCursor
        self.velocity = velocity
        self.dragKind = dragKind
        self.activeDisplayID = activeDisplayID
        self.snapPreview = snapPreview
        self.zonePreview = zonePreview
        self.anchorZoneIndex = anchorZoneIndex
        self.anchorDisplayID = anchorDisplayID
        self.dropZone = dropZone
        self.originalOpacity = originalOpacity
        self.restoredOnDragStart = restoredOnDragStart
        self.hoveredStashWindowID = hoveredStashWindowID
    }

    public consuming func with<E: Error>(_ edit: (inout Self) throws(E) -> Void) throws(E) -> Self {
        try edit(&self)
        return self
    }
}

public struct ZoneEditState: Equatable, Hashable, Sendable {
    public let surface: ZoneSurfaceKey
    public let displayID: DisplayFrame.ID
    public let displayBounds: CGRect
    public let layout: ZoneLayout
    public let selectedZoneIndices: Set<Int>

    public init(surface: ZoneSurfaceKey, displayID: DisplayFrame.ID, displayBounds: CGRect, layout: ZoneLayout, selectedZoneIndices: Set<Int> = []) {
        self.surface = surface
        self.displayID = displayID
        self.displayBounds = displayBounds
        self.layout = layout
        self.selectedZoneIndices = selectedZoneIndices
    }
}

struct StripSwipeState: Equatable, Sendable {
    let deviceID: UInt64
    let spaceID: Tagged<Space, UInt64>
    let initialViewport: ViewportState
    let originCentroid: CGPoint
    var latestCentroid: CGPoint
    var velocity: Double
}

public struct ZoneSlotKey: Hashable, Codable, Sendable {
    public let surface: ZoneSurfaceKey
    public let zoneIndex: Int

    public init(surface: ZoneSurfaceKey, zoneIndex: Int) {
        self.surface = surface
        self.zoneIndex = zoneIndex
    }
}

public struct InZoneTabGroup: Equatable, Hashable, Codable, Sendable {
    public let windowIDs: [WindowSnapshot.ID]
    public let activeIndex: Int

    public init(windowIDs: [WindowSnapshot.ID], activeIndex: Int = 0) {
        self.windowIDs = windowIDs
        self.activeIndex = windowIDs.isEmpty ? 0 : min(max(0, activeIndex), windowIDs.count - 1)
    }

    public func adding(_ windowID: WindowSnapshot.ID) -> Self {
        if let existingIndex = windowIDs.firstIndex(of: windowID) { return Self(windowIDs: windowIDs, activeIndex: existingIndex) }
        return Self(windowIDs: windowIDs + [windowID], activeIndex: windowIDs.count)
    }

    public func removing(_ windowID: WindowSnapshot.ID) -> Self? {
        let remaining = windowIDs.filter { id in id != windowID }
        guard !remaining.isEmpty else { return nil }
        return Self(windowIDs: remaining, activeIndex: min(activeIndex, remaining.count - 1))
    }

    public func cycling(forward: Bool) -> (group: Self, activeWindowID: WindowSnapshot.ID?) {
        guard !windowIDs.isEmpty else { return (self, nil) }
        let step = forward ? 1 : -1
        let nextIndex = (activeIndex + step + windowIDs.count) % windowIDs.count
        let updated = Self(windowIDs: windowIDs, activeIndex: nextIndex)
        return (updated, windowIDs[nextIndex])
    }
}

public struct StashInteractionPolicy: Equatable, Hashable, Codable, Sendable {
    public let geometry: StashPolicy
    public let peekSize: Double
    public let hoverRevealDebounce: Duration
    public let hoverThrottle: Duration
    public let revealOnApplicationActivate: Bool
    public let restoreOnShutdown: Bool

    public static let standard = Self()

    public init(
        geometry: StashPolicy = .standard, peekSize: Double = 24, hoverRevealDebounce: Duration = .milliseconds(80), hoverThrottle: Duration = .milliseconds(32),
        revealOnApplicationActivate: Bool = true, restoreOnShutdown: Bool = true
    ) {
        self.geometry = geometry
        self.peekSize = max(1, peekSize)
        self.hoverRevealDebounce = max(.zero, hoverRevealDebounce)
        self.hoverThrottle = max(.zero, hoverThrottle)
        self.revealOnApplicationActivate = revealOnApplicationActivate
        self.restoreOnShutdown = restoreOnShutdown
    }
}

public struct DesktopPolicy: Equatable, Hashable, Codable, Sendable {
    // --- [CONSTANTS]

    public static let standardRadialSlotCommands: [Int: WindowCommand] = [
        0: .place(action: .region(rect: WindowPlacement.topHalf)), 1: .place(action: .region(rect: WindowPlacement.gridRegion(columns: 2, rows: 2, column: 1, row: 0))),
        2: .place(action: .region(rect: WindowPlacement.rightHalf)), 3: .place(action: .region(rect: WindowPlacement.gridRegion(columns: 2, rows: 2, column: 1, row: 1))),
        4: .place(action: .region(rect: WindowPlacement.bottomHalf)), 5: .place(action: .region(rect: WindowPlacement.gridRegion(columns: 2, rows: 2, column: 0, row: 1))),
        6: .place(action: .region(rect: WindowPlacement.leftHalf)), 7: .place(action: .region(rect: WindowPlacement.gridRegion(columns: 2, rows: 2, column: 0, row: 0)))
    ]

    public static let standardSwitcherProfiles: [SwitcherProfile] = [
        SwitcherProfile(slot: 1, title: "All Windows", filter: .allWindows, order: .recentlyUsed),
        SwitcherProfile(slot: 2, title: "Active App", filter: SwitcherFilter(activeAppOnly: true), order: .recentlyUsed),
        SwitcherProfile(slot: 3, title: "Active Space", filter: SwitcherFilter(activeSpaceOnly: true), order: .spaceOrder)
    ]

    public static let standardGestureBindings: [GestureBinding: GestureBinding.Action] = Dictionary(
        uniqueKeysWithValues: (3...5).flatMap { count in
            DisplayDirection.allCases.map { direction in
                let command = WindowCommand.tileFocus(direction: direction)
                let action: GestureBinding.Action =
                    switch (count, direction) {
                    case (3, .left), (3, .right): .stripViewport(fallback: command)
                    case (_, _): .execute(command)
                    }
                return (GestureBinding.swipe(direction: direction, fingerCount: count), action)
            }
        })

    public static let standard = Self()

    // --- [PROPERTIES]

    public let padding: PaddingPolicy
    public let edgeSnap: EdgeSnapPolicy
    public let radialMetrics: RadialMetrics
    public let radialSlotCount: Int
    public let radialSlotCommands: [Int: WindowCommand]
    public let radialCenterCommand: WindowCommand?
    public let lockRadialMenuToCenter: Bool
    public let hideOnNoSelection: Bool
    public let gestureBindings: [GestureBinding: GestureBinding.Action]
    public let stripDynamics: StripDynamicsPolicy
    public let stash: StashInteractionPolicy
    public let switcherProfiles: [SwitcherProfile]
    public let switcherColumns: Int
    public let dragOpacity: Float
    public let makeDraggedWindowTransparent: Bool
    public let restoreWindowFrameOnDrag: Bool
    public let repositionOnDisplayChange: Bool
    public let openWindowOnActiveMonitor: Bool
    public let cursorFollowFocus: Bool
    public let cooperativeResizeTolerance: Double
    public let minimumWindowSize: CGSize
    public let flashDuration: Duration
    public let defaultLayoutMode: LayoutMode

    // --- [INITIALIZATION]

    public init(
        padding: PaddingPolicy = .standard, edgeSnap: EdgeSnapPolicy = .standard, radialMetrics: RadialMetrics = .standard, radialSlotCount: Int = 8,
        radialSlotCommands: [Int: WindowCommand] = Self.standardRadialSlotCommands, radialCenterCommand: WindowCommand? = .place(action: .region(rect: WindowPlacement.maximize)),
        lockRadialMenuToCenter: Bool = false, hideOnNoSelection: Bool = false, gestureBindings: [GestureBinding: GestureBinding.Action] = Self.standardGestureBindings,
        stripDynamics: StripDynamicsPolicy = .standard, stash: StashInteractionPolicy = .standard, switcherProfiles: [SwitcherProfile] = Self.standardSwitcherProfiles, switcherColumns: Int = 4,
        dragOpacity: Float = 0.65, makeDraggedWindowTransparent: Bool = false, restoreWindowFrameOnDrag: Bool = false, repositionOnDisplayChange: Bool = true, openWindowOnActiveMonitor: Bool = false,
        cursorFollowFocus: Bool = false, cooperativeResizeTolerance: Double = 6, minimumWindowSize: CGSize = CGSize(width: 100, height: 100), flashDuration: Duration = .milliseconds(1_200),
        defaultLayoutMode: LayoutMode = .float
    ) {
        self.padding = padding
        self.edgeSnap = edgeSnap
        self.radialMetrics = radialMetrics
        self.radialSlotCount = max(1, radialSlotCount)
        self.radialSlotCommands = radialSlotCommands
        self.radialCenterCommand = radialCenterCommand
        self.lockRadialMenuToCenter = lockRadialMenuToCenter
        self.hideOnNoSelection = hideOnNoSelection
        self.gestureBindings = gestureBindings
        self.stripDynamics = stripDynamics
        self.stash = stash
        self.switcherProfiles = switcherProfiles.isEmpty ? Self.standardSwitcherProfiles : switcherProfiles
        self.switcherColumns = max(1, switcherColumns)
        self.dragOpacity = min(max(0.1, dragOpacity), 1.0)
        self.makeDraggedWindowTransparent = makeDraggedWindowTransparent
        self.restoreWindowFrameOnDrag = restoreWindowFrameOnDrag
        self.repositionOnDisplayChange = repositionOnDisplayChange
        self.openWindowOnActiveMonitor = openWindowOnActiveMonitor
        self.cursorFollowFocus = cursorFollowFocus
        self.cooperativeResizeTolerance = max(0, cooperativeResizeTolerance)
        self.minimumWindowSize = CGSize(width: max(1, minimumWindowSize.width), height: max(1, minimumWindowSize.height))
        self.flashDuration = max(.zero, flashDuration)
        self.defaultLayoutMode = defaultLayoutMode
    }
}

public struct DesktopState: Equatable, Sendable {
    // --- [PROPERTIES]

    public var displays: [DisplayFrame]
    public var activeDisplayID: DisplayFrame.ID?
    public var activeSpaceByDisplay: [UUID: Tagged<Space, UInt64>]
    public var windows: [WindowSnapshot.ID: WindowSnapshot]
    public var focusedWindowID: WindowSnapshot.ID?
    public var layoutModes: [Tagged<Space, UInt64>: LayoutMode]
    public var tilingWorkspaces: [Tagged<Space, UInt64>: TilingWorkspace<WindowSnapshot.ID>]
    public var stripWorkspaces: [Tagged<Space, UInt64>: StripWorkspace<WindowSnapshot.ID>]
    public var ledger: WindowLedger<WindowSnapshot.ID>
    public var cycles: CycleProgressStore<WindowSnapshot.ID, String, String>
    public var stash: StashLedger<WindowSnapshot.ID>
    public var pendingStashReveals: Set<WindowSnapshot.ID>
    public var deferredUnstashFrames: [WindowSnapshot.ID: CGRect]
    public var lastStashHoverTimestamp: Duration?
    public var zones: ZoneStore
    public var zoneTabs: [ZoneSlotKey: InZoneTabGroup]
    public var rules: RuleMatcher
    public var consumedOneShotRuleIDs: Set<UUID>
    public var scratchpads: [String: WindowSnapshot.ID]
    public var workspaceLayouts: [UUID: WorkspaceLayoutSnapshot]
    public var virtualWorkspaces: [Tagged<VirtualWorkspace, Int>: Set<WindowSnapshot.ID>]
    public var activeVirtualWorkspace: Tagged<VirtualWorkspace, Int>
    public var bindings: BindingStore<SystemShortcut>
    public var interactionMode: InteractionMode
    public var policy: DesktopPolicy
    public var nextMRURank: Int
    public var nextCreationRank: Int
    var stripSwipe: StripSwipeState?

    // --- [INITIALIZATION]

    public init(
        displays: [DisplayFrame] = [], activeDisplayID: DisplayFrame.ID? = nil, activeSpaceByDisplay: [UUID: Tagged<Space, UInt64>] = [:], windows: [WindowSnapshot.ID: WindowSnapshot] = [:],
        focusedWindowID: WindowSnapshot.ID? = nil, layoutModes: [Tagged<Space, UInt64>: LayoutMode] = [:], tilingWorkspaces: [Tagged<Space, UInt64>: TilingWorkspace<WindowSnapshot.ID>] = [:],
        stripWorkspaces: [Tagged<Space, UInt64>: StripWorkspace<WindowSnapshot.ID>] = [:], ledger: WindowLedger<WindowSnapshot.ID> = WindowLedger(),
        cycles: CycleProgressStore<WindowSnapshot.ID, String, String> = CycleProgressStore(), stash: StashLedger<WindowSnapshot.ID> = StashLedger(), pendingStashReveals: Set<WindowSnapshot.ID> = [],
        deferredUnstashFrames: [WindowSnapshot.ID: CGRect] = [:], lastStashHoverTimestamp: Duration? = nil, zones: ZoneStore = ZoneStore(), zoneTabs: [ZoneSlotKey: InZoneTabGroup] = [:],
        rules: RuleMatcher = RuleMatcher(), consumedOneShotRuleIDs: Set<UUID> = [], scratchpads: [String: WindowSnapshot.ID] = [:], workspaceLayouts: [UUID: WorkspaceLayoutSnapshot] = [:],
        virtualWorkspaces: [Tagged<VirtualWorkspace, Int>: Set<WindowSnapshot.ID>] = [:], activeVirtualWorkspace: Tagged<VirtualWorkspace, Int> = 1,
        bindings: BindingStore<SystemShortcut> = BindingStore(), interactionMode: InteractionMode = .idle, policy: DesktopPolicy = .standard, nextMRURank: Int = 1, nextCreationRank: Int = 1
    ) {
        self.displays = displays
        self.activeDisplayID = activeDisplayID ?? displays.first(where: \.isMain)?.id ?? displays.first?.id
        self.activeSpaceByDisplay = activeSpaceByDisplay
        self.windows = windows
        self.focusedWindowID = focusedWindowID
        self.layoutModes = layoutModes
        self.tilingWorkspaces = tilingWorkspaces
        self.stripWorkspaces = stripWorkspaces
        self.ledger = ledger
        self.cycles = cycles
        self.stash = stash
        self.pendingStashReveals = pendingStashReveals
        self.deferredUnstashFrames = deferredUnstashFrames
        self.lastStashHoverTimestamp = lastStashHoverTimestamp
        self.zones = zones
        self.zoneTabs = zoneTabs
        self.rules = rules
        self.consumedOneShotRuleIDs = consumedOneShotRuleIDs
        self.scratchpads = scratchpads
        self.workspaceLayouts = workspaceLayouts
        self.virtualWorkspaces = virtualWorkspaces
        self.activeVirtualWorkspace = max(1, activeVirtualWorkspace)
        self.bindings = bindings
        self.interactionMode = interactionMode
        self.policy = policy
        self.nextMRURank = nextMRURank
        self.nextCreationRank = nextCreationRank
    }

    // --- [QUERIES]

    public var activeDisplay: DisplayFrame? { activeDisplayID.flatMap { id in displays.first { display in display.id == id } } ?? displays.first(where: \.isMain) ?? displays.first }

    public var activeSpaceID: Tagged<Space, UInt64>? { activeDisplay.flatMap { display in activeSpaceByDisplay[display.uuid] } ?? activeSpaceByDisplay.values.first }

    public var placementPadding: PlacementPadding {
        PlacementPadding(outer: policy.padding.outer, windowGap: policy.padding.windowGap, skipInnerGapForCentering: policy.padding.skipInnerGapForCentering)
    }

    public func display(id: DisplayFrame.ID) -> DisplayFrame? { displays.first { display in display.id == id } }

    public func display(uuid: UUID) -> DisplayFrame? { displays.first { display in display.uuid == uuid } }

    public func display(containing point: CGPoint) -> DisplayFrame? {
        displays.first { display in display.isUsable && display.bounds.contains(point) } ?? DisplayFrame.greatestOverlap(for: CGRect(origin: point, size: CGSize(width: 1, height: 1)), in: displays)
            ?? activeDisplay
    }

    public func display(for window: WindowSnapshot) -> DisplayFrame? { display(id: window.displayID) ?? DisplayFrame.greatestOverlap(for: window.frame, in: displays) ?? activeDisplay }

    public func surfaceKey(for display: DisplayFrame) -> ZoneSurfaceKey { ZoneSurfaceKey(displayUUID: display.uuid, spaceID: activeSpaceByDisplay[display.uuid] ?? 0) }

    public func layoutMode(for spaceID: Tagged<Space, UInt64>) -> LayoutMode { layoutModes[spaceID] ?? policy.defaultLayoutMode }

    public func resolveWindow(for target: WindowTarget) -> WindowSnapshot? {
        switch target {
        case .focused: focusedWindowID.flatMap { id in windows[id] } ?? frontmostWindow
        case .window(let id): windows[id]
        case .frontmost: frontmostWindow
        case .underCursor(let point): orderedWindows.first { window in !window.isMinimized && !window.isHidden && window.frame.contains(point) }
        case .application(let bundleID): orderedWindows.first { window in window.bundleID == bundleID }
        }
    }

    public var orderedWindows: [WindowSnapshot] { windows.values.sorted { lhs, rhs in lhs.mruRank != rhs.mruRank ? lhs.mruRank < rhs.mruRank : lhs.id < rhs.id } }

    public var frontmostWindow: WindowSnapshot? { orderedWindows.first { window in !window.isMinimized && !window.isHidden } }

    public var switcherCandidates: [SwitcherCandidate<WindowSnapshot.ID>] { orderedWindows.map(\.switcherCandidate) }

    public func focusBorderTarget(for windowID: WindowSnapshot.ID?) -> FocusBorderTarget? {
        guard let windowID, let window = windows[windowID], !window.isMinimized, !window.isHidden else { return nil }
        return FocusBorderTarget(frame: window.frame, relativeWindowID: window.id.rawValue, cornerRadii: window.cornerRadii)
    }

    var focusedBorderEffects: [DesktopEffect] { focusBorderTarget(for: focusedWindowID).map { target in [.presentFocusBorder(target)] } ?? [] }

    var focusedBorderOrHideEffect: DesktopEffect { focusBorderTarget(for: focusedWindowID).map(DesktopEffect.presentFocusBorder) ?? .hideFocusBorder }

    func focusBorderEffects(affecting windowIDs: Set<WindowSnapshot.ID>) -> [DesktopEffect] {
        guard let focusedWindowID, windowIDs.contains(focusedWindowID) else { return [] }
        return focusedBorderEffects
    }
}
