internal import Applications
internal import CasePaths
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
internal import Keyboard
internal import OrderedCollections
internal import Pointer
internal import Processes
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable enum InteractionMode: Equatable, Sendable {
    case idle
    case radial(RadialSession)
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

    fileprivate func steersGesture(from previous: Self) -> Bool {
        switch (previous, self) {
        case (.idle, .idle), (.swiping, .swiping), (.radial, .radial): true
        default: false
        }
    }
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

    case execute(command: WindowCommand, target: WindowTarget = .focused, window: WindowSnapshot? = nil, shiftHeld: Bool = false, preview: WindowController.Preview? = nil)
    case input(InputEvent)
    case windowServer(WindowServerEvent)
    case windowObserved(WindowSnapshot)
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
    case stashRevealDue(window: WindowSnapshot)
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
        case .input(.dragHover(let hover)) where hover.phase == .changed: hover.grip.beganAt.map { began in .drag(hover.grip.window.id, began) }
        case .input(.hotKeyAvailabilityChanged): .hotKeyAvailability
        default: nil
        }
    }

    fileprivate var changesSwitcherInventory: Bool {
        switch self {
        case .input, .stripMotionTick, .execute: false
        default: true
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
    case parkWindow(window: WindowSnapshot, displayBounds: CGRect, requiringSpace: Bool = false)
    case unparkWindow(window: WindowSnapshot, targetSpaceID: Tagged<Space, UInt64>?)
    case moveWindowToSpace(window: WindowSnapshot, source: SpaceRecord.ID, destination: LogicalWorkspaceKey)
    case moveToSpace(window: WindowSnapshot, display: Display, target: NativeSpaceTarget)
    case switchNativeSpace(NativeSpaceTarget)
    case flashToast(title: String, subtitle: String?, displayID: Display.ID?)
    case launchTarget(target: WorkspaceLaunchTarget, bundleID: String)
    case persistWorkspaceLayout(WorkspaceLayoutSnapshot)
    case deleteWorkspaceLayout(id: WorkspaceLayoutSnapshot.ID)
    case reconcileHotKeys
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

struct ManagedWindow: Editable, Equatable, Sendable {
    var home: LogicalWorkspaceKey?
    var isParked = false
    var scratchpads: Set<String> = []
    var history: WindowHistory?
    var cycle = CycleProgress<String, WindowCommand, UUID>()
    var pendingZones: ZonePreview.Selection?
    var awaitsReveal = false
    var releaseFrame: CGRect?
    var pendingEdge: Direction?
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
    var stash: IdentifiedArrayOf<StashedWindow<WindowSnapshot.ID>> = []
    var managed: [WindowSnapshot.ID: ManagedWindow] = [:]
    var lastStashHoverTimestamp: Duration?
    var zoneTabs: [ZoneSlotKey: InZoneTabGroup] = [:]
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

    var activeDisplay: Display? { activeDisplayID.flatMap(display(id:)) ?? displays.first { $0.isMain && $0.isUsable } ?? displays.first(where: \.isUsable) }
    var activeSpaceID: Tagged<Space, UInt64>? { activeDisplay.flatMap { display in activeSpaceByDisplay[display.uuid] } }

    func display(id: Display.ID) -> Display? { displays.first { $0.id == id && $0.isUsable } }
    func display(uuid: UUID) -> Display? { displays.first { $0.uuid == uuid && $0.isUsable } }
    func display(containing point: CGPoint) -> Display? { displays.display(at: point) ?? activeDisplay }
    func display(for window: WindowSnapshot) -> Display? { display(id: window.displayID) ?? displays.display(holding: window.frame) ?? activeDisplay }
    func surfaceKey(for display: Display) -> ZoneSurfaceKey { ZoneSurfaceKey(displayUUID: display.uuid, spaceID: activeSpaceByDisplay[display.uuid] ?? 0) }

    // --- [MANAGEMENT]

    var parkedWindows: Set<WindowSnapshot.ID> { Set(managed.filter { _, window in window.isParked }.keys) }

    func isParked(_ id: WindowSnapshot.ID) -> Bool { managed[id]?.isParked == true }
    func isScratchpad(_ id: WindowSnapshot.ID) -> Bool { managed[id]?.scratchpads.isEmpty == false }
    func isSetAside(_ id: WindowSnapshot.ID) -> Bool { isParked(id) || stash[id: id] != nil }

    func scratchpad(named name: String) -> WindowSnapshot? { managed.first { _, window in window.scratchpads.contains(name) }.flatMap { id, _ in windows[id] } }

    func assigningScratchpad(_ name: String, to id: WindowSnapshot.ID) -> [WindowSnapshot.ID: ManagedWindow] {
        managed.merging([id: ManagedWindow()]) { held, _ in held }.mapKeyedValues { other, window in
            window.with { window in window.scratchpads = other == id ? window.scratchpads.union([name]) : window.scratchpads.subtracting([name]) }
        }
    }

    mutating func forgetParking(_ released: some Sequence<WindowSnapshot.ID>) {
        released.forEach { id in
            managed[id]?.isParked = false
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
        case .instance(let id): windows.values.first { window in window.instance == id }
        case .frontmost: frontmostWindow
        case .underCursor(let point): firstWindow { window in window.frame.contains(point) }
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
        return Set(managed.filter { _, window in window.awaitsReveal }.keys.map(DesktopTimer.stashReveal) + motions + [placement, hover.window.map(DesktopTimer.hoverFocus)].compactMap(\.self))
    }

    var readsPointer: Bool {
        switch interactionMode {
        case .radial: true
        case .idle: !stash.isEmpty || policy.hoverFocus != nil
        case .swiping: !stash.isEmpty
        case .dragging, .switcher, .zoneEditing, .capturingWorkspace: false
        }
    }

    // --- [EVENTS]

    mutating func reduce(_ event: DesktopEvent) -> [DesktopEffect] {
        let previous = workspacePlacementRevision
        let effects = begin(event)
        return effects + (previous == workspacePlacementRevision ? [] : pendingWorkspacePlacement.map { plan in placeWorkspaceLayout(plan.layout) } ?? [])
    }

    mutating func begin(_ event: DesktopEvent) -> [DesktopEffect] {
        let effects = perform(event)
        interactionMode = event.changesSwitcherInventory ? refreshedSwitcher : interactionMode
        return effects
    }

    private mutating func perform(_ event: DesktopEvent) -> [DesktopEffect] {
        switch event {
        case .execute(_, _, _, _, let preview?): cancelStripSwipe() + place(preview)
        case .execute(let command, let target, let window, let shiftHeld, nil): cancelStripSwipe() + execute(command, on: window.map(current) ?? resolveWindow(for: target), shiftHeld: shiftHeld)
        case .input(let input): reduce(input)
        case .windowServer(let serverEvent): observe(serverEvent) + reconcileWorkspacePlacement()
        case .windowObserved(let snapshot): observe([snapshot])
        case .windowsObserved(let snapshots): observe(snapshots)
        case .windowsReordered(let front): restack(front)
        case .applicationsObserved(let applications): observe(applications)
        case .settingsChanged(let settings): reconfigure(settings)
        case .keyboardLayoutChanged: (interactionMode[case: \.switcher]?.input.hold == nil ? [] : cancelSwitcher()) + [.reconcileHotKeys]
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
        case .stashRevealDue(let window): current(window).map { window in revealDueStash(window.id) } ?? []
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
        let relayouts = changed(\.maximumTileStack) || changed(\.stripLayout) || changed(\.defaultLayoutMode) || changed(\.padding) || changed(\.minimumWindowSize) || previous.zones != next.zones
        let redraws =
            changed(\.radialSlotCount) || changed(\.radialMetrics) || changed(\.radialSlotCommands) || changed(\.radialCenterCommand) || changed(\.lockRadialMenuToCenter)
            || changed(\.radialPlacements) || changed(\.radialCommit) || previous.overlays.radial != next.overlays.radial
        let regestures = changed(\.gestureBindings) || previous.input.multitouch.recognition != next.input.multitouch.recognition
        let steering: [DesktopEffect] =
            switch interactionMode {
            case .radial where redraws: cancelRadial()
            case .swiping where relayouts || regestures || changed(\.stripDynamics): cancelStripSwipe()
            case .dragging(let session) where relayouts || changed(\.cooperativeResizeTolerance) || changed(\.trackingFrameWrite) || previous.input.eventTap.drag != next.input.eventTap.drag:
                cancelDrag(session)
            default: []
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
        let restored = exitInteractionMode() + restoreStashOnShutdown()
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
        case (.pointerMoved(let location, _), .radial(let session)): moveRadial(session, to: location)
        case (.pointerMoved(let location, let timestamp), .idle): hoverStash(at: location, time: timestamp) + hoverWindow(at: location)
        case (.pointerMoved(let location, let timestamp), .swiping): hoverStash(at: location, time: timestamp)
        case (.pointerMoved, .dragging), (.pointerMoved, .switcher), (.pointerMoved, .zoneEditing), (.pointerMoved, .capturingWorkspace): []
        case (.dragHover(let hover), _): dragHover(hover)
        }
    }

    private mutating func press(_ input: InputEvent) -> [DesktopEffect] {
        let holdsSwitcher = interactionMode[case: \.switcher]?.input.hold != nil
        return input.keyPress(in: bindings, windows: windows).map { link, target in
            switch link.command {
            case .switcher(.move) where holdsSwitcher, .switcher(.perform) where holdsSwitcher: []
            default: cancelStripSwipe() + execute(link.command, on: target, shiftHeld: link.trigger.modifiers.contains(.shift), sequenceOrigin: link.sequenceOriginID)
            }
        } ?? []
    }

    private mutating func steer(_ gesture: TrackpadGestureEvent) -> [DesktopEffect] {
        switch (gesture.phase, activeGesture) {
        case (.began, nil): begin(gesture)
        case (.changed, let start?), (.ended, let start?), (.cancelled, let start?):
            start.deviceID == gesture.deviceID && start.session.matches(gesture.session) && start.session.inputRevision == gesture.session.inputRevision
                && start.session.recognitionRevision == gesture.session.recognitionRevision ? proceed(with: gesture, from: start) : []
        default: []
        }
    }

    private mutating func begin(_ gesture: TrackpadGestureEvent) -> [DesktopEffect] {
        switch (interactionMode, gesture.session.decision) {
        case (.radial(let session), .radial(let invocation)) where session.invocation == invocation:
            activeGesture = gesture
            return steerRadial(session, with: gesture)
        case (.idle, .binding(_, .stripViewport(let fallback), let origin)):
            let effects = beginStripSwipe(gesture, from: origin)
            activeGesture = interactionMode.is(\.swiping) || fallback != nil ? gesture : nil
            return effects
        case (.idle, .binding(_, .execute, _)):
            activeGesture = gesture
            return []
        default: return []
        }
    }

    private mutating func proceed(with gesture: TrackpadGestureEvent, from start: TrackpadGestureEvent) -> [DesktopEffect] {
        activeGesture = gesture.phase == .changed ? start : nil
        return switch (interactionMode, gesture.phase, start.session.decision) {
        case (.radial(let session), _, _): steerRadial(session, with: gesture)
        case (.swiping(let swipe), _, _): steerStrip(swipe, with: gesture)
        case (.idle, .ended, .binding(_, .execute(let command), let origin)), (.idle, .ended, .binding(_, .stripViewport(let command?), let origin)): commit(command, from: origin)
        default: []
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

    mutating func exitInteractionMode() -> [DesktopEffect] {
        switch interactionMode {
        case .dragging(let session): return cancelDrag(session)
        case .swiping: return cancelStripSwipe()
        case .idle, .radial, .switcher, .zoneEditing, .capturingWorkspace:
            interactionMode = .idle
            return []
        }
    }
}
