internal import Applications
internal import CasePaths
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import Keyboard
internal import OrderedCollections
internal import Pointer
internal import Processes
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable enum InteractionMode: Equatable, Sendable {
    case idle
    case radial(WindowMenu)
    case dragging(DragSession)
    case switcher(SwitcherState)
    case zoneEditing(ZoneEditState)
    case capturingWorkspace(DesktopCaptureEditorModel<WindowSnapshot.ID>)
    case swiping(StripSwipeState)

    var kind: DesktopSnapshot.Mode {
        switch self {
        case .idle: .idle
        case .radial: .radial
        case .dragging: .dragging
        case .switcher: .switcher
        case .zoneEditing: .zoneEditing
        case .capturingWorkspace: .capturingWorkspace
        case .swiping: .swiping
        }
    }

    var isModal: Bool { [.switcher, .zoneEditing, .capturingWorkspace].contains(kind) }

    fileprivate func steersGesture(from previous: Self) -> Bool { kind == previous.kind && [.idle, .radial, .swiping].contains(kind) }
}

@CasePathable enum DesktopEvent: Equatable, Sendable {
    enum CoalescingKey: Hashable, Sendable {
        case geometry(CGWindowID)
        case title(CGWindowID)
        case windowOrder
        case applications
        case pointer
        case drag(CGWindowID, Duration)
        case hotKeyAvailability
    }

    case execute(command: WindowCommand, target: WindowTarget = .focused, windows: [WindowSnapshot] = [], shiftHeld: Bool = false, preview: WindowController.Preview? = nil)
    case input(InputEvent)
    case windowServer(WindowServerEvent)
    case windowsObserved([WindowSnapshot])
    case windowsReordered([WindowSnapshot.ID])
    case applicationsObserved([SwitcherApplication])
    case settingsChanged(WindowSettings)
    case keyboardLayoutChanged([KeyboardLayout])
    case frontmostChanged(Result<RunningApplication?, ApplicationError>)
    case focusObserved(Result<WindowSnapshot.ID?, WindowControlError>)

    case displaysChanged(
        displays: [Display], activeDisplayID: Display.ID?, spacesByDisplay: [UUID: Tagged<Space, UInt64>], managed: OrderedSet<ZoneSurfaceKey> = [], dock: ProcessInstance? = nil,
        observation: Display.Observation? = nil)

    case stripMotionTick(workspace: LogicalWorkspaceKey, motion: StripMotion, elapsed: Double)
    case stripCentered(workspace: LogicalWorkspaceKey, columnID: UUID)
    case tabSelected(workspace: LogicalWorkspaceKey, member: WindowSnapshot)
    case zonesEdited(ZoneEditState, draft: ZoneEditorModel?)
    case captureEnded(UUID, layout: WorkspaceLayoutSnapshot?)
    case interactionCancelled
    case workspacePlacementExpired(revision: UInt64)
    case edgeRevealDue(window: WindowSnapshot)
    case hoverFocusDue(window: WindowSnapshot, isReachable: Bool)
    case shutdown

    init(_ topology: DisplayTopology) {
        let surfaces = topology.managedSpaces.flatMap { uuid, spaces in spaces.map { space in ZoneSurfaceKey(displayUUID: uuid, spaceID: space) } }
        self = .displaysChanged(
            displays: topology.displays, activeDisplayID: topology.activeDisplayID, spacesByDisplay: topology.spacesByDisplay, managed: OrderedSet(surfaces), dock: topology.dock,
            observation: topology.observation)
    }

    var coalescingKey: CoalescingKey? {
        switch self {
        case .windowServer(.window(_, .reordered)): .windowOrder
        case .windowServer(.window(let id, .moved)), .windowServer(.window(let id, .resized)): .geometry(id)
        case .windowServer(.window(let id, .titleChanged)): .title(id)
        case .applicationsObserved: .applications
        case .input(.pointerMoved): .pointer
        case .input(.dragHover(let hover)) where hover.phase == .changed: hover.source.beganAt.map { began in .drag(hover.source.window.id, began) }
        case .input(.hotKeyAvailabilityChanged): .hotKeyAvailability
        case .execute, .input, .windowServer, .windowsObserved, .windowsReordered, .settingsChanged, .keyboardLayoutChanged, .frontmostChanged, .focusObserved, .displaysChanged, .stripMotionTick,
            .stripCentered, .tabSelected, .zonesEdited, .captureEnded, .interactionCancelled, .workspacePlacementExpired, .edgeRevealDue, .hoverFocusDue, .shutdown:
            nil
        }
    }

    fileprivate var changesSwitcherCandidates: Bool {
        switch self {
        case .input, .stripMotionTick, .execute: false
        case .windowServer, .windowsObserved, .windowsReordered, .applicationsObserved, .settingsChanged, .keyboardLayoutChanged, .frontmostChanged, .focusObserved, .displaysChanged, .stripCentered,
            .tabSelected, .zonesEdited, .captureEnded, .interactionCancelled, .workspacePlacementExpired, .edgeRevealDue, .hoverFocusDue, .shutdown:
            true
        }
    }
}

@CasePathable enum DesktopEffect: Equatable, Sendable {
    case writeFrames([FrameWriteRequest])
    case focusWindow(window: WindowSnapshot, sameAppHandoff: Bool, raises: Bool = true)
    case activateApplication(RunningApplication)
    case hideApplication(RunningApplication)
    case quitApplication(RunningApplication)
    case warpCursor(CGPoint)
    case setWindowAlpha(window: WindowSnapshot, alpha: Float)
    case performSystemCommand(window: WindowSnapshot, command: SystemWindowCommand)
    case hideWindow(window: WindowSnapshot, displayBounds: CGRect, requiringSpace: Bool = false)
    case restoreWindow(window: WindowSnapshot, targetSpaceID: Tagged<Space, UInt64>?)
    case moveWindowToSpace(window: WindowSnapshot, source: SpaceRecord.ID, destination: LogicalWorkspaceKey)
    case moveToSpace(window: WindowSnapshot, display: Display, target: NativeSpaceTarget)
    case switchNativeSpace(NativeSpaceTarget)
    case showNotice(title: String, subtitle: String?, displayID: Display.ID?)
    case launchTarget(target: WorkspaceLaunchTarget, bundleID: String)
    case persistWorkspaceLayout(WorkspaceLayoutSnapshot)
    case deleteWorkspaceLayout(id: WorkspaceLayoutSnapshot.ID)
    case reconcileHotKeys
}

struct HoveredWindow: Equatable, Sendable {
    var window: WindowSnapshot.ID?
    var spaces: [UUID: Tagged<Space, UInt64>] = [:]
}

@CasePathable enum DesktopTimer: Hashable, Sendable {
    case edgeReveal(WindowSnapshot.ID)
    case hoverFocus(WindowSnapshot.ID)
    case placementExpiry(revision: UInt64)
    case stripMotion(LogicalWorkspaceKey, revision: UInt64)
}

struct EdgeDestination: Equatable, Sendable {
    let edge: Direction
    var displayID: Display.ID?
}

struct ManagedWindow: Editable, Equatable, Sendable {
    var home: LogicalWorkspaceKey?
    var isHiddenByWorkspace = false
    var scratchpads: Set<String> = []
    var history: WindowHistory?
    var pendingZones: ZonePreview.Selection?
    var awaitsReveal = false
    var releaseFrame: CGRect?
    var pendingEdge: EdgeDestination?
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
    var frontmost: RunningApplication?
    var focusFailure: WindowControlError?
    var unresponsive: Set<pid_t> = []
    var switcherGeneration: UInt64 = 0
    var pendingActivation: WorkspaceActivation?
    var layoutWorkspaces: [LogicalWorkspaceKey: LogicalWorkspace] = [:]
    var activeWorkspaceSlots: [ZoneSurfaceKey: Tagged<VirtualWorkspace, Int>] = [:]
    var edgeHidden: IdentifiedArrayOf<EdgeHiddenWindow<WindowSnapshot.ID>> = []
    var managed: [WindowSnapshot.ID: ManagedWindow] = [:]
    var cycles: [WindowSnapshot.ID?: CycleProgress<String, WindowCommand, UUID>] = [:]
    var lastEdgeHoverTimestamp: Duration?
    var zoneTabs: [ZoneSlotKey: TileStack<WindowSnapshot.ID>] = [:]
    var consumedOneShotRuleIDs: Set<UUID> = []
    var hover = HoveredWindow()
    var workspaceLayouts: [WorkspaceLayoutSnapshot.ID: WorkspaceLayoutSnapshot] = [:]
    var workspacePlacementRevision: UInt64 = 0
    var pendingWorkspacePlacement: WorkspacePlacementPlan?
    var interactionMode = InteractionMode.idle { didSet { activeGesture = interactionMode.steersGesture(from: oldValue) ? activeGesture : nil } }
    var activeGesture: TrackpadGestureEvent?
    var radialExtents: [Display.ID: CGSize] = [:]
    var settings = WindowSettings.default
    var bindings = BindingStore<SystemShortcut>()
    var nextMRURank = 1
    var nextCreationRank = 1

    var zones: ZoneStore {
        get { settings.zones }
        set { settings.zones = newValue }
    }

    var rules: RuleMatcher { settings.rules }

    var policy: DesktopPolicy {
        get { settings.policy }
        set { settings.policy = newValue }
    }

    var frontmostPID: pid_t? { frontmost?.process.pid }

    // --- [DISPLAYS]

    var defaultDisplay: Display? { displays.first { $0.isMain && $0.isUsable } ?? displays.first(where: \.isUsable) }
    var activeDisplay: Display? { activeDisplayID.flatMap(display(id:)) ?? defaultDisplay }
    var activeSpaceID: Tagged<Space, UInt64>? { activeDisplay.flatMap { display in activeSpaceByDisplay[display.uuid] } }

    func display(id: Display.ID) -> Display? { displays.first { $0.id == id && $0.isUsable } }
    func display(uuid: UUID) -> Display? { displays.first { $0.uuid == uuid && $0.isUsable } }
    func display(containing point: CGPoint) -> Display? { displays.display(at: point) ?? activeDisplay }
    func display(for window: WindowSnapshot) -> Display? { display(id: window.displayID) ?? displays.display(holding: window.frame) ?? activeDisplay }
    func surfaceKey(for display: Display) -> ZoneSurfaceKey { ZoneSurfaceKey(displayUUID: display.uuid, spaceID: activeSpaceByDisplay[display.uuid] ?? 0) }

    // --- [MANAGEMENT]

    var workspaceHiddenWindows: Set<WindowSnapshot.ID> { Set(managed.lazy.compactMap { id, window in window.isHiddenByWorkspace ? id : nil }) }

    func isHiddenByWorkspace(_ id: WindowSnapshot.ID) -> Bool { managed[id]?.isHiddenByWorkspace == true }
    func isScratchpad(_ id: WindowSnapshot.ID) -> Bool { managed[id]?.scratchpads.isEmpty == false }
    func isSetAside(_ id: WindowSnapshot.ID) -> Bool { isHiddenByWorkspace(id) || edgeHidden[id: id] != nil }

    func scratchpad(named name: String) -> WindowSnapshot? { managed.first { _, window in window.scratchpads.contains(name) }.flatMap { id, _ in windows[id] } }

    mutating func forgetHiddenWindows(_ released: some Sequence<WindowSnapshot.ID>) {
        released.forEach { id in
            managed[id]?.isHiddenByWorkspace = false
            windows[id]?.nativeMembershipConfirmed = false
        }
    }

    // --- [WINDOWS]

    var orderedWindows: [WindowSnapshot] { windows.values.sorted(by: Self.precedes) }
    var frontmostWindow: WindowSnapshot? { firstWindow { _ in true } }
    var focusedWindow: WindowSnapshot? { focusedWindowID.flatMap { id in windows[id] } }

    static func precedes(_ lhs: WindowSnapshot, _ rhs: WindowSnapshot) -> Bool { (lhs.mruRank, lhs.id) < (rhs.mruRank, rhs.id) }

    func current(_ window: WindowSnapshot) -> WindowSnapshot? { windows[window.id].flatMap { live in live.matches(window) ? live : nil } }

    func resolveWindow(for target: WindowTarget) -> WindowSnapshot? {
        switch target {
        case .focused: focusFailure == nil ? focusedWindow.flatMap { window in isProjectedVisible(window) && (frontmostPID == nil || window.pid == frontmostPID) ? window : nil } : nil
        case .window(let id): windows[id]
        case .windows(let ids): ids.lazy.compactMap { id in windows[id] }.first
        case .instance(let id): windows.values.first { window in window.instance == id }
        case .frontmost: frontmostWindow
        case .underCursor(let point): point.flatMap { point in firstWindow { window in window.frame.contains(point) } }
        case .application(let bundleID): firstWindow { window in window.bundleID == bundleID }
        }
    }

    private func firstWindow(where predicate: (WindowSnapshot) -> Bool) -> WindowSnapshot? {
        projectedWindows(where: predicate).min { lhs, rhs in (lhs.stackingOrder, lhs.mruRank, lhs.id) < (rhs.stackingOrder, rhs.mruRank, rhs.id) }
    }

    // --- [SUBSCRIPTIONS]

    var timers: Set<DesktopTimer> {
        let motions = layoutWorkspaces.compactMap { key, workspace in workspace.stripMotion.map { motion in DesktopTimer.stripMotion(key, revision: motion.revision) } }
        let placement = pendingWorkspacePlacement.flatMap { plan in plan.hasPending ? DesktopTimer.placementExpiry(revision: plan.revision) : nil }
        return Set(managed.filter { _, window in window.awaitsReveal }.keys.map(DesktopTimer.edgeReveal) + motions + [placement, hover.window.map(DesktopTimer.hoverFocus)].compactMap(\.self))
    }

    var readsPointer: Bool {
        switch interactionMode {
        case .radial: true
        case .idle: !edgeHidden.isEmpty || policy.hoverFocus != nil
        case .swiping: !edgeHidden.isEmpty
        case .dragging, .switcher, .zoneEditing, .capturingWorkspace: false
        }
    }

    // --- [EVENTS]

    mutating func reduce(_ event: DesktopEvent, locating locate: (WorkspacePlacementPlan) -> WorkspaceLayoutSnapshot? = { $0.layout }) -> [DesktopEffect] {
        let previous = workspacePlacementRevision
        let effects = perform(event)
        interactionMode = event.changesSwitcherCandidates ? refreshedSwitcher : interactionMode
        let layout = previous == workspacePlacementRevision ? nil : pendingWorkspacePlacement.flatMap(locate)
        return layout.map { effects + placeWorkspaceLayout($0) } ?? effects
    }

    private mutating func perform(_ event: DesktopEvent) -> [DesktopEffect] {
        switch event {
        case .execute(_, _, _, _, let preview?): cancelStripSwipe() + place(preview)
        case .execute(let command, let target, let windows, let shiftHeld, nil): cancelStripSwipe() + execute(command, on: target, resolved: windows, shiftHeld: shiftHeld)
        case .input(let input): reduce(input)
        case .windowServer(let serverEvent): observe(serverEvent) + reconcileWorkspacePlacement()
        case .windowsObserved(let snapshots): observe(snapshots)
        case .windowsReordered(let front): restack(front)
        case .applicationsObserved(let applications): observe(applications)
        case .settingsChanged(let settings): reconfigure(settings)
        case .keyboardLayoutChanged: (interactionMode[case: \.switcher]?.input.hold == nil ? [] : exitInteractionMode()) + [.reconcileHotKeys]
        case .frontmostChanged(let result): observeFrontmost(result)
        case .focusObserved(let result): observeFocus(result)
        case .displaysChanged(let displays, let activeDisplayID, let spacesByDisplay, let managed, _, _):
            updateDisplays(displays, active: activeDisplayID, spaces: spacesByDisplay, managed: managed) + reconcileWorkspacePlacement()
        case .stripMotionTick(let key, let motion, let elapsed): advanceStripMotion(for: key, expected: motion, elapsed: elapsed)
        case .stripCentered(let key, let columnID): isWorkspaceVisible(key) ? cancelStripSwipe() + centerStripColumn(columnID, in: key) : []
        case .tabSelected(let key, let member): selectTab(member, in: key)
        case .zonesEdited(let opening, let draft): finishZoneEditing(opening, applying: draft)
        case .captureEnded(let opening, let layout): finishWorkspaceCapture(opening, saving: layout)
        case .interactionCancelled: interruptInput()
        case .edgeRevealDue(let window): current(window).map { window in revealDueAtEdge(window.id) } ?? []
        case .hoverFocusDue(let window, let isReachable): focusHovered(window, isReachable: isReachable)
        case .workspacePlacementExpired(let revision): expireWorkspacePlacement(revision: revision)
        case .shutdown: shutdown()
        }
    }

    private mutating func observe(_ applications: [SwitcherApplication]) -> [DesktopEffect] {
        self.applications = applications
        return []
    }

    private mutating func reconfigure(_ next: WindowSettings) -> [DesktopEffect] {
        let previous = settings
        let (prior, policy) = (previous.policy, next.policy)
        func changed<Value: Equatable>(_ choice: KeyPath<DesktopPolicy, Value>) -> Bool { prior[keyPath: choice] != policy[keyPath: choice] }
        let relayouts =
            changed(\.maximumTileStack) || changed(\.stripLayout) || changed(\.defaultLayoutMode) || changed(\.displayLayoutModes) || changed(\.padding) || changed(\.minimumWindowSize)
            || previous.zones != next.zones
        let redraws =
            changed(\.radialSlotCount) || changed(\.radialMetrics) || changed(\.radialSlotCommands) || changed(\.radialCenterCommand) || changed(\.lockRadialMenuToCenter)
            || changed(\.radialPlacements) || changed(\.radialCommit) || previous.overlays.radial != next.overlays.radial
        let regestures = changed(\.gestureBindings) || previous.input.multitouch.recognition != next.input.multitouch.recognition
        let steering: [DesktopEffect] =
            switch interactionMode {
            case .radial where redraws: exitInteractionMode()
            case .swiping where relayouts || regestures || changed(\.stripDynamics): cancelStripSwipe()
            case .dragging(let session) where relayouts || changed(\.cooperativeResizeTolerance) || changed(\.trackingFrameWrite) || previous.input.eventTap.drag != next.input.eventTap.drag:
                cancelDrag(session)
            case .idle, .radial, .swiping, .dragging, .switcher, .zoneEditing, .capturingWorkspace: []
            }
        settings = next
        layoutWorkspaces = changed(\.stripDynamics) && !relayouts ? layoutWorkspaces.mapValues(\.settled) : layoutWorkspaces
        activeGesture = regestures ? nil : activeGesture
        hover = changed(\.hoverFocus) ? HoveredWindow() : hover
        let affected = relayouts ? Array(layoutWorkspaces.keys) : []
        affected.forEach { key in
            let bounds = display(uuid: key.surface.displayUUID)?.paddedBounds(using: policy.padding)
            layoutWorkspaces[key] = layoutWorkspaces[key]?.mapLayouts { layout in
                LogicalWorkspace.Layout(
                    mode: layout.mode, tiling: TilingWorkspace(root: layout.tiling.root, states: layout.tiling.states, stackLimit: policy.maximumTileStack),
                    strip: bounds.map { bounds in layout.strip.fitted(to: bounds.size, policy: policy.strip) } ?? layout.strip)
            }
            seed(workspaceMembers(key), in: key)
        }
        return steering + (relayouts ? reconcileVisibleWorkspaces() : [])
    }

    private mutating func shutdown() -> [DesktopEffect] {
        pendingWorkspacePlacement = nil
        activeGesture = nil
        pendingActivation = nil
        hover = HoveredWindow()
        let restored = exitInteractionMode() + restoreEdgeHiddenOnShutdown()
        layoutWorkspaces = layoutWorkspaces.mapValues(\.settled)
        return restored
    }

    // --- [INPUT]

    private mutating func reduce(_ input: InputEvent) -> [DesktopEffect] {
        switch (input, interactionMode) {
        case (.hotKey(_, .pressed), _), (.targeted(_, .hotKey), _): press(input)
        case (.hotKey, _), (.hotKeyAvailabilityChanged, _), (.eventTapCutOff, _), (.eventTapRestored, _): []
        case _ where isMissionControlActive: []
        case (.keyChord, _), (.targeted, _): press(input)
        case (.switcher(let event), _): steerSwitcher(event)
        case (.radial(let input), _): steerRadial(input)
        case (.trackpadGesture(let gesture), _): steer(gesture)
        case (.pointerMoved(let location, _), .radial(let session)): show(.radial(session.with { next in next.menu = session.menu.moving(to: location) }))
        case (.pointerMoved(let location, let timestamp), .idle): hoverAtEdge(at: location, time: timestamp) + hoverWindow(at: location)
        case (.pointerMoved(let location, let timestamp), .swiping): hoverAtEdge(at: location, time: timestamp)
        case (.pointerMoved, .dragging), (.pointerMoved, .switcher), (.pointerMoved, .zoneEditing), (.pointerMoved, .capturingWorkspace): []
        case (.dragHover(let hover), _): dragHover(hover)
        }
    }

    private mutating func press(_ input: InputEvent) -> [DesktopEffect] {
        let holdsSwitcher = interactionMode[case: \.switcher]?.input.hold != nil
        let press = input.keyPress(in: bindings, windows: windows).flatMap { link, target in holdsSwitcher && link.command.is(\.switcher) && link.openedSlot == nil ? nil : (link: link, target: target)
        }
        return press.map { link, target in cancelStripSwipe() + execute(link.command, on: target, shiftHeld: link.trigger.modifiers.contains(.shift), sequenceOrigin: link.sequenceOriginID) } ?? []
    }

    private mutating func steer(_ gesture: TrackpadGestureEvent) -> [DesktopEffect] {
        switch (gesture.phase, activeGesture) {
        case (.began, nil): begin(gesture)
        case (.changed, let start?), (.ended, let start?), (.cancelled, let start?): start.continues(as: gesture) ? proceed(with: gesture, from: start) : []
        case (.began, .some), (_, nil): []
        }
    }

    private mutating func begin(_ gesture: TrackpadGestureEvent) -> [DesktopEffect] {
        switch (interactionMode, gesture.session.decision) {
        case (.radial(let session), .radial(let invocation)) where session.invocation == invocation:
            activeGesture = gesture
            return steerRadial(session, with: gesture)
        case (.idle, .binding(_, .stripViewport(let fallback), let origin)):
            beginStripSwipe(gesture, from: origin)
            activeGesture = interactionMode.is(\.swiping) || fallback != nil ? gesture : nil
            return []
        case (.idle, .binding(_, .execute, _)):
            activeGesture = gesture
            return []
        case (.idle, .radial), (.radial, _), (.dragging, _), (.switcher, _), (.zoneEditing, _), (.capturingWorkspace, _), (.swiping, _): return []
        }
    }

    private mutating func proceed(with gesture: TrackpadGestureEvent, from start: TrackpadGestureEvent) -> [DesktopEffect] {
        activeGesture = gesture.phase == .changed ? start : nil
        return switch (interactionMode, gesture.phase, start.session.decision) {
        case (.radial(let session), _, _): steerRadial(session, with: gesture)
        case (.swiping(let swipe), _, _): steerStrip(swipe, with: gesture)
        case (.idle, .ended, .binding(_, .execute(let command), let origin)), (.idle, .ended, .binding(_, .stripViewport(let command?), let origin)): commit(command, from: origin)
        case (.idle, _, _), (.dragging, _, _), (.switcher, _, _), (.zoneEditing, _, _), (.capturingWorkspace, _, _): []
        }
    }

    private mutating func commit(_ command: WindowCommand, from origin: TrackpadGestureEvent.Origin) -> [DesktopEffect] {
        let retained = origin.display.map { display in self.display(id: display.id) == display && !display.isRetired && surfaceKey(for: display) == origin.surface } ?? true
        let recipient = origin.target.flatMap { target in current(target).flatMap { live in (live.displayID, live.spaceID) == (target.displayID, target.spaceID) ? live : nil } }
        return retained ? execute(command, on: recipient, shiftHeld: origin.shiftHeld, sequenceOrigin: origin.sequenceOrigin) : []
    }

    mutating func interruptInput() -> [DesktopEffect] {
        activeGesture = nil
        hover = HoveredWindow()
        return exitInteractionMode()
    }

    mutating func show(_ mode: InteractionMode) -> [DesktopEffect] {
        interactionMode = mode
        return []
    }

    mutating func exitInteractionMode() -> [DesktopEffect] {
        switch interactionMode {
        case .dragging(let session): cancelDrag(session)
        case .swiping: cancelStripSwipe()
        case .idle, .radial, .switcher, .zoneEditing, .capturingWorkspace: show(.idle)
        }
    }
}
