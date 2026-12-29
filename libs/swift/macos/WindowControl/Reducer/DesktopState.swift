internal import Algorithms
internal import CasePaths
public import Containers
public import CoreGraphics
public import Desktop
public import Encoding
public import Foundation
internal import IdentifiedCollections
public import Interface
public import Keyboard
internal import OrderedCollections
internal import Pointer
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
    case instance(id: UUID)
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

    case swipe(direction: Direction, fingerCount: Int)
    case pinchIn(fingerCount: Int)
    case pinchOut(fingerCount: Int)
    case rotateClockwise(fingerCount: Int)
    case rotateCounterclockwise(fingerCount: Int)
}

enum DesktopEvent: Equatable, Sendable {
    case execute(command: WindowCommand, target: WindowTarget = .focused, shiftHeld: Bool = false)
    case input(InputEvent)
    case windowServer(WindowServerEvent)
    case windowObserved(WindowSnapshot)
    case windowsObserved([WindowSnapshot])
    case windowsReordered([WindowSnapshot.ID])
    case applicationsObserved([SwitcherApplication])
    case settingsChanged(WindowSettings)
    case keyboardLayoutChanged([KeyboardLayout])
    case frontmostChanged(pid_t?)
    case focusObserved(WindowSnapshot.ID?)
    case displaysChanged(displays: [Display], activeDisplayID: Display.ID?, spacesByDisplay: [UUID: Tagged<Space, UInt64>], managed: OrderedSet<ZoneSurfaceKey> = [], dock: ProcessInstance? = nil)
    case stripMotionTick(workspace: LogicalWorkspaceKey, motion: StripMotion, elapsed: Double)
    case stripCentered(workspace: LogicalWorkspaceKey, columnID: UUID)
    case tabSelected(workspace: LogicalWorkspaceKey, member: WindowSnapshot)
    case interactionCancelled
    case workspacePlacementExpired(revision: UInt64)
    case stashRevealDue(windowID: WindowSnapshot.ID)
    case hoverFocusDue(windowID: WindowSnapshot.ID, isReachable: Bool)
    case shutdown
}

@CasePathable enum DesktopEffect: Equatable, Sendable {
    case writeFrames([FrameWriteRequest])
    case focusWindow(windowID: WindowSnapshot.ID, pid: pid_t, sameAppHandoff: Bool, raises: Bool = true)
    case activateApplication(pid: pid_t)
    case hideApplication(pid: pid_t)
    case quitApplication(pid: pid_t)
    case warpCursor(CGPoint)
    case setWindowAlpha(windowID: WindowSnapshot.ID, pid: pid_t, ownerConnection: Int32?, creationRank: Int, alpha: Float)
    case performSystemCommand(windowID: WindowSnapshot.ID, pid: pid_t, command: SystemWindowCommand)
    case parkWindow(windowID: WindowSnapshot.ID, displayBounds: CGRect, requiringSpace: Bool = false)
    case unparkWindow(windowID: WindowSnapshot.ID, targetSpaceID: Tagged<Space, UInt64>?)
    case moveWindowToSpace(window: WindowSnapshot, destination: LogicalWorkspaceKey)
    case switchNativeSpace(NativeSpaceTarget)
    case flashToast(title: String, subtitle: String?, displayID: Display.ID?)
    case launchTarget(target: WorkspaceLaunchTarget, bundleID: String)
    case persistWorkspaceLayout(WorkspaceLayoutSnapshot)
    case deleteWorkspaceLayout(id: WorkspaceLayoutSnapshot.ID)
    case reconcileHotKeys
}

enum FocusCause: Sendable {
    case command
    case pointer(raises: Bool)
}

struct HoveredWindow: Equatable, Sendable {
    var window: WindowSnapshot.ID?
    var spaces: [UUID: Tagged<Space, UInt64>] = [:]
}

enum DesktopTimer: Hashable, Sendable {
    case stashReveal(WindowSnapshot.ID)
    case hoverFocus(WindowSnapshot.ID)
    case placementExpiry(revision: UInt64)
    case stripMotion(LogicalWorkspaceKey, revision: UInt64)
}

public struct WindowSnapshot: Editable, Identifiable, Hashable, Codable, Sendable {
    public let id: Tagged<Self, CGWindowID>
    public internal(set) var instance: UUID?
    public let pid: pid_t
    public let bundleID: String
    public let appName: String
    public internal(set) var title: String
    public internal(set) var frame: CGRect
    public internal(set) var displayID: Display.ID
    public internal(set) var spaceID: Tagged<Space, UInt64>
    public internal(set) var nativeMembershipConfirmed = true
    public internal(set) var role: String?
    public internal(set) var subrole: String?
    public internal(set) var cornerRadii: BezelRadii
    public internal(set) var isMinimized = false
    public internal(set) var isHidden = false
    public internal(set) var isFullscreen = false
    public internal(set) var isSticky = false
    var stickyByRule: Bool?
    public internal(set) var opacity: Float = 1
    public internal(set) var mruRank = 0
    public internal(set) var stackingOrder = Int.max
    public internal(set) var creationRank = 0
    public internal(set) var tabGroupID: String?
    var process: ProcessInstance?
    var ownerConnection: Int32?
    public internal(set) var documentURL: URL?

    var isVisible: Bool { !isMinimized && !isHidden }

    var ruleTarget: RuleTarget { RuleTarget(appBundleID: bundleID, title: title, role: role, subrole: subrole) }

    func matches(_ record: WindowRecord) -> Bool { id.rawValue == record.id && pid == record.ownerPID && (ownerConnection == nil || ownerConnection == record.ownerConnection) }

    func matches(_ other: Self) -> Bool {
        id == other.id && pid == other.pid && (instance == nil || other.instance == nil || instance == other.instance) && (process == nil || other.process == nil || process == other.process)
            && (ownerConnection == nil || other.ownerConnection == nil || ownerConnection == other.ownerConnection)
    }

}

struct ManagedWindow: Equatable, Sendable {
    var home: LogicalWorkspaceKey?
    var isParked = false
    var scratchpads: Set<String> = []
    var history: WindowHistory?
    var cycle = CycleProgress<String, WindowCommand, UUID>()
    var awaitsReveal = false
    var releaseFrame: CGRect?
    var pendingEdge: Direction?
}

struct ZoneEditState: Equatable, Sendable {
    let surface: ZoneSurfaceKey
    let displayID: Display.ID
    let displayBounds: CGRect
    var layout: ZoneLayout?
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
    public var geometry = StashPolicy()
    @Seconds public var hoverRevealDebounce = Duration.milliseconds(80)
    @Seconds public var hoverThrottle = Duration.milliseconds(32)
    public var revealOnApplicationActivate = true
    public var restoreOnShutdown = true

    public init() {}
}

public struct HoverFocusPolicy: Hashable, Codable, Sendable {
    @Seconds public var delay = Duration.milliseconds(150)
    public var raises = false

    public init() {}
}

public struct DesktopPolicy: Hashable, Codable, Sendable {
    public static let standard = Self()

    private static let radialCommands = [Direction.up, .right, .down, .left, .up].adjacentPairs().flatMap { edge, next -> [WindowCommand] in
        let column = max(0, edge.step.dx + next.step.dx)
        let row = max(0, edge.step.dy + next.step.dy)
        return [.place(.half(edge)), PlacementPreset.grid(cell: GridCell(columns: 2, rows: 2, column: column, row: row)).command]
    }

    public var padding = PaddingPolicy()
    public var radialMetrics = RadialMetrics.standard
    public var radialSlotCount = Self.radialCommands.count
    public var radialSlotCommands = Dictionary(uniqueKeysWithValues: zip(Self.radialCommands.indices, Self.radialCommands))
    public var radialCenterCommand: WindowCommand? = PlacementPreset.maximize.command
    public var lockRadialMenuToCenter = false
    public var hideOnNoSelection = false
    public var gestureBindings: [GestureBinding: GestureBinding.Action] = {
        let stripFingers = 3
        let fingers = MultitouchPolicy.default.supportedFingerCounts.filter { $0 >= stripFingers }
        return Dictionary(
            uniqueKeysWithValues: product(fingers, Direction.allCases).map { count, direction -> (GestureBinding, GestureBinding.Action) in
                let command = WindowCommand.tile(.focus(direction: direction))
                return (.swipe(direction: direction, fingerCount: count), count == stripFingers ? .stripViewport(fallback: command) : .execute(command))
            })
    }()
    public var stripDynamics = StripDynamicsPolicy()
    public var stripLayout = StripLayoutPolicy()
    public var maximumTileStack = 32
    public var stash = StashInteractionPolicy()
    public var switcherProfiles: [SwitcherProfile] = [
        SwitcherProfile(slot: 1, title: "All Windows"), SwitcherProfile(slot: 2, title: "Active App", filter: SwitcherFilter(conditions: [.activeApp])),
        SwitcherProfile(slot: 3, title: "Active Space", filter: SwitcherFilter(conditions: [.activeSpace]), order: .spaceOrder)
    ]
    public var switcherColumns = 4
    public var dragOpacity: Float = 0.65
    public var minimumDragOpacity: Float = 0.1
    public var minimumRuleOpacity = 0.05
    public var directionalProjectionThreshold: CGFloat = 0.5
    public var makeDraggedWindowTransparent = false
    public var restoreWindowFrameOnDrag = false
    public var repositionOnDisplayChange = true
    public var displayOrder = DisplaySelector.Order.clockwise
    public var wrapDisplays = true
    public var cascade = WindowArrangement.Cascade()
    public var fallbackWindowCornerRadii = BezelRadii.uniform(16)
    public var undoDepth = 128
    public var openWindowOnActiveMonitor = false
    public var cursorFollowFocus = false
    public var hoverFocus: HoverFocusPolicy?
    public var cooperativeResizeTolerance = 6.0
    public var minimumWindowSize = CGSize(width: 100, height: 100)
    @Seconds public var flashDuration = Duration.milliseconds(1_200)
    @Seconds public var flashDurationPerWord = Duration.milliseconds(400)
    public var defaultLayoutMode = LayoutMode.float
    @Seconds public var spaceSwitchTimeout = Duration.milliseconds(250)
    @Seconds public var focusHandoffDelay = Duration.milliseconds(40)
    @Seconds public var focusVerificationTimeout = FocusVerification.standard.timeout
    @Seconds public var focusVerificationInterval = FocusVerification.standard.interval
    @Seconds public var windowReadinessTimeout = Duration.seconds(15)

    public init() {}

    func flashDuration(reading text: String) -> Duration { flashDuration > .zero ? max(flashDuration, flashDurationPerWord * text.split(whereSeparator: \.isWhitespace).count) : flashDuration }

    var strip: StripLayoutPolicy {
        var strip = stripLayout
        strip.gap = strip.gap ?? padding.windowGap
        return strip
    }

    var focusVerification: FocusVerification { FocusVerification(timeout: focusVerificationTimeout, interval: focusVerificationInterval) }

    mutating func clamp() {
        radialSlotCount = max(1, radialSlotCount)
        switcherProfiles = switcherProfiles.isEmpty ? Self.standard.switcherProfiles : switcherProfiles
        switcherColumns = max(1, switcherColumns)
        maximumTileStack = max(1, maximumTileStack)
        minimumDragOpacity = min(1, max(0, minimumDragOpacity))
        minimumRuleOpacity = min(1, max(0, minimumRuleOpacity))
        directionalProjectionThreshold = max(0, directionalProjectionThreshold)
        dragOpacity = min(1, max(minimumDragOpacity, dragOpacity))
        cooperativeResizeTolerance = max(0, cooperativeResizeTolerance)
        minimumWindowSize = CGSize(width: max(1, minimumWindowSize.width), height: max(1, minimumWindowSize.height))
        flashDuration = max(.zero, flashDuration)
        flashDurationPerWord = max(.zero, flashDurationPerWord)
        spaceSwitchTimeout = max(.zero, spaceSwitchTimeout)
        focusHandoffDelay = max(.zero, focusHandoffDelay)
        focusVerificationTimeout = max(.zero, focusVerificationTimeout)
        focusVerificationInterval = focusVerificationInterval > .zero ? focusVerificationInterval : Self.standard.focusVerificationInterval
        windowReadinessTimeout = max(.zero, windowReadinessTimeout)
        stash.hoverRevealDebounce = max(.zero, stash.hoverRevealDebounce)
        stash.hoverThrottle = max(.zero, stash.hoverThrottle)
        let hoverDelay = hoverFocus?.delay ?? .zero
        hoverFocus?.delay = max(.zero, hoverDelay)
    }
}

struct DesktopState: Equatable, Sendable {
    var displays: [Display] = []
    var activeDisplayID: Display.ID?
    var managedSurfaces: OrderedSet<ZoneSurfaceKey> = []
    var activeSpaceByDisplay: [UUID: Tagged<Space, UInt64>] = [:]
    var isMissionControlActive = false
    var windows: [WindowSnapshot.ID: WindowSnapshot] = [:]
    var applications: [SwitcherApplication] = []
    var focusedWindowID: WindowSnapshot.ID?
    var frontmostPID: pid_t?
    var unresponsive: Set<pid_t> = []
    var switcherGeneration: UInt64 = 0
    var pendingActivation: WorkspaceActivation?
    var layoutWorkspaces: [LogicalWorkspaceKey: LogicalWorkspace] = [:]
    var activeWorkspaceSlots: [ZoneSurfaceKey: Tagged<VirtualWorkspace, Int>] = [:]
    var stash: IdentifiedArrayOf<StashedWindow<WindowSnapshot.ID>> = []
    var managed: [WindowSnapshot.ID: ManagedWindow] = [:]
    var lastStashHoverTimestamp: Duration?
    var zoneTabs: [ZoneSlotKey: InZoneTabGroup] = [:]
    var consumedOneShotRuleIDs: Set<UUID> = []
    var hover = HoveredWindow()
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

    var activeDisplay: Display? { activeDisplayID.flatMap(display(id:)) ?? displays.first(where: \.isMain) ?? displays.first }

    var activeSpaceID: Tagged<Space, UInt64>? { activeDisplay.flatMap { display in activeSpaceByDisplay[display.uuid] } }

    func display(id: Display.ID) -> Display? { displays[id: id] }

    func display(uuid: UUID) -> Display? { displays[uuid: uuid] }

    func display(containing point: CGPoint) -> Display? { displays.display(at: point) ?? activeDisplay }

    func display(for window: WindowSnapshot) -> Display? { display(id: window.displayID) ?? displays.display(holding: window.frame) ?? activeDisplay }

    func surfaceKey(for display: Display) -> ZoneSurfaceKey { ZoneSurfaceKey(displayUUID: display.uuid, spaceID: activeSpaceByDisplay[display.uuid] ?? 0) }

    // --- [MANAGEMENT]

    var parkedWindows: Set<WindowSnapshot.ID> { Set(managed.filter { _, window in window.isParked }.keys) }

    var releaseFrames: [WindowSnapshot.ID: CGRect] { managed.compactMapValues(\.releaseFrame) }

    func isScratchpad(_ id: WindowSnapshot.ID) -> Bool { managed[id]?.scratchpads.isEmpty == false }

    func scratchpad(named name: String) -> WindowSnapshot? { managed.first { _, window in window.scratchpads.contains(name) }.flatMap { id, _ in windows[id] } }

    mutating func assignScratchpad(_ name: String, to id: WindowSnapshot.ID) {
        managed.keys.forEach { other in managed[other]?.scratchpads.remove(name) }
        managed[id, default: ManagedWindow()].scratchpads.insert(name)
    }

    mutating func forgetParking(_ released: some Sequence<WindowSnapshot.ID>) {
        released.forEach { id in
            managed[id]?.isParked = false
            windows[id]?.nativeMembershipConfirmed = false
        }
    }

    // --- [WINDOWS]

    var orderedWindows: [WindowSnapshot] { windows.values.sorted(by: Self.precedes) }

    static func precedes(_ lhs: WindowSnapshot, _ rhs: WindowSnapshot) -> Bool { (lhs.mruRank, lhs.id) < (rhs.mruRank, rhs.id) }

    var frontmostWindow: WindowSnapshot? { firstWindow { _ in true } }

    func resolveWindow(for target: WindowTarget) -> WindowSnapshot? {
        switch target {
        case .focused: focusedWindowID.flatMap { windows[$0] }.flatMap { window in isProjectedVisible(window) && (frontmostPID == nil || window.pid == frontmostPID) ? window : nil }
        case .window(let id): windows[id]
        case .instance(let id): windows.values.first { $0.instance == id }
        case .frontmost: frontmostWindow
        case .underCursor(let point): firstWindow { window in window.frame.contains(point) }
        case .application(let bundleID): firstWindow { window in window.bundleID == bundleID }
        }
    }

    private func firstWindow(where predicate: (WindowSnapshot) -> Bool) -> WindowSnapshot? { projectedWindows(where: predicate).min { lhs, rhs in lhs.stackingOrder < rhs.stackingOrder } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {
    var timers: Set<DesktopTimer> {
        let motions = layoutWorkspaces.compactMap { key, workspace in workspace.stripMotion.map { motion in DesktopTimer.stripMotion(key, revision: motion.revision) } }
        let placement = pendingWorkspacePlacement.flatMap { plan in plan.hasPending ? DesktopTimer.placementExpiry(revision: plan.revision) : nil }
        return Set(managed.filter { _, window in window.awaitsReveal }.keys.map(DesktopTimer.stashReveal) + motions + [placement, hover.window.map(DesktopTimer.hoverFocus)].compactMap(\.self))
    }

    mutating func endHiddenMotions() {
        layoutWorkspaces.keys.filter { key in layoutWorkspaces[key]?.stripMotion != nil && !isWorkspaceVisible(key) }.forEach { key in layoutWorkspaces[key]?.stripMotion = nil }
    }

    var readsPointer: Bool {
        switch interactionMode {
        case .radial: true
        case .idle: !stash.isEmpty || policy.hoverFocus != nil
        case .swiping: !stash.isEmpty
        case .dragging, .switcher, .zoneEditing, .capturingWorkspace: false
        }
    }
}

extension TapContext.Desktop {
    init(_ state: DesktopState) {
        let surfaces = state.displays.map { display in (id: display.id, key: state.surfaceKey(for: display)) }
        self.init(
            modalLayerActive: state.interactionMode.isModal, switcher: state.interactionMode[case: \.switcher]?.input, bindings: state.bindings, displays: state.displays,
            creationRanks: state.windows.mapValues(\.creationRank),
            zones: Dictionary(uniqueKeysWithValues: surfaces.compactMap { surface in state.zones.layout(for: surface.key).map { layout in (surface.id, layout) } }),
            dropZones: Dictionary(
                uniqueKeysWithValues: surfaces.compactMap { surface in
                    switch state.layoutMode(for: state.workspaceKey(on: surface.key)) {
                    case .bsp, .dwindle, .containers: (surface.id, .preferred)
                    case .float, .strip: nil
                    }
                }))
    }
}

extension DesktopEvent {
    init(_ topology: DisplayTopology) {
        let surfaces = topology.managedSpaces.flatMap { uuid, spaces in spaces.map { space in ZoneSurfaceKey(displayUUID: uuid, spaceID: space) } }
        self = .displaysChanged(displays: topology.displays, activeDisplayID: topology.activeDisplayID, spacesByDisplay: topology.spacesByDisplay, managed: OrderedSet(surfaces), dock: topology.dock)
    }

    enum CoalescingKey: Hashable, Sendable {
        case geometry(CGWindowID)
        case title(CGWindowID)
        case windowOrder
        case applications
        case frontmost
        case displays
        case keyboardLayout
        case pointer
        case drag(CGWindowID, Duration?)
        case trackpad(UInt64, UUID?)
        case hotKeyAvailability
    }

    var coalescingKey: CoalescingKey? {
        switch self {
        case .windowServer(.window(_, .reordered)): .windowOrder
        case .windowServer(.window(let id, .moved)), .windowServer(.window(let id, .resized)): .geometry(id)
        case .windowServer(.window(let id, .titleChanged)): .title(id)
        case .applicationsObserved: .applications
        case .frontmostChanged: .frontmost
        case .displaysChanged: .displays
        case .keyboardLayoutChanged: .keyboardLayout
        case .input(.pointerMoved): .pointer
        case .input(.dragHover(let hover)) where hover.phase == .changed: .drag(hover.grip.window.id, hover.grip.beganAt)
        case .input(.trackpadGesture(let gesture)) where gesture.phase == .changed: .trackpad(gesture.deviceID, gesture.session?.id)
        case .input(.hotKeyAvailabilityChanged): .hotKeyAvailability
        default: nil
        }
    }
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
