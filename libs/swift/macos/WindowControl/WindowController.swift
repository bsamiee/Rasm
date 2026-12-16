internal import Algorithms
internal import AppIntents
internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
public import Desktop
internal import Encoding
internal import Files
public import Foundation
internal import Interface
public import Keyboard
public import Logging
internal import OrderedCollections
public import Privacy
internal import Processes
public import ServiceLifecycle
internal import System
public import Tagged
public import WindowServer
internal import os

// --- [CONSTANTS] -----------------------------------------------------------------------

private let ownPID = ProcessInfo.processInfo.processIdentifier

// --- [MODELS] --------------------------------------------------------------------------

public struct CommandExecutionSummary: Equatable, Codable, Sendable {
    public let command: WindowCommand
    public let target: WindowTarget
    public let modifiers: ModifierMask
    public let resolvedWindowID: WindowSnapshot.ID?
    public let frames: [WindowFrameChange]
    public let spaceSwitch: NativeSpaceSwitch?
    public let focusedWindowID: WindowSnapshot.ID?
}

public struct DesktopInputAvailability: Equatable, Sendable {
    public let admitsHeldSwitcher: Bool
    public let trackpadCount: Int
    public let shortcuts: BindingStore<SystemShortcut>
    public let registrations: [SystemShortcut: GlobalHotKey.Availability]
    public let shortcutError: WindowControlError?
    public let eventTapError: WindowControlError?
    public let trackpadError: WindowControlError?
    public let permissions: [Permission: Permission.Status]
}

public struct DesktopSnapshot: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable {
        case idle
        case radial
        case dragging
        case switcher
        case zoneEditing
        case capturingWorkspace
        case swiping
    }

    public let displays: [DisplayFrame]
    public let activeDisplayID: DisplayFrame.ID?
    public let activeSpaceID: Tagged<Space, UInt64>?
    public let windows: [WindowSnapshot]
    public let focusedWindowID: WindowSnapshot.ID?
    public let zones: ZoneStore
    public let stashed: [StashEntry<WindowSnapshot.ID>]
    public let workspaces: [WorkspaceSnapshot]
    public let workspaceLayouts: [WorkspaceLayoutSnapshot]
    public let activeWorkspace: LogicalWorkspaceKey?
    public let placement: WorkspacePlacementProgress?
    public let projectedWindowIDs: Set<WindowSnapshot.ID>
    public let mode: Mode
}

extension DesktopSnapshot {
    public init() {
        self.init(
            displays: [], activeDisplayID: nil, activeSpaceID: nil, windows: [], focusedWindowID: nil, zones: ZoneStore(), stashed: [], workspaces: [], workspaceLayouts: [], activeWorkspace: nil,
            placement: nil, projectedWindowIDs: [], mode: .idle)
    }

    fileprivate init(_ state: DesktopState) {
        let mode: Mode =
            switch state.interactionMode {
            case .idle: .idle
            case .radial: .radial
            case .dragging: .dragging
            case .switcher: .switcher
            case .zoneEditing: .zoneEditing
            case .capturingWorkspace: .capturingWorkspace
            case .swiping: .swiping
            }
        let windows = state.orderedWindows
        let members = Dictionary(grouping: windows, by: { window in state.workspaceKey(for: window) })
        let workspaces = state.workspaceKeys.sorted { lhs, rhs in
            (lhs.surface.displayUUID.uuidString, lhs.surface.spaceID, lhs.slot) < (rhs.surface.displayUUID.uuidString, rhs.surface.spaceID, rhs.slot)
        }.map { key in
            WorkspaceSnapshot(
                id: key, mode: state.layoutMode(for: key), windowIDs: members[key, default: []].map(\.id), isVisible: state.isWorkspaceVisible(key))
        }
        self.init(
            displays: state.displays, activeDisplayID: state.activeDisplayID, activeSpaceID: state.activeSpaceID, windows: windows, focusedWindowID: state.focusedWindowID, zones: state.zones,
            stashed: state.stash.entries.values.sorted { lhs, rhs in lhs.windowID < rhs.windowID }, workspaces: workspaces,
            workspaceLayouts: state.workspaceLayouts.values.sorted { lhs, rhs in (lhs.name, lhs.id) < (rhs.name, rhs.id) }, activeWorkspace: state.activeWorkspace,
            placement: state.pendingWorkspacePlacement?.progress, projectedWindowIDs: state.projectedWindowIDs(in: members), mode: mode)
    }
}

extension DesktopState {
    fileprivate func acceptsDragTarget(_ window: WindowRecord) -> Bool {
        window.ownerPID != ownPID && window.acceptsPointerInput && !window.tags.contains(.fullscreen)
            && (activeSpaceByDisplay.isEmpty || window.spaceIDs.isEmpty || !window.tags.isDisjoint(with: [.sticky, .superSticky])
                || activeSpaceByDisplay.values.contains { space in window.spaceIDs.contains(space.rawValue) })
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public actor WindowController: Service {
    // --- [PROPERTIES]

    private(set) var state: DesktopState {
        didSet {
            let next = state
            latest.withLock { current in current = next }
            let affectedTap = oldValue.interactionMode.isModal != state.interactionMode.isModal ? tap : nil
            affectedTap?.refreshAdmission()
            state.workspacePlacementUpdates(since: oldValue).forEach(placements.yield)
            publish()
        }
    }
    private let stateDirectory: FilePath?
    private let settingsFile: WindowSettingsFile?
    private let scheme: String?
    private let layoutPersistence: LayoutPersistence?
    private let effects: (@Sendable (DesktopEffect) async -> Void)?
    private let clock: any Clock<Duration>
    private let logger: Logging.Logger
    private let hud: HUDPresenter
    private let feedback: Broadcast<DesktopEvent>
    private let latest: OSAllocatedUnfairLock<DesktopState>
    private let changes = Broadcast<DesktopSnapshot>()
    private let placements = Broadcast<WorkspacePlacementProgress>()
    private var registrations: [SystemShortcut: GlobalHotKey.Availability] = [:]
    private var observationDepth = 0
    private let refreshInterval = Broadcast<Duration>()
    private let turns = TurnQueue<UInt8>()
    private var published: DesktopSnapshot?
    private var session: WindowServerSession?
    private var registrar: Task<HotkeyRegistrar, Never>?
    private var shortcutError: WindowControlError?
    private var eventTapError: WindowControlError?
    private var trackpadError: WindowControlError?
    private var tap: EventTapRouter?
    private var multitouch: MultitouchRecognizer?
    private var focusObservation: (pid: pid_t, task: Task<Void, Never>)?
    private var settingsLoaded = false
    private var animations: [LogicalWorkspaceKey: Task<Void, Never>] = [:]
    private var reveals: [WindowSnapshot.ID: Task<Void, Never>] = [:]
    private var workspacePlacementExpiry: Task<Void, Never>?

    // --- [INITIALIZATION]

    public init(directory: URL? = nil, scheme: String? = nil, defaults: WindowSettings = .default, logger: Logging.Logger = Logging.Logger(label: "WindowControl")) {
        self.init(stateDirectory: directory?.filePath, scheme: scheme, initialState: DesktopState(settings: defaults), logger: logger)
    }

    init(
        stateDirectory: FilePath? = nil, scheme: String? = nil, initialState: DesktopState = DesktopState(), layoutPersistence: LayoutPersistence? = nil,
        effects: (@Sendable (DesktopEffect) async -> Void)? = nil, clock: any Clock<Duration> = ContinuousClock(), logger: Logging.Logger = Logging.Logger(label: "WindowControl")
    ) {
        let feedback = Broadcast<DesktopEvent>()
        var initial = initialState
        initial.settings.clamp()
        state = initial
        self.stateDirectory = stateDirectory
        self.scheme = scheme
        settingsFile = stateDirectory.map { directory in WindowSettingsFile(path: directory.appending("window-settings.json"), defaults: initial.settings) }
        self.layoutPersistence = layoutPersistence ?? stateDirectory.map { directory in LayoutPersistence.file(directory: directory.appending("layouts")) { error in logger.warning("\(error)") } }
        self.effects = effects
        self.clock = clock
        self.logger = logger
        self.feedback = feedback
        hud = HUDPresenter(clock: clock, settings: initial.settings.overlays, send: feedback.yield)
        latest = OSAllocatedUnfairLock(initialState: initial)
    }

    deinit {
        focusObservation?.task.cancel()
        workspacePlacementExpiry?.cancel()
        animations.values.forEach { $0.cancel() }
        reveals.values.forEach { $0.cancel() }
    }

    // --- [LIFECYCLE]

    public func run() async throws(WindowControlError) {
        let inputs = Broadcast<InputEvent>()
        let journal = stateDirectory.map { directory in directory.appending("hotkeys-journal.json") }
        let claimed: Task<HotkeyRegistrar, Never> =
            switch registrar {
            case nil: Task { @MainActor in HotkeyRegistrar(broadcast: inputs, journal: journal) }
            case _?: throw WindowControlError(.alreadyRunning)
            }
        registrar = claimed
        defer { registrar = nil }
        unsafe AppDependencyManager.shared.add(dependency: self)
        try loadSettings()
        try await WindowControlError.catching { try await hud.configure(state.settings.overlays) }
        try await reloadWorkspaceLayouts()
        let session = try liveSession()
        await Permission.request([.accessibility]).forEach { missing in logger.warning("\(missing)") }
        let hotkeys = await claimed.value
        let host = merge(await Self.applicationEvents(), await Self.frontmostEvents(), await KeyboardLayout.inputSourceChanges().map { _ in DesktopEvent.keyboardLayoutChanged })
        let local = merge(inputs.stream().map(DesktopEvent.input), feedback.stream(), host)
        let displays = DisplayTopology.changes(on: session.connection).map { (snapshot: DisplayTopology) -> DesktopEvent in
            .displaysChanged(
                displays: snapshot.workAreas.map(\.displayFrame), activeDisplayID: snapshot.activeDisplayID.map(DisplayFrame.ID.init(rawValue:)),
                spacesByDisplay: snapshot.spacesByDisplay.mapValues(Tagged<Space, UInt64>.init(rawValue:)),
                managed: Set(snapshot.managedSpaces.flatMap { display, spaces in spaces.map { space in ZoneSurfaceKey(displayUUID: display, spaceID: .init(rawValue: space)) } }))
        }
        let router = eventTap(for: state.settings.input.eventTap, broadcast: inputs, connection: session.connection, hotkeys: hotkeys)
        tap = router
        multitouch = MultitouchRecognizer(connection: session.connection, policy: state.settings.input.multitouch, broadcast: inputs) { [latest] kind in latest.withLock { $0.claims(kind) } }
        let socket = state.settings.socket
        let server = Result { () throws(WindowServerError) in try session.connection.notifications(for: Set(WindowServerNotification.allCases)) }
        let outcome = await withTaskGroup(of: Result<Void, WindowControlError>.self) { group in
            group.addTask {
                await Result { () async throws(WindowControlError) in
                    let notifications = try server.mapError { error in WindowControlError(.windowServer(error)) }.get()
                    try await self.installInputs(hotkeys)
                    let native = notifications.compactMap { change -> DesktopEvent? in
                        session.wallpaper.invalidateCache(for: change, on: session.connection)
                        switch change {
                        case .secureInputChanged:
                            router.refreshAdmission()
                            return nil
                        default: return .windowServer(change)
                        }
                    }
                    let events = merge(native, displays, local).cancelOnGracefulShutdown()
                    try await WindowControlError.catching { try await events.forEach { event in await self.receive(event, from: session) } }
                }
            }
            group.addTask {
                await self.monitorDevices()
                return .success(())
            }
            group.addTask {
                await self.monitorEventTap()
                return .success(())
            }
            switch socket.enabled ? stateDirectory : nil {
            case let directory?:
                group.addTask { [logger] in
                    await Result { () async throws(WindowControlError) in
                        try await self.serve(
                            at: directory.appending("window-control.sock"), requestTimeout: socket.requestTimeout, maxConcurrentCalls: socket.maxConcurrentCalls, maxLineBytes: socket.maxLineBytes,
                            allowedUser: socket.allowedUser, onDrop: { [logger] error in logger.warning("\(error)") })
                    }
                }
            case nil: ()
            }
            let first = await group.next()
            group.cancelAll()
            return first ?? .success(())
        }
        focusObservation.take()?.task.cancel()
        tap.take()?.stop()
        multitouch.take()?.stop()
        await hotkeys.unregisterAll()
        state.bindings = BindingStore()
        registrations = [:]
        let outcomes = await withTaskCancellationShield { () async -> [Result<Void, WindowControlError>] in
            _ = await shutdown()
            await hud.shutdown()
            return [
                await Result { () async throws(WindowControlError) in _ = try await hotkeys.restoreSymbolicHotKeys() },
                Result { () throws(WindowControlError) in try WindowControlError.catching { try session.parkRegistry.shutdown() } }
            ]
        }
        session.connection.workers.shutdown()
        self.session = nil
        state.layoutParkedWindows.removeAll()
        try ([outcome] + outcomes).reduce(Result<Void, WindowControlError>.success(())) { outcome, next in outcome.flatMap { next } }.get()
    }

    public func setShortcutsSuspended(_ suspended: Bool) async {
        await registrar?.value.setSuspended(suspended)
        registrations = await registrar?.value.registrationAvailability ?? [:]
        let suspendedTap = suspended ? tap : nil
        suspendedTap?.cancelSwitcher()
    }

    @discardableResult public func reloadWorkspaceLayouts() async throws(WindowControlError) -> [WorkspaceLayoutSnapshot] {
        try await turns.perform(for: 0, cancelled: WindowControlError(.cancelled)) { () async throws(WindowControlError) in
            let loaded = try await layoutPersistence?.loadAll()
            state.workspaceLayouts = loaded?.keyed(by: \.id) ?? state.workspaceLayouts
            return snapshot.workspaceLayouts
        }
    }

    private func monitorDevices() async {
        let updates = refreshInterval.stream(initial: [state.settings.input.multitouch.deviceRefreshInterval], bufferingPolicy: .bufferingNewest(1))
        let ticks = updates.flatMapLatest { [clock] interval in
            AsyncStream<Void>(unfolding: {
                switch interval {
                case ...Duration.zero: nil
                default:
                    switch await Result(catching: { try await clock.sleep(for: interval) }) {
                    case .success: ()
                    case .failure: nil
                    }
                }
            })
        }
        await ticks.forEach { _ in _ = refreshDevices() }
    }

    @discardableResult private func refreshDevices(policy: MultitouchPolicy? = nil) -> WindowControlError? {
        do throws(WindowControlError) {
            switch policy {
            case let policy?: try multitouch?.configure(policy)
            case nil: try multitouch?.start()
            }
            trackpadError = nil
            return nil
        } catch {
            switch trackpadError {
            case error: ()
            default: logger.warning("\(error)")
            }
            trackpadError = error
            return error
        }
    }

    private func monitorEventTap() async {
        await clock.ticks(every: state.settings.input.eventTap.cascadeDisableWindow) {
            switch tap {
            case let tap? where !tap.isRunning || eventTapError != nil:
                switch Result(catching: { () throws(WindowControlError) in try tap.start(policy: state.settings.input.eventTap) }) {
                case .success:
                    eventTapError = nil
                    await registrar?.value.retryUnavailable()
                    logger.info("Restored desktop event tap")
                case .failure(let error): eventTapError = error
                }
            default: ()
            }
        }
    }

    private func eventTap(for policy: EventTapPolicy, broadcast: Broadcast<InputEvent>, connection: ServerConnection, hotkeys: HotkeyRegistrar) -> EventTapRouter {
        EventTapRouter(
            broadcast: broadcast, policy: policy,
            environment: { [latest] _ in
                let current = latest.withLock { state in state }
                let zones = current.displays.compactMap { display in current.zones.layout(for: current.surfaceKey(for: display)).map { layout in (display.id, layout) } }
                let drops = current.displays.compactMap { display -> (DisplayFrame.ID, DragEnvironmentSnapshot.DropPrecedence)? in
                    switch current.layoutMode(for: current.workspaceKey(on: current.surfaceKey(for: display))) {
                    case .bsp, .dwindle, .containers: (display.id, .preferred)
                    case .float, .strip: nil
                    }
                }
                let windows = connection.windows(matching: current.settings.input.windows, reading: [.onscreen, .spaces]).filter(current.acceptsDragTarget)
                return DragEnvironmentSnapshot(
                    displays: current.displays, zonesByDisplay: Dictionary(uniqueKeysWithValues: zones), windows: windows, dropZonesByDisplay: Dictionary(uniqueKeysWithValues: drops),
                    missionControlActive: connection.isMissionControlActive)
            }, isModalLayerActive: { [latest] in latest.withLock { $0.interactionMode.isModal } }, switcherBinding: { [latest] shortcut in latest.withLock { $0.bindings.link(for: shortcut) } },
            switcherInput: { [latest] in latest.withLock { $0.interactionMode[case: \.switcher]?.input } }, switcherInputEnabled: { GlobalHotKey.acceptsInput && hotkeys.acceptsInput },
            secureInputChanged: { [feedback] enabled in feedback.yield(.windowServer(.secureInputChanged(enabled: enabled))) }, clock: clock)
    }

    private func installInputs(_ hotkeys: HotkeyRegistrar) async throws(WindowControlError) {
        try await turns.perform(for: 0, cancelled: WindowControlError(.cancelled)) { () async throws(WindowControlError) in
            do throws(WindowControlError) { state.bindings = try await configureHotKeys(hotkeys, settings: state.settings) } catch { logger.warning("Desktop shortcuts unavailable", error: error) }
            await Permission.request([.listenEvent]).forEach { missing in logger.warning("\(missing)") }
            configureEventTap(state.settings.input.eventTap)
            refreshDevices(policy: state.settings.input.multitouch)
        }
    }

    private func configureHotKeys(_ hotkeys: HotkeyRegistrar, settings: WindowSettings) async throws(WindowControlError) -> BindingStore<SystemShortcut> {
        do throws(WindowControlError) {
            let shortcuts = try await hotkeys.configure(bindings: settings.bindings, input: settings.input, eventTap: tap)
            shortcutError = nil
            registrations = await hotkeys.registrationAvailability
            return shortcuts
        } catch {
            shortcutError = error
            throw error
        }
    }

    @discardableResult private func configureEventTap(_ policy: EventTapPolicy) -> WindowControlError? {
        do throws(WindowControlError) {
            try tap?.start(policy: policy)
            eventTapError = nil
            return nil
        } catch {
            logger.warning("Desktop event tap could not adopt the requested settings", error: error)
            eventTapError = error
            return error
        }
    }

    private func receive(_ event: DesktopEvent, from session: WindowServerSession) async {
        switch event {
        case .displaysChanged:
            session.wallpaper.invalidateCache()
            _ = await dispatch(event)
            await refreshObservations(in: session)
            tap?.drag(.refresh)
        case .frontmostChanged(let pid): await observeFrontmost(pid, in: session)
        case .input(.hotKeyAvailabilityChanged): registrations = await registrar?.value.registrationAvailability ?? [:]
        case .windowServer(.missionControlChanged(active: true)):
            tap?.drag(.cancel)
            _ = await dispatch(event)
        case .windowServer(.windowDestroyed(let id)):
            let pid = state.windows[.init(rawValue: id)]?.pid
            session.connection.frameWriter.invalidate(windowID: id)
            tap?.drag(.windowChanged(id, nil))
            _ = await dispatch(event)
            switch pid {
            case let pid?:
                let remaining = state.windows.values.filter { window in window.pid == pid }.map(\.id.rawValue).sorted()
                let records = remaining.isEmpty ? [] : session.connection.windows(remaining)
                await dispatch(contentsOf: windowObservations(records, in: session))
            case nil: ()
            }
        case .windowServer(.windowHidden(let id)):
            tap?.drag(.windowChanged(id, nil))
            _ = await dispatch(event)
        case .windowServer(.frontmostApplicationChanged(let pid)) where pid != ownPID:
            await observeFrontmost(pid, in: session)
            _ = await dispatch(event)
        case .windowServer(.applicationResponsive(let pid)) where pid == state.frontmostPID:
            await observeFrontmost(pid, in: session)
            _ = await dispatch(event)
        case .windowServer(.windowReordered):
            await refreshObservations(in: session)
            tap?.drag(.refresh)
        case .windowServer(.windowMoved(let id)), .windowServer(.windowResized(let id)):
            let record = session.connection.window(id: id)
            let snapshot = record.flatMap { observation(of: $0) }
            tap?.drag(.windowChanged(id, record.flatMap { value in snapshot != nil && state.acceptsDragTarget(value) ? value : nil }))
            await dispatch(contentsOf: snapshot.map { [.windowObserved($0), event] } ?? [event])
        case .windowServer(.windowShown(let id)), .windowServer(.windowCreated(let id)), .windowServer(.windowAddedToSpace(_, let id)), .windowServer(.windowRemovedFromSpace(_, let id)):
            await dispatch(contentsOf: refreshWindow(id, in: session) + [event])
            tap?.drag(.refresh)
        case .windowServer(.windowTitleChanged(let id)): await dispatch(contentsOf: refreshWindow(id, in: session) + [event])
        case .windowServer(.activeSpaceChanged), .windowServer(.missionControlChanged(active: false)):
            _ = await dispatch(event)
            tap?.drag(.refresh)
        default: _ = await dispatch(event)
        }
    }

    // --- [OBSERVATION]

    @MainActor private static func applicationEvents() -> AsyncStream<DesktopEvent> {
        let (events, observed) = AsyncStream<DesktopEvent>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observation = NSWorkspace.shared.observe(\.runningApplications, options: [.initial, .new]) { _, change in
            let applications: [SwitcherApplication] = (change.newValue ?? []).compactMap { application in
                let pid = application.processIdentifier
                return application.activationPolicy == .regular && pid != ownPID
                    ? SwitcherApplication(
                        pid: pid, name: application.localizedName ?? "", bundleID: application.bundleIdentifier ?? "", isHidden: application.isHidden, launchDate: application.launchDate) : nil
            }.sorted { lhs, rhs in lhs.pid < rhs.pid }
            observed.yield(.applicationsObserved(applications))
        }
        observed.onTermination = { _ in observation.invalidate() }
        return events
    }

    @MainActor private static func frontmostEvents() -> AsyncStream<DesktopEvent> {
        let (events, observed) = AsyncStream<DesktopEvent>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observation = NSWorkspace.shared.observe(\.frontmostApplication, options: [.initial, .new]) { workspace, _ in
            let pid = workspace.frontmostApplication?.processIdentifier
            switch pid {
            case ownPID: ()
            default: observed.yield(.frontmostChanged(pid))
            }
        }
        observed.onTermination = { _ in observation.invalidate() }
        return events
    }

    private func publish() {
        switch observationDepth {
        case 0:
            let previous = exchange(&published, with: changes.hasSubscribers ? DesktopSnapshot(state) : nil)
            switch published {
            case let snapshot? where snapshot != previous: changes.yield(snapshot)
            case .some, nil: ()
            }
        default: ()
        }
    }

    public var snapshot: DesktopSnapshot {
        let value = published ?? DesktopSnapshot(state)
        published = value
        return value
    }

    public var settings: WindowSettings { state.settings }

    public var inputAvailability: DesktopInputAvailability {
        let permissions: [Permission] = [.accessibility, .listenEvent, .screenCapture]
        return DesktopInputAvailability(
            admitsHeldSwitcher: tap?.admitsHeldInput == true, trackpadCount: multitouch?.activeDeviceCount ?? 0, shortcuts: state.bindings, registrations: registrations, shortcutError: shortcutError,
            eventTapError: eventTapError, trackpadError: trackpadError, permissions: Dictionary(uniqueKeysWithValues: permissions.map { permission in (permission, permission.status()) }))
    }

    public func snapshots() -> AsyncStream<DesktopSnapshot> { changes.stream(initial: [snapshot], bufferingPolicy: .bufferingNewest(1)) }

    public func workspacePlacements() -> AsyncStream<WorkspacePlacementProgress> { placements.stream(initial: state.pendingWorkspacePlacement.map { [$0.progress] } ?? []) }

    private func observeFrontmost(_ pid: pid_t?, in session: WindowServerSession) async {
        switch (focusObservation?.pid, pid) {
        case (let old?, let new?) where old == new: ()
        case (_, let pid):
            focusObservation.take()?.task.cancel()
            _ = await dispatch(.frontmostChanged(pid))
            focusObservation = pid.map { pid in
                (
                    pid,
                    Task { [weak self, logger] in
                        do throws(WindowServerError) {
                            let changes = try await session.connection.workers.worker(for: pid).notifications(for: [.focusedWindowChanged])
                            await changes.forEach { _ in await self?.refreshObservations(in: session, focusOnlyFor: pid) }
                        } catch where Task.isCancelled {} catch { logger.debug("\(error)") }
                        await self?.finishFocusObservation(of: pid)
                    }
                )
            }
            await refreshObservations(in: session)
        }
    }

    private func finishFocusObservation(of pid: pid_t) {
        switch focusObservation?.pid {
        case let current? where current == pid && !Task.isCancelled: focusObservation = nil
        default: ()
        }
    }

    private func refreshObservations(in session: WindowServerSession, focusOnlyFor owner: pid_t? = nil) async {
        do throws(WindowControlError) {
            try await turns.perform(for: 0, cancelled: WindowControlError(.cancelled)) { () async throws(WindowControlError) in
                switch owner {
                case let pid? where state.frontmostPID == pid && !Task.isCancelled:
                    let focused = await focusCandidate(of: pid, in: session, fallingBackTo: session.connection.windows(matching: state.settings.input.windows, reading: [.spaces]))
                    switch focused.map(WindowSnapshot.ID.init(rawValue:)) {
                    case let id? where state.windows[id]?.pid != pid || state.pendingWorkspacePlacement?.expectsProcess(pid) == true: await apply(observations: refreshWindow(id.rawValue, in: session))
                    default: ()
                    }
                    let id = focused.map(WindowSnapshot.ID.init(rawValue:)).flatMap { id in state.windows[id]?.pid == pid ? id : nil }
                    _ = try await apply(.focusObserved(id))
                case nil: await apply(observations: observations(in: session, frontmost: state.frontmostPID))
                case .some: ()
                }
            }
        } catch where error.reason.is(\.cancelled) {} catch { logger.error("\(error)") }
    }

    private func observations(in session: WindowServerSession, frontmost pid: pid_t?, pending: WorkspacePlacementPlan? = nil) async -> [DesktopEvent] {
        let records = session.connection.windows(matching: state.settings.input.windows, reading: .all).filter { record in
            record.ownerPID != ownPID && pending?.expectsWindow(bundleID: NSRunningApplication(processIdentifier: record.ownerPID)?.bundleIdentifier, pid: record.ownerPID) != false
        }
        async let observed = windowObservations(records, in: session, ranked: pending == nil)
        switch (pending, pid) {
        case (nil, let pid?):
            let focused = await focusCandidate(of: pid, in: session, fallingBackTo: records)
            let candidate = records.first { $0.id == focused && $0.ownerPID == pid }
            return await observed + [.focusObserved(candidate.map { WindowSnapshot.ID(rawValue: $0.id) })]
        case (nil, nil): return await observed + [.focusObserved(nil)]
        case (.some, _): return await observed
        }
    }

    private func windowObservations(_ records: [WindowRecord], in session: WindowServerSession, ranked: Bool = false) async -> [DesktopEvent] {
        let identities = await session.identities(for: records, retaining: state.windows)
        let observed = records.enumerated().compactMap { rank, record in observation(of: record, rank: ranked ? rank : nil, identity: identities[record.id]) }
        let seen = Set(records.map(\.id))
        let peers = identities.keys.filter { !seen.contains($0) }.sorted().compactMap { id -> WindowSnapshot? in
            switch (state.windows[.init(rawValue: id)], identities[id]) {
            case (let prior?, let identity?) where prior.process == nil || identity.process == nil || prior.process == identity.process:
                let refreshed = prior.with { window in
                    window.process = identity.process ?? prior.process
                    window.tabGroupID = identity.tabGroupID
                    window.documentURL = identity.documentURL
                    window.role = identity.role ?? prior.role
                    window.subrole = identity.subrole ?? prior.subrole
                    window.title = identity.title ?? prior.title
                }
                return refreshed != prior ? refreshed : nil
            default: return nil
            }
        }
        return observed.isEmpty && peers.isEmpty ? [] : [.windowsObserved(observed + peers)]
    }

    private func focusCandidate(of pid: pid_t, in session: WindowServerSession, fallingBackTo records: @autoclosure () -> [WindowRecord]) async -> CGWindowID? {
        switch await Result(catching: { () async throws(WindowServerError) in try await session.focusedWindow(of: pid) }) {
        case .success(let id): return id
        case .failure:
            let spaces = Set(state.activeSpaceByDisplay.values.map(\.rawValue))
            return records().first { record in
                record.ownerPID == pid && record.tags.isDisjoint(with: [.minimized, .hidden])
                    && (record.spaceIDs.isEmpty || spaces.isEmpty || !spaces.isDisjoint(with: record.spaceIDs) || !record.tags.isDisjoint(with: [.sticky, .superSticky]))
            }?.id
        }
    }

    private func refreshWindow(_ id: CGWindowID, in session: WindowServerSession) async -> [DesktopEvent] {
        await windowObservations(session.connection.window(id: id).map { [$0] } ?? [], in: session)
    }

    private func observation(of record: WindowRecord, rank: Int? = nil, identity: WindowIdentity? = nil) -> WindowSnapshot? {
        let application = NSRunningApplication(processIdentifier: record.ownerPID)
        let filter = state.settings.input.windows
        let processName = filter.excludedProcessNames.isEmpty ? nil : application?.localizedName ?? ServerConnection.processDisplayName(of: record.ownerPID)
        let managed = record.ownerPID != ownPID && filter.matches(record, processName: processName)
        let display = managed ? DisplayFrame.greatestOverlap(for: record.bounds, in: state.displays) ?? state.activeDisplay : nil
        return display.map { display in
            let id = WindowSnapshot.ID(rawValue: record.id)
            let prior = state.windows[id].flatMap { known in known.pid == record.ownerPID && (known.process == nil || identity?.process == nil || known.process == identity?.process) ? known : nil }
            let spaceID = record.spaceIDs.first.map(Tagged<Space, UInt64>.init(rawValue:)) ?? prior?.spaceID ?? state.activeSpaceByDisplay[display.uuid] ?? 0
            return WindowSnapshot(
                id: id, pid: record.ownerPID, bundleID: application?.bundleIdentifier ?? prior?.bundleID ?? "", appName: application?.localizedName ?? prior?.appName ?? "",
                title: identity?.title ?? record.title ?? prior?.title ?? "", frame: record.bounds, displayID: display.id, spaceID: spaceID, nativeMembershipConfirmed: !record.spaceIDs.isEmpty,
                role: identity?.role ?? prior?.role, subrole: identity?.subrole ?? prior?.subrole, cornerRadii: record.resolvedCornerRadii, isMinimized: record.tags.contains(.minimized),
                isHidden: record.tags.contains(.hidden) || application?.isHidden == true, isFullscreen: record.tags.contains(.fullscreen), isSticky: record.tags.contains(.sticky),
                opacity: record.alpha, mruRank: prior?.mruRank ?? rank ?? state.nextMRURank, stackingOrder: rank ?? prior?.stackingOrder ?? .max,
                creationRank: prior?.creationRank ?? state.nextCreationRank, tabGroupID: identity.map(\.tabGroupID) ?? prior?.tabGroupID, process: identity?.process ?? prior?.process,
                documentURL: identity.map(\.documentURL) ?? prior?.documentURL)
        }
    }

    // --- [DISPATCH]

    @discardableResult func dispatch(_ event: DesktopEvent) async -> [DesktopEffect] {
        do throws(WindowControlError) {
            return try await turns.perform(for: 0, cancelled: WindowControlError(.cancelled)) { () async throws(WindowControlError) in try await apply(event).effects }
        } catch where error.reason.is(\.cancelled) { return [] } catch {
            logger.error("\(error)")
            return []
        }
    }

    @discardableResult private func apply(observations: [DesktopEvent]) async -> [WindowControlError] {
        observationDepth += 1
        defer {
            observationDepth -= 1
            publish()
        }
        return await Array(
            observations.async.compactMap { @Sendable [self, logger] event -> WindowControlError? in
                do throws(WindowControlError) {
                    _ = try await apply(event)
                    return nil
                } catch {
                    logger.error("\(error)")
                    return error
                }
            })
    }

    private func apply(
        _ received: DesktopEvent, reconciling workspaces: OrderedSet<LogicalWorkspaceKey> = []
    ) async throws(WindowControlError) -> (effects: [DesktopEffect], frames: [WindowFrameChange], spaceSwitch: NativeSpaceSwitch?) {
        let event: DesktopEvent
        switch (received, session, state.pendingWorkspacePlacement) {
        case (.workspacePlacementExpired(let revision), let session?, let placement?) where placement.revision == revision && placement.hasPending:
            await apply(observations: observations(in: session, frontmost: nil, pending: placement))
            event = received
        case (.windowObserved(let window), _, let placement?) where placement.expectsProcess(window.pid):
            let process: ProcessInstance? =
                switch Result(catching: { () throws(Errno) in try ProcessInstance(of: window.pid) }) {
                case .success(let instance): instance
                case .failure: nil
                }
            event = .windowObserved(window.with { current in current.process = process })
        default: event = received
        }
        var next = state
        let planned = next.reduce(event) + workspaces.flatMap { key in next.reconcile(key) }
        let actions: [DesktopEffect]
        var failures: [WindowControlError] = []
        var frames: [WindowFrameChange] = []
        var spaceSwitch: NativeSpaceSwitch?
        switch planned.compactMap({ $0[case: \.switchNativeSpace] }).first {
        case let target? where effects == nil:
            do throws(WindowControlError) {
                let connection = try liveSession().connection
                let display: UUID? =
                    switch target {
                    case .spaceID: next.pendingActivation?.destination.surface.displayUUID
                    case .space, .next, .previous: next.activeDisplay?.uuid
                    }
                let switched = try await WindowControlError.catching(as: WindowControlError.Reason.windowServer) { () async throws(WindowServerError) in
                    try await connection.switchSpace(to: target, settlingWithin: next.policy.spaceSwitchTimeout, on: display, clock: self.clock)
                }
                spaceSwitch = switched
                let space = Tagged<Space, UInt64>(rawValue: switched.spaceID)
                switch await connection.spaceLayout {
                case .separate: next.activeSpaceByDisplay[switched.displayUUID] = space
                case .shared: next.activeSpaceByDisplay = Dictionary(uniqueKeysWithValues: next.displays.map { display in (display.uuid, space) })
                }
                let unstashed = next.restoreDeferredStash()
                let activated = next.completeWorkspaceActivation()
                actions = planned + unstashed + activated.effects + next.reconcileVisibleWorkspaces(excluding: activated.surface)
            } catch {
                failures.append(error)
                next.pendingActivation = nil
                actions = planned
            }
        default: actions = planned
        }
        switch event {
        case .input(.trackpadGesture(let gesture)):
            switch gesture.phase {
            case .began where next.activeGesture == gesture && multitouch?.canClaimSystemGesture(gesture) == true, .ended, .cancelled: tap?.recordAppGesture(gesture)
            case .began, .changed: ()
            }
        default: ()
        }
        let requestedFocus = actions.compactMap { effect in effect[case: \.focusWindow]?.windowID }
        switch requestedFocus {
        case []: ()
        default:
            (next.focusedWindowID, next.nextMRURank) = (state.focusedWindowID, state.nextMRURank)
            requestedFocus.forEach { id in next.windows[id]?.mruRank = state.windows[id]?.mruRank ?? 0 }
        }
        let motion: WindowMotion =
            switch (event, next.interactionMode) {
            case (.stripMotionTick, _), (_, .dragging), (_, .swiping): .instant
            default: next.settings.motion
            }
        switch event {
        case .settingsChanged: ()
        default: try (state.zones == next.zones ? nil : settingsFile)?.save(next.settings)
        }
        let (required, remaining) = actions.partitioned { effect in
            switch effect {
            case .parkWindow, .unparkWindow, .persistWorkspaceLayout, .deleteWorkspaceLayout: false
            default: true
            }
        }
        try await prepare(required, in: &next)
        var focusAccepted = false
        var unconfirmedFocus: [CGWindowID] = []
        var restored: OrderedSet<LogicalWorkspaceKey> = []
        await remaining.async.forEach { effect in
            do throws(WindowControlError) {
                switch effect {
                case .writeFrames(let requests):
                    var source = state
                    switch event {
                    case .windowObserved(let window): source.windows[window.id] = window
                    case .windowsObserved(let windows): windows.forEach { window in source.windows[window.id] = window }
                    default: ()
                    }
                    let writes = try await write(requests, motion: motion, from: source, into: &next)
                    switch event {
                    case .execute:
                        frames += requests.compactMap { request in
                            let id = WindowSnapshot.ID(rawValue: request.windowID)
                            return switch (source.windows[id], writes[request.windowID]) {
                            case (let window?, .applied(let achieved)) where window.pid == request.pid:
                                WindowFrameChange(windowID: request.windowID, previous: window.frame, requested: request.targetFrame, achieved: achieved)
                            default: nil
                            }
                        }
                    default: ()
                    }
                case .switchNativeSpace where effects == nil: ()
                case .reconcileHotKeys:
                    switch await registrar?.value {
                    case let hotkeys?:
                        tap?.cancelSwitcher()
                        do throws(WindowControlError) { next.bindings = try await configureHotKeys(hotkeys, settings: next.settings) } catch {
                            next.bindings = await hotkeys.retainPhysicalBindings(next.bindings, declared: next.settings.bindings)
                            registrations = await hotkeys.registrationAvailability
                            throw error
                        }
                    case nil: ()
                    }
                case .launchTarget(let target, let bundleID) where effects == nil:
                    let owner = try await liveSession().launch(target, bundleID: bundleID)
                    next.acceptWorkspaceLaunch(target, bundleID: bundleID, owner: owner)
                case .focusWindow(let id, let pid, _):
                    focusAccepted = false
                    switch next.windows[id] {
                    case let window? where window.pid == pid && !next.layoutParkedWindows.contains(id) && window.nativeMembershipConfirmed:
                        try await perform(effect, in: next)
                        next.focusedWindowID = id
                        next.frontmostPID = pid == ownPID ? next.frontmostPID : pid
                        next.nextMRURank += 1
                        next.windows[id]?.mruRank = -next.nextMRURank
                        focusAccepted = true
                    default: throw WindowControlError(.windowNotFound)
                    }
                case .warpCursor where !focusAccepted, .flashToast where !failures.isEmpty: ()
                case .presentFocusBorder: try await perform(next.focusBorder, in: next)
                default: try await perform(effect, in: next)
                }
            } catch {
                switch effect {
                case .focusWindow(let id, _, _):
                    unconfirmedFocus.append(id.rawValue)
                    switch next.rejectFocus(id, restoring: state) {
                    case let key?: restored.append(key)
                    case nil: ()
                    }
                case .launchTarget(let target, let bundleID): next.refuseWorkspaceLaunch(target, bundleID: bundleID)
                default: ()
                }
                failures.append(error)
                logger.error("\(error)")
            }
        }
        animations.keys.filter { key in !next.isWorkspaceVisible(key) || next.layoutWorkspaces[key]?.stripMotion == nil }.forEach { key in
            animations.removeValue(forKey: key)?.cancel()
            next.layoutWorkspaces[key]?.stripMotion = nil
        }
        switch next.pendingWorkspacePlacement {
        case let placement? where placement.hasPending: ()
        default: workspacePlacementExpiry.take()?.cancel()
        }
        let previous = exchange(&state, with: next)
        switch session {
        case let session? where !unconfirmedFocus.isEmpty:
            let front = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier }
            let focused: CGWindowID? =
                switch front {
                case let pid? where pid != ownPID:
                    switch await Result(catching: { () async throws(WindowServerError) in try await session.focusedWindow(of: pid) }) {
                    case .success(let id): id
                    case .failure: nil
                    }
                default: nil
                }
            let affected = OrderedSet(unconfirmedFocus + [focused].compactMap(\.self))
            let observed = await windowObservations(session.connection.windows(Array(affected)), in: session)
            await apply(observations: [.frontmostChanged(front)] + observed)
            do throws(WindowControlError) { _ = try await apply(.focusObserved(focused.map(WindowSnapshot.ID.init(rawValue:))), reconciling: restored) } catch { logger.error("\(error)") }
        default: ()
        }
        switch next.workspacePlacementFeedback(since: previous) {
        case let effect?: do throws(WindowControlError) { try await perform(effect, in: next) } catch { logger.warning("\(error)") }
        case nil: ()
        }
        switch (event, previous.interactionMode[case: \.switcher], failures.first, session) {
        case (.input(.switcherKey(.commit)), let switcher?, let failure?, let live?), (.input(.switcherKey(.release)), let switcher?, let failure?, let live?),
            (.switcherInteraction(_, .commit), let switcher?, let failure?, let live?), (.switcherInteraction(_, .activate), let switcher?, let failure?, let live?):
            await live.presentSwitcherActivationFailure(failure, session: switcher.id, on: switcher.displayID, settings: next.settings)
        default: ()
        }
        switch failures.first {
        case nil: return (actions, frames, spaceSwitch)
        case let failure? where failures.count == 1: throw failure
        default: throw WindowControlError(.failures(failures))
        }
    }

    private func dispatch(contentsOf events: [DesktopEvent]) async { await events.async.forEach { event in _ = await dispatch(event) } }

    @discardableResult public func open(_ url: URL) async throws(WindowControlError) -> WindowControlReply {
        let request: WindowControlRequest =
            switch scheme {
            case let scheme?: try WindowControlRequest(url, scheme: scheme)
            case nil: throw WindowControlError(.invalidURL(url.absoluteString))
            }
        return try await handle(request)
    }

    public func execute(_ command: WindowCommand, target: WindowTarget = .focused, modifiers: ModifierMask = []) async throws(WindowControlError) -> CommandExecutionSummary {
        try await turns.perform(for: 0, cancelled: WindowControlError(.cancelled)) { () async throws(WindowControlError) in
            let shiftHeld = modifiers.contains(.shift)
            let window = command.requiresTargetWindow(shiftHeld: shiftHeld) ? state.resolveWindow(for: target) : nil
            try validate(command, window: window, shiftHeld: shiftHeld)
            let resolved = window.map { window in WindowTarget.window(id: window.id) } ?? target
            let result = try await apply(.execute(command: command, target: resolved, shiftHeld: shiftHeld))
            return CommandExecutionSummary(
                command: command, target: target, modifiers: modifiers, resolvedWindowID: window?.id, frames: result.frames, spaceSwitch: result.spaceSwitch, focusedWindowID: state.focusedWindowID)
        }
    }

    private func validate(_ command: WindowCommand, window: WindowSnapshot?, shiftHeld: Bool) throws(WindowControlError) {
        switch command {
        case .paired(let primary, let opposite): try validate(shiftHeld ? opposite : primary, window: window, shiftHeld: false)
        case .workspace(.setLayoutMode(let destination, _)): try validate(destination)
        case .workspace(.moveWindow) where window.flatMap(state.workspaceMembershipSource(for:)) == nil: throw WindowControlError(.windowNotFound)
        case .workspace(.moveWindow(let destination)): try validate(.logical(key: destination))
        case .workspace(.switchTo(let slot, _)) where slot < 1: throw WindowControlError(.invalidQueryParameter(parameter: .slot, value: String(slot.rawValue)))
        case .workspace(.switchTo(let slot, let surface)):
            switch surface ?? state.activeDisplay.map(state.surfaceKey(for:)) {
            case let destination?: try validate(.logical(key: LogicalWorkspaceKey(surface: destination, slot: slot)))
            case nil: throw WindowControlError(.windowServer(.init(.absent)))
            }
        case .workspace(.applyNamed(let name)) where state.workspaceLayout(named: name) == nil: throw WindowControlError(.layoutNotFound(name))
        case .workspace(.apply(let id)) where state.workspaceLayouts[id] == nil, .workspace(.delete(let id)) where state.workspaceLayouts[id] == nil:
            throw WindowControlError(.layoutNotFound(id.rawValue.uuidString))
        case _ where command.requiresTargetWindow(shiftHeld: shiftHeld) && window == nil: throw WindowControlError(.windowNotFound)
        default: ()
        }
    }

    private func validate(_ destination: WorkspaceTarget) throws(WindowControlError) {
        switch state.workspaceKey(for: destination) {
        case let key? where state.accepts(key): ()
        default: throw WindowControlError(.windowServer(.init(.absent)))
        }
    }

    public func update(_ edit: @Sendable (inout WindowSettings) -> Void) async throws(WindowControlError) {
        try await turns.perform(for: 0, cancelled: WindowControlError(.cancelled)) { () async throws(WindowControlError) in
            try loadSettings()
            var next = state.settings
            edit(&next)
            next.clamp()
            let previous = state.settings
            let hotkeys = await registrar?.value
            let keyboardChanged =
                previous.bindings != next.bindings || previous.input.hyperKey != next.input.hyperKey || previous.input.symbolicHotKeys != next.input.symbolicHotKeys
                || previous.input.reservedShortcutCacheTTL != next.input.reservedShortcutCacheTTL
            let updatingKeys = keyboardChanged ? hotkeys : nil
            try settingsFile?.save(next)
            let bindings: BindingStore<SystemShortcut>
            do throws(WindowControlError) {
                bindings =
                    switch updatingKeys {
                    case let hotkeys?: try await configureHotKeys(hotkeys, settings: next)
                    case nil: state.bindings
                    }
                switch next.overlays {
                case previous.overlays: ()
                default: try await WindowControlError.catching { try await hud.configure(next.overlays) }
                }
            } catch {
                try settingsFile?.save(previous)
                switch updatingKeys {
                case let hotkeys?: state.bindings = try await configureHotKeys(hotkeys, settings: previous)
                case nil: ()
                }
                throw error
            }
            switch keyboardChanged ? tap : nil {
            case let router?: router.cancelSwitcher()
            case nil: ()
            }
            state.bindings = bindings
            let rescanning = previous.input.windows == next.input.windows ? nil : session
            let exclusionErrors =
                switch rescanning {
                case let session?: await removeExcludedWindows(from: session, matching: next.input.windows)
                case nil: [WindowControlError]()
                }
            let filterPersistence = Result { () throws(WindowControlError) in
                switch exclusionErrors {
                case []: ()
                default:
                    next.input.windows = previous.input.windows
                    try settingsFile?.save(next)
                }
            }
            let configured = await Result { () async throws(WindowControlError) in _ = try await apply(.settingsChanged(next)) }
            let tapRefusal: WindowControlError? =
                switch next.input.eventTap {
                case previous.input.eventTap: nil
                default: configureEventTap(next.input.eventTap)
                }
            let deviceRefusal: WindowControlError?
            switch (previous.input.multitouch, next.input.multitouch) {
            case (let before, let after) where before != after:
                deviceRefusal = refreshDevices(policy: after)
                switch before.deviceRefreshInterval {
                case after.deviceRefreshInterval: ()
                default: refreshInterval.yield(after.deviceRefreshInterval)
                }
            default: deviceRefusal = nil
            }
            switch registrar {
            case .some where previous.socket != next.socket: logger.notice("Socket settings take effect at the next controller start")
            case .some, nil: ()
            }
            let readmission: [WindowControlError] =
                switch rescanning {
                case let session?: await apply(observations: observations(in: session, frontmost: state.frontmostPID))
                case nil: []
                }
            try filterPersistence.get()
            let inputFailure = tapRefusal ?? deviceRefusal
            switch (exclusionErrors.first, configured, readmission.first ?? inputFailure) {
            case (let failure?, _, _), (_, .failure(let failure), _), (_, _, let failure?): throw failure
            case (nil, .success, nil): return
            }
        }
    }

    private func removeExcludedWindows(from session: WindowServerSession, matching filter: WindowFilterPolicy) async -> [WindowControlError] {
        let tracked = state.windows.keys.sorted()
        let queried = tracked.isEmpty ? [] : session.connection.observedWindows(tracked.map(\.rawValue), reading: .all)
        let records: [WindowRecord]
        switch queried {
        case let confirmed?: records = confirmed
        case nil:
            let refusal = WindowServerError(.unanswered)
            return [WindowControlError(.windowServer(refusal))]
        }
        let excluded = records.filter { record in
            let id = WindowSnapshot.ID(rawValue: record.id)
            let name = filter.excludedProcessNames.isEmpty ? nil : session.connection.processDisplayName(of: record.ownerPID)
            return state.windows[id]?.pid != record.ownerPID || !filter.matches(record, processName: name)
        }
        return await Array(
            excluded.async.compactMap { @Sendable [self, logger] record -> WindowControlError? in
                do throws(WindowControlError) {
                    try await releaseWindow(record)
                    return nil
                } catch {
                    logger.error("\(error)")
                    return error
                }
            })
    }

    private func releaseWindow(_ record: WindowRecord) async throws(WindowControlError) {
        let id = WindowSnapshot.ID(rawValue: record.id)
        switch state.windows[id] {
        case let window? where window.pid == record.ownerPID:
            switch id {
            case _ where state.layoutParkedWindows.contains(id):
                try await perform(.unparkWindow(windowID: id, targetSpaceID: window.spaceID), in: state)
                state.layoutParkedWindows.remove(id)
            default: ()
            }
            switch state.stash.entries[id]?.restoredFrame ?? state.deferredUnstashFrames[id] {
            case let frame? where frame != window.frame:
                let request = FrameWriteRequest(windowID: record.id, pid: window.pid, targetFrame: frame)
                var next = state
                _ = try await write([request], motion: .instant, from: state, into: &next)
            default: ()
            }
        default: ()
        }
        _ = try await apply(.windowServer(.windowDestroyed(record.id)))
    }

    private func loadSettings() throws(WindowControlError) {
        let saved = try (settingsLoaded ? nil : settingsFile).flatMap { file throws(WindowControlError) in try file.load() }
        switch saved {
        case var loaded?:
            loaded.clamp()
            state.settings = loaded
        case nil: ()
        }
        settingsLoaded = true
    }

    @discardableResult func shutdown() async -> [DesktopEffect] {
        exchange(&animations, with: [:]).values.forEach { $0.cancel() }
        exchange(&reveals, with: [:]).values.forEach { reveal in reveal.cancel() }
        workspacePlacementExpiry.take()?.cancel()
        return await dispatch(.shutdown)
    }

    // --- [EFFECTS]

    private func prepare(_ required: [DesktopEffect], in next: inout DesktopState) async throws(WindowControlError) {
        func applyStep(
            _ remaining: ArraySlice<DesktopEffect>, in next: inout DesktopState, undo: [(id: WindowSnapshot.ID, effect: DesktopEffect)]
        ) async -> (error: WindowControlError, undo: [(id: WindowSnapshot.ID, effect: DesktopEffect)])? {
            switch remaining.first {
            case nil: return nil
            case let effect?:
                let stepUndo: [(id: WindowSnapshot.ID, effect: DesktopEffect)]
                switch effect {
                case .parkWindow(let id, _, _) where !next.layoutParkedWindows.contains(id):
                    next.layoutParkedWindows.insert(id)
                    stepUndo = [(id, .unparkWindow(windowID: id, targetSpaceID: state.windows[id]?.spaceID))]
                case .unparkWindow(let id, _) where next.layoutParkedWindows.contains(id):
                    next.layoutParkedWindows.remove(id)
                    stepUndo = (state.windows[id] ?? next.windows[id]).map { window in [(id, state.parking(window))] } ?? []
                default: stepUndo = []
                }
                let recorded = undo + stepUndo
                do throws(WindowControlError) {
                    try await perform(effect, in: next)
                    return await applyStep(remaining.dropFirst(), in: &next, undo: recorded)
                } catch { return (error, recorded) }
            }
        }
        switch await applyStep(required[...], in: &next, undo: []) {
        case nil: ()
        case (let failure, let undo)?:
            await undo.reversed().async.forEach { id, effect in
                do throws(WindowControlError) { try await perform(effect, in: state) } catch {
                    logger.error("\(error)")
                    state.windows[id]?.nativeMembershipConfirmed = false
                    switch session?.connection.window(id: id.rawValue, reading: .all).flatMap({ observation(of: $0) }) {
                    case let window?: feedback.yield(.windowObserved(window))
                    case nil: ()
                    }
                }
            }
            throw failure
        }
    }

    private func perform(_ effect: DesktopEffect, in desktop: DesktopState) async throws(WindowControlError) {
        switch (effect, effects) {
        case (.persistWorkspaceLayout(let layout), _): try await layoutPersistence?.save(layout)
        case (.deleteWorkspaceLayout(let id), _): try await layoutPersistence?.delete(id)
        case (.scheduleStashReveal(let windowID, let delay), _):
            reveals.updateValue(Task { [weak self, clock] in await clock.ticks(every: delay, limit: 1) { _ = await self?.dispatch(.stashRevealDue(windowID: windowID)) } }, forKey: windowID)?.cancel()
        case (.cancelStashReveal(let windowID), _): reveals.removeValue(forKey: windowID)?.cancel()
        case (.scheduleWorkspacePlacementExpiry(let revision, let delay), _):
            exchange(
                &workspacePlacementExpiry, with: Task { [weak self, clock] in await clock.ticks(every: delay, limit: 1) { _ = await self?.dispatch(.workspacePlacementExpired(revision: revision)) } })?
                .cancel()
        case (_, let injected?): await injected(effect)
        case (.refreshWorkspaceNavigation(let key), nil): try await liveSession().refreshNavigation(key, in: desktop)
        case (.animateStrip(let key, let motion), nil):
            let display = desktop.display(uuid: key.surface.displayUUID)?.id
            let task = Task { @MainActor [weak self] in
                let screen = NSScreen.screens.first { $0.cgDirectDisplayID == display?.rawValue }
                switch screen {
                case let screen? where !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion:
                    let (ticks, continuation) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
                    let pacer = FramePacer { tick in _ = continuation.yield(tick.elapsed) }
                    pacer.attach(to: screen)
                    defer {
                        pacer.stop()
                        continuation.finish()
                    }
                    await ticks.forEach { elapsed in _ = await self?.dispatch(.stripMotionTick(workspace: key, motion: motion, elapsed: elapsed)) }
                default: _ = await self?.dispatch(.stripMotionTick(workspace: key, motion: motion, elapsed: motion.duration))
                }
            }
            animations.updateValue(task, forKey: key)?.cancel()
        case (_, nil): try await liveSession().perform(effect, settings: desktop.settings, on: desktop.activeDisplay)
        }
    }

    private func write(
        _ requests: [FrameWriteRequest], motion: WindowMotion, from previous: DesktopState, into next: inout DesktopState
    ) async throws(WindowControlError) -> [CGWindowID: FrameWriteOutcome] {
        let active = requests.filter { !next.layoutParkedWindows.contains(.init(rawValue: $0.windowID)) }
        let receipt: (writes: [CGWindowID: FrameWriteOutcome], failures: [WindowServerError])
        switch (effects, active) {
        case (_, []): receipt = ([:], [])
        case (let injected?, _):
            await injected(.writeFrames(active))
            receipt = (Dictionary(active.map { ($0.windowID, .applied($0.targetFrame)) }, uniquingKeysWith: { _, last in last }), [])
        case (nil, _):
            switch Result(catching: liveSession) {
            case .success(let session): receipt = await session.write(active, in: next.displays, motion: motion, proxyStyle: next.settings.overlays.proxy)
            case .failure(let error):
                requests.forEach { request in _ = next.settle(request, with: nil, from: previous) }
                throw error
            }
        }
        let transfers = Set(
            active.compactMap { request -> CGWindowID? in
                let id = WindowSnapshot.ID(rawValue: request.windowID)
                let source = previous.windowMembership[id]?.surface ?? previous.windows[id].flatMap(previous.workspaceSurface(for:))
                let target = next.windows[id].flatMap(next.workspaceSurface(for:))
                return source != nil && source != target && next.stash.entries[id] == nil ? request.windowID : nil
            })
        let records: [WindowRecord] = transfers.isEmpty ? [] : session?.connection.windows(Array(transfers), reading: [.spaces]) ?? []
        let arrivals = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let failures: [WindowServerError] =
            requests.compactMap { request in
                let result = receipt.writes[request.windowID]
                let verification = effects == nil && transfers.contains(request.windowID) ? arrivals : nil
                let refused = next.settle(request, with: result, from: previous, confirmingWith: verification)
                return switch result {
                case .applied: refused
                case .failure(let error): error
                case .skippedStale, nil: WindowServerError(.cancelled)
                }
            } + receipt.failures
        switch failures {
        case []: return receipt.writes
        default: throw WindowControlError(.windowServer(.init(.attempts(failures))))
        }
    }

    private func liveSession() throws(WindowControlError) -> WindowServerSession {
        switch session {
        case let open?: return open
        case nil:
            let live = try WindowControlError.catching { try WindowServerSession(stateDirectory: stateDirectory, hud: hud, clock: clock) }
            do throws(WindowServerError) { _ = try live.parkRegistry.recoverPendingJournal() } catch where error.reason.is(\.attempts) {
                logger.warning("Parked windows remain pending recovery", error: error)
            } catch { throw WindowControlError(.windowServer(error)) }
            session = live
            return live
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Clock where Duration == Swift.Duration {
    fileprivate func ticks(every interval: Duration, limit: Int = .max, _ tick: () async -> Void) async {
        await AsyncTimerSequence(interval: interval, clock: self).prefix(limit).forEach { _ in await tick() }
    }
}
