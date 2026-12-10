public import CasePaths
public import CoreGraphics
public import DesktopInput
internal import Encoding
public import Foundation
public import KeyLayout
public import WindowHUD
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

public enum InteractionModeKind: String, Hashable, Codable, Sendable, CaseIterable {
    case idle
    case radial
    case dragging
    case switcher
    case zoneEditing
}

@TaggedEncodable
@TaggedDecodable
public enum WindowTarget: Equatable, Hashable, Sendable {
    case focused
    case window(id: CGWindowID)
    case frontmost
    case underCursor(point: CGPoint)
    case application(bundleID: String)
}

@CasePathable
public enum InteractionMode: Equatable, Sendable {
    case idle
    case radial(RadialState)
    case dragging(DragSession)
    case switcher(SwitcherState<CGWindowID>)
    case zoneEditing(ZoneEditState)

    public var kind: InteractionModeKind {
        switch self {
            case .idle: .idle
            case .radial: .radial
            case .dragging: .dragging
            case .switcher: .switcher
            case .zoneEditing: .zoneEditing
        }
    }
}

@CasePathable
public enum DesktopEvent: Equatable, Sendable {
    case execute(command: WindowCommand, target: WindowTarget = .focused, shiftHeld: Bool = false)
    case input(InputEvent)
    case windowServer(WindowServerEvent)
    case windowObserved(WindowSnapshot)
    case displaysChanged(displays: [DisplayFrame], activeDisplayID: DisplayID?, spacesByDisplay: [DisplayUUID: SpaceID])
    case radialMoved(pointer: CGPoint)
    case radialMultitouch(delta: CGVector, magnification: Double)
    case radialCycleAdvance
    case radialCommit
    case radialCancel
    case dragUpdated(event: DragHoverEvent, modifiers: Set<Modifier>)
    case cooperativeResize(windowID: CGWindowID, proposedFrame: CGRect)
    case switcherOpen(slot: Int)
    case switcherQueryChanged(String)
    case switcherSelect(CGWindowID)
    case switcherCommit
    case switcherCancel
    case zoneQuickSwitch(hotkey: Int, displayID: DisplayID?)
    case zoneAssignLayout(layout: ZoneLayout, surface: ZoneSurfaceKey)
    case zoneEditBegin(surface: ZoneSurfaceKey)
    case zoneEditUpdate(layout: ZoneLayout, selectedIndices: Set<Int>)
    case zoneEditCommit
    case zoneEditCancel
    case zoneCycleTab(surface: ZoneSurfaceKey, zoneIndex: Int, forward: Bool)
    case stashHover(cursor: CGPoint, at: Duration)
    case stashRevealDue(windowID: CGWindowID)
    case stashDrop(windowID: CGWindowID, ontoWindowID: CGWindowID)
    case applicationActivated(pid: pid_t, bundleID: String?)
    case workspaceLayoutCapture(name: String, id: UUID = UUID())
    case workspaceLayoutApply(id: UUID)
    case workspaceLayoutSave(WorkspaceLayoutSnapshot)
    case workspaceLayoutDelete(id: UUID)
    case virtualWorkspaceSwitch(slot: Int)
    case toggleScratchpad(name: String)
    case setSpaceLayoutMode(spaceID: SpaceID, mode: LayoutMode)
    case shutdown
}

@CasePathable
public enum DesktopEffect: Equatable, Sendable {
    case writeFrames([FrameWriteRequest])
    case focusWindow(windowID: CGWindowID, pid: pid_t, sameAppHandoff: Bool)
    case warpCursor(CGPoint)
    case setWindowAlpha(windowID: CGWindowID, alpha: Float)
    case setWindowTransform(windowID: CGWindowID, transform: CGAffineTransform)
    case performSystemCommand(windowID: CGWindowID, pid: pid_t, bundleID: String, command: SystemWindowCommand)
    case parkWindow(windowID: CGWindowID, pid: pid_t, originalFrame: CGRect, displayBounds: CGRect, currentSpaceID: SpaceID?)
    case unparkWindow(windowID: CGWindowID, pid: pid_t, targetSpaceID: SpaceID?)
    case switchNativeSpace(NativeSpaceTarget)
    case presentRadialMenu(state: RadialState, pointer: CGPoint, displayBounds: CGRect, isCenterSelected: Bool)
    case hideRadialMenu
    case presentZonePreview(snapshot: ZonePreviewSnapshot, cursor: CGPoint?)
    case hideZonePreview
    case presentFocusBorder(FocusBorderTarget)
    case hideFocusBorder
    case presentStripEdgePeeks(workspace: StripWorkspace<CGWindowID>, displayBounds: CGRect, otherDisplayBounds: [CGRect], gap: Double)
    case hideStripEdgePeeks
    case presentSwitcher(SwitcherState<CGWindowID>)
    case hideSwitcher
    case presentZoneEditor(ZoneEditState)
    case hideZoneEditor
    case flashToast(title: String, subtitle: String?, displayID: DisplayID?, duration: Duration)
    case launchTarget(target: WorkspaceLaunchTarget, bundleID: String)
    case persistWorkspaceLayout(WorkspaceLayoutSnapshot)
    case deleteWorkspaceLayout(id: UUID)
    case syncWindowNotifications([CGWindowID])
    case scheduleStashReveal(windowID: CGWindowID, delay: Duration)
    case cancelStashReveal(windowID: CGWindowID)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct WindowSnapshot: Equatable, Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let id: CGWindowID
    public let pid: pid_t
    public let bundleID: String
    public let appName: String
    public let title: String
    public let role: String?
    public let subrole: String?
    public let frame: CGRect
    public let displayID: DisplayID
    public let spaceID: SpaceID
    public let cornerRadii: BezelRadii
    public let isMinimized: Bool
    public let isHidden: Bool
    public let isFullscreen: Bool
    public let isSticky: Bool
    public let opacity: Float
    public let mruRank: Int
    public let creationRank: Int
    public let tabGroupID: String?

    // --- [INITIALIZATION]

    public init(
        id: CGWindowID,
        pid: pid_t,
        bundleID: String,
        appName: String,
        title: String,
        frame: CGRect,
        displayID: DisplayID,
        spaceID: SpaceID,
        role: String? = nil,
        subrole: String? = nil,
        cornerRadii: BezelRadii = .uniform(16),
        isMinimized: Bool = false,
        isHidden: Bool = false,
        isFullscreen: Bool = false,
        isSticky: Bool = false,
        opacity: Float = 1,
        mruRank: Int = 0,
        creationRank: Int = 0,
        tabGroupID: String? = nil,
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

    public var ruleTarget: RuleTarget {
        RuleTarget(appBundleID: bundleID, title: title, role: role, subrole: subrole)
    }

    public var switcherCandidate: SwitcherCandidate<CGWindowID> {
        SwitcherCandidate(
            id: id,
            appBundleID: bundleID,
            appName: appName,
            title: title,
            tabGroupID: tabGroupID,
            spaceID: spaceID,
            displayID: displayID,
            mruRank: mruRank,
            creationRank: creationRank,
            isMinimized: isMinimized,
            isHidden: isHidden,
            isFullscreen: isFullscreen,
            isWindowless: false,
        )
    }

    public func updating(
        frame: CGRect? = nil,
        displayID: DisplayID? = nil,
        spaceID: SpaceID? = nil,
        isMinimized: Bool? = nil,
        isHidden: Bool? = nil,
        isFullscreen: Bool? = nil,
        isSticky: Bool? = nil,
        opacity: Float? = nil,
        mruRank: Int? = nil,
        creationRank: Int? = nil,
    ) -> Self {
        Self(
            id: id,
            pid: pid,
            bundleID: bundleID,
            appName: appName,
            title: title,
            frame: frame ?? self.frame,
            displayID: displayID ?? self.displayID,
            spaceID: spaceID ?? self.spaceID,
            role: role,
            subrole: subrole,
            cornerRadii: cornerRadii,
            isMinimized: isMinimized ?? self.isMinimized,
            isHidden: isHidden ?? self.isHidden,
            isFullscreen: isFullscreen ?? self.isFullscreen,
            isSticky: isSticky ?? self.isSticky,
            opacity: opacity ?? self.opacity,
            mruRank: mruRank ?? self.mruRank,
            creationRank: creationRank ?? self.creationRank,
            tabGroupID: tabGroupID,
        )
    }
}

public struct DragSession: Equatable, Hashable, Sendable {
    public let windowID: CGWindowID
    public let originFrame: CGRect
    public let currentCursor: CGPoint
    public let velocity: CGVector
    public let dragKind: DragKind
    public let activeDisplayID: DisplayID?
    public let snapPreview: EdgeSnapState<DisplayID>?
    public let zonePreview: ZonePreview?
    public let anchorZoneIndex: Int?
    public let anchorDisplayID: DisplayID?
    public let dropZone: DropZone?
    public let isTransparent: Bool
    public let restoredOnDragStart: Bool
    public let hoveredStashWindowID: CGWindowID?

    public init(
        windowID: CGWindowID,
        originFrame: CGRect,
        currentCursor: CGPoint,
        velocity: CGVector = .zero,
        dragKind: DragKind = .move,
        activeDisplayID: DisplayID? = nil,
        snapPreview: EdgeSnapState<DisplayID>? = nil,
        zonePreview: ZonePreview? = nil,
        anchorZoneIndex: Int? = nil,
        anchorDisplayID: DisplayID? = nil,
        dropZone: DropZone? = nil,
        isTransparent: Bool = false,
        restoredOnDragStart: Bool = false,
        hoveredStashWindowID: CGWindowID? = nil,
    ) {
        self.windowID = windowID
        self.originFrame = originFrame
        self.currentCursor = currentCursor
        self.velocity = velocity
        self.dragKind = dragKind
        self.activeDisplayID = activeDisplayID
        self.snapPreview = snapPreview
        self.zonePreview = zonePreview
        self.anchorZoneIndex = anchorZoneIndex
        self.anchorDisplayID = anchorDisplayID
        self.dropZone = dropZone
        self.isTransparent = isTransparent
        self.restoredOnDragStart = restoredOnDragStart
        self.hoveredStashWindowID = hoveredStashWindowID
    }
}

public struct ZoneEditState: Equatable, Hashable, Sendable {
    public let surface: ZoneSurfaceKey
    public let displayID: DisplayID
    public let displayBounds: CGRect
    public let layout: ZoneLayout
    public let selectedZoneIndices: Set<Int>

    public init(
        surface: ZoneSurfaceKey,
        displayID: DisplayID,
        displayBounds: CGRect,
        layout: ZoneLayout,
        selectedZoneIndices: Set<Int> = [],
    ) {
        self.surface = surface
        self.displayID = displayID
        self.displayBounds = displayBounds
        self.layout = layout
        self.selectedZoneIndices = selectedZoneIndices
    }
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
    public let windowIDs: [CGWindowID]
    public let activeIndex: Int

    public init(windowIDs: [CGWindowID], activeIndex: Int = 0) {
        self.windowIDs = windowIDs
        self.activeIndex = windowIDs.isEmpty ? 0 : min(max(0, activeIndex), windowIDs.count - 1)
    }

    public func adding(_ windowID: CGWindowID) -> Self {
        if let existingIndex = windowIDs.firstIndex(of: windowID) {
            return Self(windowIDs: windowIDs, activeIndex: existingIndex)
        }
        return Self(windowIDs: windowIDs + [windowID], activeIndex: windowIDs.count)
    }

    public func removing(_ windowID: CGWindowID) -> Self? {
        let remaining = windowIDs.filter { id in id != windowID }
        guard !remaining.isEmpty else { return nil }
        return Self(windowIDs: remaining, activeIndex: min(activeIndex, remaining.count - 1))
    }

    public func cycling(forward: Bool) -> (group: Self, activeWindowID: CGWindowID?) {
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
        geometry: StashPolicy = .standard,
        peekSize: Double = 24,
        hoverRevealDebounce: Duration = .milliseconds(80),
        hoverThrottle: Duration = .milliseconds(32),
        revealOnApplicationActivate: Bool = true,
        restoreOnShutdown: Bool = true,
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
        0: .place(action: .region(rect: WindowPlacement.topHalf)),
        1: .place(action: .region(rect: WindowPlacement.gridRegion(columns: 2, rows: 2, column: 1, row: 0))),
        2: .place(action: .region(rect: WindowPlacement.rightHalf)),
        3: .place(action: .region(rect: WindowPlacement.gridRegion(columns: 2, rows: 2, column: 1, row: 1))),
        4: .place(action: .region(rect: WindowPlacement.bottomHalf)),
        5: .place(action: .region(rect: WindowPlacement.gridRegion(columns: 2, rows: 2, column: 0, row: 1))),
        6: .place(action: .region(rect: WindowPlacement.leftHalf)),
        7: .place(action: .region(rect: WindowPlacement.gridRegion(columns: 2, rows: 2, column: 0, row: 0))),
    ]

    public static let standardSwitcherProfiles: [SwitcherProfile] = [
        SwitcherProfile(slot: 1, title: "All Windows", filter: .allWindows, order: .recentlyUsed),
        SwitcherProfile(slot: 2, title: "Active App", filter: SwitcherFilter(activeAppOnly: true), order: .recentlyUsed),
        SwitcherProfile(slot: 3, title: "Active Space", filter: SwitcherFilter(activeSpaceOnly: true), order: .spaceOrder),
    ]

    public static let standard = Self()

    // --- [PROPERTIES]

    public let padding: PaddingPolicy
    public let edgeSnap: EdgeSnapPolicy
    public let radialMetrics: RadialMetrics
    public let radialSlotCount: Int
    public let radialSlotCommands: [Int: WindowCommand]
    public let radialCenterCommand: WindowCommand?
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
        padding: PaddingPolicy = .standard,
        edgeSnap: EdgeSnapPolicy = .standard,
        radialMetrics: RadialMetrics = .standard,
        radialSlotCount: Int = 8,
        radialSlotCommands: [Int: WindowCommand] = Self.standardRadialSlotCommands,
        radialCenterCommand: WindowCommand? = .place(action: .region(rect: WindowPlacement.maximize)),
        stripDynamics: StripDynamicsPolicy = .standard,
        stash: StashInteractionPolicy = .standard,
        switcherProfiles: [SwitcherProfile] = Self.standardSwitcherProfiles,
        switcherColumns: Int = 4,
        dragOpacity: Float = 0.65,
        makeDraggedWindowTransparent: Bool = false,
        restoreWindowFrameOnDrag: Bool = false,
        repositionOnDisplayChange: Bool = true,
        openWindowOnActiveMonitor: Bool = false,
        cursorFollowFocus: Bool = false,
        cooperativeResizeTolerance: Double = 6,
        minimumWindowSize: CGSize = CGSize(width: 100, height: 100),
        flashDuration: Duration = .milliseconds(1_200),
        defaultLayoutMode: LayoutMode = .float,
    ) {
        self.padding = padding
        self.edgeSnap = edgeSnap
        self.radialMetrics = radialMetrics
        self.radialSlotCount = max(1, radialSlotCount)
        self.radialSlotCommands = radialSlotCommands
        self.radialCenterCommand = radialCenterCommand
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
    public var activeDisplayID: DisplayID?
    public var activeSpaceByDisplay: [DisplayUUID: SpaceID]
    public var windows: [CGWindowID: WindowSnapshot]
    public var focusedWindowID: CGWindowID?
    public var layoutModes: [SpaceID: LayoutMode]
    public var tilingWorkspaces: [SpaceID: TilingWorkspace<CGWindowID>]
    public var stripWorkspaces: [SpaceID: StripWorkspace<CGWindowID>]
    public var ledger: WindowLedger<CGWindowID>
    public var cycles: CycleProgressStore<CGWindowID, String, String>
    public var stash: StashLedger<CGWindowID>
    public var pendingStashReveals: Set<CGWindowID>
    public var deferredUnstashFrames: [CGWindowID: CGRect]
    public var lastStashHoverTimestamp: Duration?
    public var zones: ZoneStore
    public var zoneTabs: [ZoneSlotKey: InZoneTabGroup]
    public var rules: RuleMatcher
    public var consumedOneShotRuleIDs: Set<UUID>
    public var scratchpads: [String: CGWindowID]
    public var workspaceLayouts: [UUID: WorkspaceLayoutSnapshot]
    public var virtualWorkspaces: [Int: Set<CGWindowID>]
    public var activeVirtualWorkspace: Int
    public var bindings: BindingStore<SystemShortcut>
    public var interactionMode: InteractionMode
    public var policy: DesktopPolicy
    public var nextMRURank: Int
    public var nextCreationRank: Int

    // --- [INITIALIZATION]

    public init(
        displays: [DisplayFrame] = [],
        activeDisplayID: DisplayID? = nil,
        activeSpaceByDisplay: [DisplayUUID: SpaceID] = [:],
        windows: [CGWindowID: WindowSnapshot] = [:],
        focusedWindowID: CGWindowID? = nil,
        layoutModes: [SpaceID: LayoutMode] = [:],
        tilingWorkspaces: [SpaceID: TilingWorkspace<CGWindowID>] = [:],
        stripWorkspaces: [SpaceID: StripWorkspace<CGWindowID>] = [:],
        ledger: WindowLedger<CGWindowID> = WindowLedger(),
        cycles: CycleProgressStore<CGWindowID, String, String> = CycleProgressStore(),
        stash: StashLedger<CGWindowID> = StashLedger(),
        pendingStashReveals: Set<CGWindowID> = [],
        deferredUnstashFrames: [CGWindowID: CGRect] = [:],
        lastStashHoverTimestamp: Duration? = nil,
        zones: ZoneStore = ZoneStore(),
        zoneTabs: [ZoneSlotKey: InZoneTabGroup] = [:],
        rules: RuleMatcher = RuleMatcher(),
        consumedOneShotRuleIDs: Set<UUID> = [],
        scratchpads: [String: CGWindowID] = [:],
        workspaceLayouts: [UUID: WorkspaceLayoutSnapshot] = [:],
        virtualWorkspaces: [Int: Set<CGWindowID>] = [:],
        activeVirtualWorkspace: Int = 1,
        bindings: BindingStore<SystemShortcut> = BindingStore(),
        interactionMode: InteractionMode = .idle,
        policy: DesktopPolicy = .standard,
        nextMRURank: Int = 1,
        nextCreationRank: Int = 1,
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

    public var activeDisplay: DisplayFrame? {
        activeDisplayID.flatMap { id in displays.first { display in display.id == id } }
            ?? displays.first(where: \.isMain)
            ?? displays.first
    }

    public var activeSpaceID: SpaceID? {
        activeDisplay.flatMap { display in activeSpaceByDisplay[display.uuid] }
            ?? activeSpaceByDisplay.values.first
    }

    public var placementPadding: PlacementPadding {
        PlacementPadding(
            outer: policy.padding.outer,
            windowGap: policy.padding.windowGap,
            skipInnerGapForCentering: policy.padding.skipInnerGapForCentering,
        )
    }

    public func display(id: DisplayID) -> DisplayFrame? {
        displays.first { display in display.id == id }
    }

    public func display(uuid: DisplayUUID) -> DisplayFrame? {
        displays.first { display in display.uuid == uuid }
    }

    public func display(containing point: CGPoint) -> DisplayFrame? {
        displays.first { display in display.isUsable && display.bounds.contains(point) }
            ?? DisplayFrame.greatestOverlap(for: CGRect(origin: point, size: CGSize(width: 1, height: 1)), in: displays)
            ?? activeDisplay
    }

    public func display(for window: WindowSnapshot) -> DisplayFrame? {
        display(id: window.displayID)
            ?? DisplayFrame.greatestOverlap(for: window.frame, in: displays)
            ?? activeDisplay
    }

    public func surfaceKey(for display: DisplayFrame) -> ZoneSurfaceKey {
        ZoneSurfaceKey(displayUUID: display.uuid, spaceID: activeSpaceByDisplay[display.uuid] ?? 0)
    }

    public func layoutMode(for spaceID: SpaceID) -> LayoutMode {
        layoutModes[spaceID] ?? policy.defaultLayoutMode
    }

    public func resolveWindow(for target: WindowTarget) -> WindowSnapshot? {
        switch target {
            case .focused:
                focusedWindowID.flatMap { id in windows[id] } ?? frontmostWindow
            case .window(let id):
                windows[id]
            case .frontmost:
                frontmostWindow
            case .underCursor(let point):
                orderedWindows.first { window in !window.isMinimized && !window.isHidden && window.frame.contains(point) }
            case .application(let bundleID):
                orderedWindows.first { window in window.bundleID == bundleID }
        }
    }

    public var orderedWindows: [WindowSnapshot] {
        windows.values.sorted { lhs, rhs in
            lhs.mruRank != rhs.mruRank ? lhs.mruRank < rhs.mruRank : lhs.id < rhs.id
        }
    }

    public var frontmostWindow: WindowSnapshot? {
        orderedWindows.first { window in !window.isMinimized && !window.isHidden }
    }

    public var switcherCandidates: [SwitcherCandidate<CGWindowID>] {
        orderedWindows.map(\.switcherCandidate)
    }

    public func focusBorderTarget(for windowID: CGWindowID?) -> FocusBorderTarget? {
        guard let windowID, let window = windows[windowID], !window.isMinimized, !window.isHidden else {
            return nil
        }
        return FocusBorderTarget(
            frame: window.frame,
            relativeWindowID: window.id,
            cornerRadii: window.cornerRadii,
        )
    }

    var focusedBorderEffects: [DesktopEffect] {
        focusBorderTarget(for: focusedWindowID).map { target in [.presentFocusBorder(target)] } ?? []
    }

    var focusedBorderOrHideEffect: DesktopEffect {
        focusBorderTarget(for: focusedWindowID).map(DesktopEffect.presentFocusBorder) ?? .hideFocusBorder
    }

    func focusBorderEffects(affecting windowIDs: Set<CGWindowID>) -> [DesktopEffect] {
        guard let focusedWindowID, windowIDs.contains(focusedWindowID) else { return [] }
        return focusedBorderEffects
    }
}
