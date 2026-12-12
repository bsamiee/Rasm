internal import Algorithms
internal import CasePaths
public import CoreGraphics
internal import Encoding
internal import Errors
public import Foundation
internal import KeyLayout
public import Tagged
public import WindowLayout
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public enum LayoutMode: String, Hashable, Codable, Sendable, CaseIterable { case float, bsp, dwindle, containers, strip }

public enum VirtualWorkspace: Sendable {}

@TaggedCodable public enum WindowTarget: Hashable, Sendable {
    case focused
    case window(id: WindowSnapshot.ID)
    case frontmost
    case underCursor(point: CGPoint)
    case application(bundleID: String)
}

@CasePathable enum InteractionMode: Equatable, Sendable {
    case idle
    case radial(RadialState)
    case dragging(DragSession)
    case switcher(SwitcherState)
    case zoneEditing(ZoneEditState)
    case swiping(StripSwipeState)

    var isModal: Bool {
        switch self {
        case .switcher, .zoneEditing: true
        case .idle, .radial, .dragging, .swiping: false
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
}

extension TrackpadGestureEvent.Kind {
    var binding: GestureBinding? {
        switch self {
        case .swipe(let direction, let fingers): .swipe(direction: direction, fingerCount: fingers)
        case .pinch(let scale, let fingers) where scale < 1: .pinchIn(fingerCount: fingers)
        case .pinch(let scale, let fingers) where scale > 1: .pinchOut(fingerCount: fingers)
        case .rotation(let angle, let fingers) where angle < 0: .rotateClockwise(fingerCount: fingers)
        case .rotation(let angle, let fingers) where angle > 0: .rotateCounterclockwise(fingerCount: fingers)
        case .pinch, .rotation: nil
        }
    }
}

enum DesktopEvent: Equatable, Sendable {
    case execute(command: WindowCommand, target: WindowTarget = .focused, shiftHeld: Bool = false)
    case input(InputEvent)
    case windowServer(WindowServerEvent)
    case windowObserved(WindowSnapshot)
    case focusObserved(WindowSnapshot.ID?)
    case displaysChanged(displays: [DisplayFrame], activeDisplayID: DisplayFrame.ID?, spacesByDisplay: [UUID: Tagged<Space, UInt64>])
    case radialCycleAdvance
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
    case zoneCycleTab(surface: ZoneSurfaceKey, zoneIndex: Int, order: SortOrder)
    case stashRevealDue(windowID: WindowSnapshot.ID)
    case workspaceLayoutCapture(name: String, id: WorkspaceLayoutSnapshot.ID = .init(UUID()))
    case workspaceLayoutApply(id: WorkspaceLayoutSnapshot.ID)
    case workspaceLayoutSave(WorkspaceLayoutSnapshot)
    case workspaceLayoutDelete(id: WorkspaceLayoutSnapshot.ID)
    case virtualWorkspaceSwitch(slot: Tagged<VirtualWorkspace, Int>)
    case toggleScratchpad(name: String)
    case setSpaceLayoutMode(spaceID: Tagged<Space, UInt64>, mode: LayoutMode)
    case shutdown
}

@CasePathable enum DesktopEffect: Equatable, Sendable {
    case writeFrames([FrameWriteRequest])
    case focusWindow(windowID: WindowSnapshot.ID, pid: pid_t, sameAppHandoff: Bool)
    case warpCursor(CGPoint)
    case setWindowAlpha(windowID: WindowSnapshot.ID, alpha: Float)
    case setWindowTransform(windowID: WindowSnapshot.ID, transform: CGAffineTransform)
    case performSystemCommand(windowID: WindowSnapshot.ID, pid: pid_t, command: SystemWindowCommand)
    case parkWindow(windowID: WindowSnapshot.ID, pid: pid_t, originalFrame: CGRect, displayBounds: CGRect, currentSpaceID: Tagged<Space, UInt64>?)
    case unparkWindow(windowID: WindowSnapshot.ID, targetSpaceID: Tagged<Space, UInt64>?)
    case switchNativeSpace(NativeSpaceTarget)
    case presentRadialMenu(state: RadialState, selection: WindowCommand?)
    case hideRadialMenu
    case presentZonePreview(snapshot: ZonePreviewSnapshot, cursor: CGPoint?)
    case hideZonePreview
    case presentFocusBorder(WindowSnapshot)
    case hideFocusBorder
    case presentStripEdgePeeks(peeks: [StripEdgePeek], displayBounds: CGRect)
    case hideStripEdgePeeks
    case presentSwitcher(SwitcherState)
    case hideSwitcher
    case presentZoneEditor(ZoneEditState)
    case hideZoneEditor
    case flashToast(title: String, subtitle: String?, displayID: DisplayFrame.ID?)
    case launchTarget(target: WorkspaceLaunchTarget, bundleID: String)
    case persistWorkspaceLayout(WorkspaceLayoutSnapshot)
    case deleteWorkspaceLayout(id: WorkspaceLayoutSnapshot.ID)
    case syncWindowNotifications([WindowSnapshot.ID])
    case scheduleStashReveal(windowID: WindowSnapshot.ID, delay: Duration)
    case cancelStashReveal(windowID: WindowSnapshot.ID)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct WindowSnapshot: Identifiable, Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let id: Tagged<Self, CGWindowID>
    public let pid: pid_t
    public let bundleID: String
    public let appName: String
    public internal(set) var title: String
    public internal(set) var frame: CGRect
    public internal(set) var displayID: DisplayFrame.ID
    public internal(set) var spaceID: Tagged<Space, UInt64>
    public internal(set) var role: String?
    public internal(set) var subrole: String?
    public internal(set) var cornerRadii = BezelRadii.uniform(BezelRadii.standardWindowCorner)
    public internal(set) var isMinimized = false
    public internal(set) var isHidden = false
    public internal(set) var isFullscreen = false
    public internal(set) var isSticky = false
    public internal(set) var opacity: Float = 1
    public internal(set) var mruRank = 0
    public internal(set) var creationRank = 0
    public internal(set) var tabGroupID: String?

    // --- [PROJECTIONS]

    var isVisible: Bool { !isMinimized && !isHidden }

    var ruleTarget: RuleTarget { RuleTarget(appBundleID: bundleID, title: title, role: role, subrole: subrole) }

    consuming func with<E: Error>(_ edit: (inout Self) throws(E) -> Void) throws(E) -> Self {
        try edit(&self)
        return self
    }
}

struct ZoneEditState: Equatable, Sendable {
    let surface: ZoneSurfaceKey
    let displayID: DisplayFrame.ID
    let displayBounds: CGRect
    let layout: ZoneLayout
    var selectedZoneIndices: Set<Int> = []
}

struct ZoneSlotKey: Hashable, Sendable {
    let surface: ZoneSurfaceKey
    let zoneIndex: Int
}

struct InZoneTabGroup: Equatable, Sendable {
    let windowIDs: [WindowSnapshot.ID]
    let activeIndex: Int

    init(windowIDs: [WindowSnapshot.ID], activeIndex: Int = 0) {
        self.windowIDs = windowIDs
        self.activeIndex = max(0, min(activeIndex, windowIDs.count - 1))
    }

    var activeWindowID: WindowSnapshot.ID? { windowIDs.dropFirst(activeIndex).first }

    func adding(_ windowID: WindowSnapshot.ID) -> Self {
        windowIDs.firstIndex(of: windowID).map { index in Self(windowIDs: windowIDs, activeIndex: index) } ?? Self(windowIDs: windowIDs + [windowID], activeIndex: windowIDs.count)
    }

    func retaining(where isRetained: (WindowSnapshot.ID) -> Bool) -> Self? {
        let retained = windowIDs.filter(isRetained)
        return retained.isEmpty ? nil : Self(windowIDs: retained, activeIndex: activeWindowID.flatMap(retained.firstIndex(of:)) ?? activeIndex)
    }

    func cycling(_ order: SortOrder) -> Self {
        let step =
            switch order {
            case .forward: 1
            case .reverse: windowIDs.count - 1
            }
        return Self(windowIDs: windowIDs, activeIndex: (activeIndex + step) % max(1, windowIDs.count))
    }
}

public struct StashInteractionPolicy: Hashable, Codable, Sendable {
    public var geometry = StashPolicy.standard
    public var hoverRevealDebounce = Duration.milliseconds(80)
    public var hoverThrottle = Duration.milliseconds(32)
    public var revealOnApplicationActivate = true
    public var restoreOnShutdown = true
}

public struct DesktopPolicy: Hashable, Codable, Sendable {
    // --- [SETTINGS]

    public static let standard = Self()

    public var padding = PaddingPolicy.standard
    public var radialMetrics = RadialMetrics.standard
    public var radialSlotCount = 8
    public var radialSlotCommands: [Int: WindowCommand] = Dictionary(
        uniqueKeysWithValues: zip(0..., [PlacementPreset.topHalf, .topRight, .rightHalf, .bottomRight, .bottomHalf, .bottomLeft, .leftHalf, .topLeft].map(\.command)))
    public var radialCenterCommand: WindowCommand? = PlacementPreset.maximize.command
    public var lockRadialMenuToCenter = false
    public var hideOnNoSelection = false
    public var gestureBindings: [GestureBinding: GestureBinding.Action] = Dictionary(
        uniqueKeysWithValues: product(3...5, DisplayDirection.allCases).map { (count: Int, direction: DisplayDirection) -> (GestureBinding, GestureBinding.Action) in
            (
                .swipe(direction: direction, fingerCount: count),
                (count, direction.axis) == (3, .horizontal) ? .stripViewport(fallback: .tileFocus(direction: direction)) : .execute(.tileFocus(direction: direction))
            )
        })
    public var stripDynamics = StripDynamicsPolicy.standard
    public var stash = StashInteractionPolicy()
    public var switcherProfiles: [SwitcherProfile] = [
        SwitcherProfile(slot: 1, title: "All Windows"), SwitcherProfile(slot: 2, title: "Active App", filter: SwitcherFilter(conditions: [.activeApp])),
        SwitcherProfile(slot: 3, title: "Active Space", filter: SwitcherFilter(conditions: [.activeSpace]), order: .spaceOrder)
    ]
    public var switcherColumns = 4
    public var dragOpacity: Float = 0.65
    public var makeDraggedWindowTransparent = false
    public var restoreWindowFrameOnDrag = false
    public var repositionOnDisplayChange = true
    public var openWindowOnActiveMonitor = false
    public var cursorFollowFocus = false
    public var cooperativeResizeTolerance = 6.0
    public var minimumWindowSize = CGSize(width: 100, height: 100)
    public var flashDuration = Duration.milliseconds(1_200)
    public var defaultLayoutMode = LayoutMode.float

    // --- [LIMITS]

    mutating func clamp() {
        radialSlotCount = max(1, radialSlotCount)
        switcherProfiles = switcherProfiles.isEmpty ? Self.standard.switcherProfiles : switcherProfiles
        switcherColumns = max(1, switcherColumns)
        dragOpacity = dragOpacity.clamped(to: 0.1...1)
        cooperativeResizeTolerance = max(0, cooperativeResizeTolerance)
        minimumWindowSize = CGSize(width: max(1, minimumWindowSize.width), height: max(1, minimumWindowSize.height))
        flashDuration = max(.zero, flashDuration)
        stash.hoverRevealDebounce = max(.zero, stash.hoverRevealDebounce)
        stash.hoverThrottle = max(.zero, stash.hoverThrottle)
    }
}

struct DesktopState: Equatable, Sendable {
    // --- [PROPERTIES]

    var displays: [DisplayFrame] = []
    var activeDisplayID: DisplayFrame.ID?
    var activeSpaceByDisplay: [UUID: Tagged<Space, UInt64>] = [:]
    var windows: [WindowSnapshot.ID: WindowSnapshot] = [:]
    var focusedWindowID: WindowSnapshot.ID?
    var layoutModes: [Tagged<Space, UInt64>: LayoutMode] = [:]
    var tilingWorkspaces: [Tagged<Space, UInt64>: TilingWorkspace<WindowSnapshot.ID>] = [:]
    var stripWorkspaces: [Tagged<Space, UInt64>: StripWorkspace<WindowSnapshot.ID>] = [:]
    var ledger = WindowLedger<WindowSnapshot.ID>()
    var cycles = CycleProgressStore<WindowSnapshot.ID, String, WindowCommand, UUID>()
    var stash = StashLedger<WindowSnapshot.ID>()
    var pendingStashReveals: Set<WindowSnapshot.ID> = []
    var deferredUnstashFrames: [WindowSnapshot.ID: CGRect] = [:]
    var lastStashHoverTimestamp: Duration?
    var zones = ZoneStore()
    var zoneTabs: [ZoneSlotKey: InZoneTabGroup] = [:]
    var rules = RuleMatcher()
    var consumedOneShotRuleIDs: Set<UUID> = []
    var scratchpads: [String: WindowSnapshot.ID] = [:]
    var workspaceLayouts: [WorkspaceLayoutSnapshot.ID: WorkspaceLayoutSnapshot] = [:]
    var virtualWorkspaces: [Tagged<VirtualWorkspace, Int>: Set<WindowSnapshot.ID>] = [:]
    var activeVirtualWorkspace: Tagged<VirtualWorkspace, Int> = 1
    var bindings = BindingStore<SystemShortcut>()
    var interactionMode = InteractionMode.idle
    var policy = DesktopPolicy.standard
    var nextMRURank = 1
    var nextCreationRank = 1

    // --- [DISPLAYS]

    var activeDisplay: DisplayFrame? { activeDisplayID.flatMap(display(id:)) ?? displays.first(where: \.isMain) ?? displays.first }

    var activeSpaceID: Tagged<Space, UInt64>? { activeDisplay.flatMap { display in activeSpaceByDisplay[display.uuid] } ?? activeSpaceByDisplay.values.first }

    func display(id: DisplayFrame.ID) -> DisplayFrame? { displays.first { display in display.id == id } }

    func display(uuid: UUID) -> DisplayFrame? { displays.first { display in display.uuid == uuid } }

    func display(containing point: CGPoint) -> DisplayFrame? {
        displays.first { display in display.isUsable && display.bounds.contains(point) } ?? DisplayFrame.greatestOverlap(for: CGRect(origin: point, size: CGSize(width: 1, height: 1)), in: displays)
            ?? activeDisplay
    }

    func display(for window: WindowSnapshot) -> DisplayFrame? { display(id: window.displayID) ?? DisplayFrame.greatestOverlap(for: window.frame, in: displays) ?? activeDisplay }

    func surfaceKey(for display: DisplayFrame) -> ZoneSurfaceKey { ZoneSurfaceKey(displayUUID: display.uuid, spaceID: activeSpaceByDisplay[display.uuid] ?? 0) }

    func layoutMode(for spaceID: Tagged<Space, UInt64>) -> LayoutMode { layoutModes[spaceID] ?? policy.defaultLayoutMode }

    func canvas(of spaceID: Tagged<Space, UInt64>?) -> (spaceID: Tagged<Space, UInt64>, mode: LayoutMode, display: DisplayFrame, bounds: CGRect)? {
        spaceID.flatMap { id in
            displays.first { display in activeSpaceByDisplay[display.uuid] == id }.map { display in (id, layoutMode(for: id), display, display.paddedBounds(using: policy.padding)) }
        }
    }

    // --- [WINDOWS]

    var orderedWindows: [WindowSnapshot] { windows.values.sorted(by: Self.precedes) }

    var frontmostWindow: WindowSnapshot? { firstWindow(where: \.isVisible) }

    func resolveWindow(for target: WindowTarget) -> WindowSnapshot? {
        switch target {
        case .focused: focusedWindowID.flatMap { id in windows[id] } ?? frontmostWindow
        case .window(let id): windows[id]
        case .frontmost: frontmostWindow
        case .underCursor(let point): firstWindow { window in window.isVisible && window.frame.contains(point) }
        case .application(let bundleID): firstWindow { window in window.bundleID == bundleID }
        }
    }

    private func firstWindow(where predicate: @escaping (WindowSnapshot) -> Bool) -> WindowSnapshot? { windows.values.lazy.filter(predicate).min(by: Self.precedes) }

    private static func precedes(_ lhs: WindowSnapshot, _ rhs: WindowSnapshot) -> Bool { (lhs.mruRank, lhs.id) < (rhs.mruRank, rhs.id) }

    // --- [FOCUS_BORDER]

    var focusBorder: DesktopEffect { focusedWindowID.flatMap { id in windows[id] }.flatMap { window in window.isVisible ? DesktopEffect.presentFocusBorder(window) : nil } ?? .hideFocusBorder }

    func focusBorder(affecting windowIDs: Set<WindowSnapshot.ID>) -> [DesktopEffect] { focusedWindowID.map { id in windowIDs.contains(id) } == true ? [focusBorder] : [] }
}
