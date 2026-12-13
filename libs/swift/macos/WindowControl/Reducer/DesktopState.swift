internal import Algorithms
internal import CasePaths
public import CoreGraphics
public import Desktop
internal import Encoding
public import Foundation
public import Interface
public import Keyboard
internal import Processes
public import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public enum LayoutMode: String, Hashable, Codable, Sendable, CaseIterable {
    case float
    case bsp
    case dwindle
    case containers
    case strip
}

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
    case capturingWorkspace(DesktopCaptureEditorModel<WindowSnapshot.ID>)
    case swiping(StripSwipeState)

    var isModal: Bool {
        switch self {
        case .switcher, .zoneEditing, .capturingWorkspace: true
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
    case windowsObserved([WindowSnapshot])
    case applicationsObserved([SwitcherApplication])
    case settingsChanged(WindowSettings)
    case keyboardLayoutChanged
    case frontmostChanged(pid_t?)
    case focusObserved(WindowSnapshot.ID?)
    case displaysChanged(displays: [DisplayFrame], activeDisplayID: DisplayFrame.ID?, spacesByDisplay: [UUID: Tagged<Space, UInt64>], managed: Set<ZoneSurfaceKey> = [])
    case radialCycleAdvance
    case cooperativeResize(windowID: WindowSnapshot.ID, proposedFrame: CGRect)
    case switcherInteraction(session: UInt64, action: SwitcherInteraction)
    case stripMotionTick(workspace: LogicalWorkspaceKey, motion: StripMotion, elapsed: Double)
    case stripCentered(workspace: LogicalWorkspaceKey, columnID: UUID)
    case tabSelected(workspace: LogicalWorkspaceKey, member: WindowSnapshot)
    case zoneEditUpdate(layout: ZoneLayout, selectedIndices: Set<Int>)
    case zoneEditCommit
    case zoneEditCancel
    case workspaceCaptureCancel
    case workspacePlacementExpired(revision: UInt64)
    case stashRevealDue(windowID: WindowSnapshot.ID)
    case shutdown
}

@CasePathable enum DesktopEffect: Equatable, Sendable {
    case animateStrip(workspace: LogicalWorkspaceKey, motion: StripMotion)
    case writeFrames([FrameWriteRequest])
    case focusWindow(windowID: WindowSnapshot.ID, pid: pid_t, sameAppHandoff: Bool)
    case activateApplication(pid: pid_t)
    case hideApplication(pid: pid_t)
    case quitApplication(pid: pid_t)
    case warpCursor(CGPoint)
    case setWindowAlpha(windowID: WindowSnapshot.ID, alpha: Float)
    case performSystemCommand(windowID: WindowSnapshot.ID, pid: pid_t, command: SystemWindowCommand)
    case parkWindow(windowID: WindowSnapshot.ID, displayBounds: CGRect, requiringSpace: Bool = false)
    case unparkWindow(windowID: WindowSnapshot.ID, targetSpaceID: Tagged<Space, UInt64>?)
    case switchNativeSpace(NativeSpaceTarget)
    case presentRadialMenu(state: RadialState, selection: WindowCommand?, canAdvance: Bool)
    case hideRadialMenu
    case presentZonePreview(snapshot: ZonePreviewSnapshot, cursor: CGPoint?)
    case hideZonePreview
    case presentFocusBorder(WindowSnapshot)
    case hideFocusBorder
    case refreshWorkspaceNavigation(LogicalWorkspaceKey)
    case hideWorkspaceNavigation
    case presentSwitcher(SwitcherState)
    case hideSwitcher
    case presentZoneEditor(ZoneEditState)
    case hideZoneEditor
    case presentWorkspaceCapture(DesktopCaptureEditorModel<WindowSnapshot.ID>)
    case hideWorkspaceCapture
    case flashToast(title: String, subtitle: String?, displayID: DisplayFrame.ID?)
    case launchTarget(target: WorkspaceLaunchTarget, bundleID: String)
    case scheduleWorkspacePlacementExpiry(revision: UInt64, delay: Duration)
    case persistWorkspaceLayout(WorkspaceLayoutSnapshot)
    case deleteWorkspaceLayout(id: WorkspaceLayoutSnapshot.ID)
    case syncWindowNotifications([WindowSnapshot.ID])
    case reconcileHotKeys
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
    public internal(set) var nativeMembershipConfirmed = true
    public internal(set) var role: String?
    public internal(set) var subrole: String?
    public internal(set) var cornerRadii = BezelRadii.uniform(BezelRadii.standardWindowCorner)
    public internal(set) var isMinimized = false
    public internal(set) var isHidden = false
    public internal(set) var isFullscreen = false
    public internal(set) var isSticky = false
    public internal(set) var opacity: Float = 1
    public internal(set) var mruRank = 0
    public internal(set) var stackingOrder = Int.max
    public internal(set) var creationRank = 0
    public internal(set) var tabGroupID: String?
    var process: ProcessInstance?
    public internal(set) var documentURL: URL?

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

    public init() {}
}

public struct DesktopPolicy: Hashable, Codable, Sendable {
    // --- [DEFAULTS]

    public struct Defaults: Hashable, Codable, Sendable {
        public static let standard = Self()

        public var minimumDragOpacity: Float = 0.1
        public var minimumRuleOpacity = 0.05
        public var directionalProjectionThreshold: CGFloat = 0.5

        public init() {}
    }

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
            (.swipe(direction: direction, fingerCount: count), count == 3 ? .stripViewport(fallback: .tileFocus(direction: direction)) : .execute(.tileFocus(direction: direction)))
        })
    public var stripDynamics = StripDynamicsPolicy.standard
    public var stripLayout = StripLayoutPolicy.standard
    public var maximumTileStack = 32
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
    public var spaceSwitchTimeout = Duration.milliseconds(250)
    public var focusHandoffDelay = Duration.milliseconds(12)
    public var focusVerificationTimeout = Duration.milliseconds(250)
    public var focusVerificationInterval = Duration.milliseconds(16)
    public var windowReadinessTimeout = Duration.seconds(15)

    public init() {}

    // --- [LIMITS]

    mutating func clamp() {
        radialSlotCount = max(1, radialSlotCount)
        switcherProfiles = switcherProfiles.isEmpty ? Self.standard.switcherProfiles : switcherProfiles
        switcherColumns = max(1, switcherColumns)
        maximumTileStack = max(1, maximumTileStack)
        dragOpacity = min(max(dragOpacity, Defaults.standard.minimumDragOpacity), 1)
        cooperativeResizeTolerance = max(0, cooperativeResizeTolerance)
        minimumWindowSize = CGSize(width: max(1, minimumWindowSize.width), height: max(1, minimumWindowSize.height))
        flashDuration = max(.zero, flashDuration)
        spaceSwitchTimeout = max(.zero, spaceSwitchTimeout)
        focusHandoffDelay = max(.zero, focusHandoffDelay)
        focusVerificationTimeout = max(.zero, focusVerificationTimeout)
        focusVerificationInterval = focusVerificationInterval > .zero ? focusVerificationInterval : Self.standard.focusVerificationInterval
        windowReadinessTimeout = max(.zero, windowReadinessTimeout)
        stash.hoverRevealDebounce = max(.zero, stash.hoverRevealDebounce)
        stash.hoverThrottle = max(.zero, stash.hoverThrottle)
    }
}

struct DesktopState: Equatable, Sendable {
    // --- [PROPERTIES]

    var displays: [DisplayFrame] = []
    var activeDisplayID: DisplayFrame.ID?
    var managedSurfaces: Set<ZoneSurfaceKey> = []
    var activeSpaceByDisplay: [UUID: Tagged<Space, UInt64>] = [:]
    var windows: [WindowSnapshot.ID: WindowSnapshot] = [:]
    var applications: [SwitcherApplication] = []
    var focusedWindowID: WindowSnapshot.ID?
    var frontmostPID: pid_t?
    var switcherGeneration: UInt64 = 0
    var pendingActivation: WorkspaceActivation?
    var layoutWorkspaces: [LogicalWorkspaceKey: LogicalWorkspace] = [:]
    var activeWorkspaceSlots: [ZoneSurfaceKey: Tagged<VirtualWorkspace, Int>] = [:]
    var windowMembership: [WindowSnapshot.ID: LogicalWorkspaceKey] = [:]
    var layoutParkedWindows: Set<WindowSnapshot.ID> = []
    var ledger = WindowLedger<WindowSnapshot.ID>()
    var cycles = CycleProgressStore<WindowSnapshot.ID, String, WindowCommand, UUID>()
    var stash = StashLedger<WindowSnapshot.ID>()
    var pendingStashReveals: Set<WindowSnapshot.ID> = []
    var deferredUnstashFrames: [WindowSnapshot.ID: CGRect] = [:]
    var deferredStashEdges: [WindowSnapshot.ID: DisplayDirection] = [:]
    var lastStashHoverTimestamp: Duration?
    var zoneTabs: [ZoneSlotKey: InZoneTabGroup] = [:]
    var consumedOneShotRuleIDs: Set<UUID> = []
    var scratchpads: [String: WindowSnapshot.ID] = [:]
    var workspaceLayouts: [WorkspaceLayoutSnapshot.ID: WorkspaceLayoutSnapshot] = [:]
    var workspacePlacementRevision: UInt64 = 0
    var pendingWorkspacePlacement: WorkspacePlacementPlan?
    var interactionMode = InteractionMode.idle {
        didSet {
            switch (oldValue, interactionMode) {
            case (.idle, .idle), (.swiping, .swiping), (.radial, .radial): ()
            default: activeGesture = nil
            }
        }
    }
    var activeGesture: TrackpadGestureEvent?
    var settings = WindowSettings.default
    var bindings = BindingStore<SystemShortcut>()
    var nextMRURank = 1
    var nextCreationRank = 1

    var zones: ZoneStore {
        get { settings.zones }
        set { settings.zones = newValue }
    }

    var rules: RuleMatcher {
        get { settings.rules }
        set { settings.rules = newValue }
    }

    var policy: DesktopPolicy {
        get { settings.policy }
        set { settings.policy = newValue }
    }

    // --- [DISPLAYS]

    var activeDisplay: DisplayFrame? { activeDisplayID.flatMap(display(id:)) ?? displays.first(where: \.isMain) ?? displays.first }

    var activeSpaceID: Tagged<Space, UInt64>? { activeDisplay.flatMap { display in activeSpaceByDisplay[display.uuid] } ?? activeSpaceByDisplay.values.first }

    func display(id: DisplayFrame.ID) -> DisplayFrame? { displays.first { display in display.id == id } }

    func display(uuid: UUID) -> DisplayFrame? { displays.first { display in display.uuid == uuid } }

    func display(containing point: CGPoint) -> DisplayFrame? { DisplayFrame.containing(point, in: displays) ?? activeDisplay }

    func display(for window: WindowSnapshot) -> DisplayFrame? { display(id: window.displayID) ?? DisplayFrame.greatestOverlap(for: window.frame, in: displays) ?? activeDisplay }

    func surfaceKey(for display: DisplayFrame) -> ZoneSurfaceKey { ZoneSurfaceKey(displayUUID: display.uuid, spaceID: activeSpaceByDisplay[display.uuid] ?? 0) }

    // --- [WINDOWS]

    var orderedWindows: [WindowSnapshot] { windows.values.sorted(by: Self.precedes) }

    var frontmostWindow: WindowSnapshot? { firstWindow { isProjectedVisible($0) } }

    func resolveWindow(for target: WindowTarget) -> WindowSnapshot? {
        switch target {
        case .focused: focusedWindowID.flatMap { windows[$0] }.flatMap { window in isProjectedVisible(window) && (frontmostPID == nil || window.pid == frontmostPID) ? window : nil }
        case .window(let id): windows[id]
        case .frontmost: frontmostWindow
        case .underCursor(let point): firstWindow { window in isProjectedVisible(window) && window.frame.contains(point) }
        case .application(let bundleID): firstWindow { window in window.bundleID == bundleID && isProjectedVisible(window) }
        }
    }

    private func firstWindow(where predicate: @escaping (WindowSnapshot) -> Bool) -> WindowSnapshot? {
        windows.values.lazy.filter(predicate).min { lhs, rhs in (lhs.stackingOrder, lhs.mruRank, lhs.id) < (rhs.stackingOrder, rhs.mruRank, rhs.id) }
    }

    private static func precedes(_ lhs: WindowSnapshot, _ rhs: WindowSnapshot) -> Bool { (lhs.mruRank, lhs.id) < (rhs.mruRank, rhs.id) }

    // --- [FOCUS_BORDER]

    var focusBorder: DesktopEffect {
        focusedWindowID.flatMap { id in windows[id] }.flatMap { window in isProjectedVisible(window) ? DesktopEffect.presentFocusBorder(window) : nil } ?? .hideFocusBorder
    }

    func focusBorder(affecting windowIDs: Set<WindowSnapshot.ID>) -> [DesktopEffect] { focusedWindowID.map { id in windowIDs.contains(id) } == true ? [focusBorder] : [] }
}
