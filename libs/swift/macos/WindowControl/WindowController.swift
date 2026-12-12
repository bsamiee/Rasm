internal import Algorithms
internal import AppIntents
internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Darwin
public import Desktop
internal import Keyboard
public import Encoding
internal import Files
internal import Interface
public import Foundation
public import Logging
internal import WindowServer
internal import os
public import ServiceLifecycle
internal import System
public import Tagged

// --- [CONSTANTS] -----------------------------------------------------------------------

private let ownPID = ProcessInfo.processInfo.processIdentifier

// --- [MODELS] --------------------------------------------------------------------------

public struct CommandExecutionSummary: Equatable, Codable, Sendable {
    public let command: WindowCommand
    public let effectCount: Int
    public let focusedWindowID: WindowSnapshot.ID?
}

public struct DesktopSnapshot: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable { case idle, radial, dragging, switcher, zoneEditing, capturingWorkspace, swiping }

    public let displays: [DisplayFrame]
    public let activeDisplayID: DisplayFrame.ID?
    public let activeSpaceID: Tagged<Space, UInt64>?
    public let windows: [WindowSnapshot]
    public let focusedWindowID: WindowSnapshot.ID?
    public let zones: ZoneStore
    public let stashed: [StashEntry<WindowSnapshot.ID>]
    public let workspaceLayouts: [WorkspaceLayoutSnapshot]
    public let activeVirtualWorkspace: Tagged<VirtualWorkspace, Int>
    public let mode: Mode
}

extension DesktopSnapshot {
    public init() {
        self.init(
            displays: [], activeDisplayID: nil, activeSpaceID: nil, windows: [], focusedWindowID: nil, zones: ZoneStore(), stashed: [], workspaceLayouts: [], activeVirtualWorkspace: 1, mode: .idle)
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
        self.init(
            displays: state.displays, activeDisplayID: state.activeDisplayID, activeSpaceID: state.activeSpaceID, windows: state.orderedWindows, focusedWindowID: state.focusedWindowID,
            zones: state.zones, stashed: state.stash.entries.values.sorted { lhs, rhs in lhs.windowID < rhs.windowID },
            workspaceLayouts: state.workspaceLayouts.values.sorted { lhs, rhs in (lhs.name, lhs.id) < (rhs.name, rhs.id) }, activeVirtualWorkspace: state.activeVirtualWorkspace, mode: mode)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public actor WindowController: Service {
    // --- [PROPERTIES]

    private(set) var state: DesktopState {
        didSet {
            latest.withLock { [state] current in current = state }
            if oldValue.interactionMode.isModal != state.interactionMode.isModal { tap?.refreshAdmission() }
            let previous = exchange(&published, with: DesktopSnapshot(state))
            _ = (previous == published ? nil : published).map(changes.yield)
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
    private let refreshInterval = Broadcast<Duration>()
    private let turns = TurnQueue<UInt8>()
    private var published: DesktopSnapshot
    private var session: WindowServerSession?
    private var registrar: Task<HotkeyRegistrar, Never>?
    private var tap: EventTapRouter?
    private var multitouch: MultitouchRecognizer?
    private var settingsLoaded = false
    private var animations: [LogicalWorkspaceKey: Task<Void, Never>] = [:]
    private var reveals: [WindowSnapshot.ID: Task<Void, Never>] = [:]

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
        self.layoutPersistence = layoutPersistence ?? stateDirectory.map { directory in LayoutPersistence.file(directory: directory.appending("layouts")) }
        self.effects = effects
        self.clock = clock
        self.logger = logger
        self.feedback = feedback
        hud = HUDPresenter(clock: clock, settings: initial.settings.overlays, send: feedback.yield)
        latest = OSAllocatedUnfairLock(initialState: initial)
        published = DesktopSnapshot(initial)
    }

    deinit {
        animations.values.forEach { $0.cancel() }
        reveals.values.forEach { $0.cancel() }
    }

    // --- [LIFECYCLE]

    public func run() async throws(DomainError<ControlReason>) {
        let inputs = Broadcast<InputEvent>()
        let journal = stateDirectory.map { directory in directory.appending("hotkeys-journal.json") }
        let claimed: Task<HotkeyRegistrar, Never> =
            switch registrar {
            case nil: Task { @MainActor in HotkeyRegistrar(broadcast: inputs, journal: journal) }
            case _?: throw DomainError(subject: "window controller", reason: .alreadyRunning)
            }
        registrar = claimed
        defer { registrar = nil }
        unsafe AppDependencyManager.shared.add(dependency: self)
        await Permission.request([.accessibility, .listenEvent, .screenCapture]).forEach { missing in logger.warning("\(missing)") }
        try loadSettings()
        try await DomainError<ControlReason>.catching { try await hud.configure(state.settings.overlays) }
        try await reloadWorkspaceLayouts()
        let session = try liveSession()
        let hotkeys = await claimed.value
        let host = merge(await Self.applicationEvents(), await Self.frontmostEvents(), await KeyboardLayout.inputSourceChanges().map { _ in DesktopEvent.keyboardLayoutChanged })
        let local = merge(inputs.stream().map(DesktopEvent.input), feedback.stream(), host)
        let displays = DisplayTopology.changes(on: session.connection).map { (snapshot: DisplayTopology) -> DesktopEvent in
            .displaysChanged(
                displays: snapshot.workAreas.map(\.displayFrame), activeDisplayID: snapshot.activeDisplayID.map(DisplayFrame.ID.init(rawValue:)),
                spacesByDisplay: snapshot.spacesByDisplay.mapValues(Tagged<Space, UInt64>.init(rawValue:)))
        }
        let router = eventTap(for: state.settings.input.eventTap, broadcast: inputs, connection: session.connection, hotkeys: hotkeys)
        tap = router
        multitouch = MultitouchRecognizer(connection: session.connection, policy: state.settings.input.multitouch, broadcast: inputs) { [latest] kind in
            latest.withLock { $0.claims(kind) }
        }
        let socket = state.settings.socket
        let server = Result { try session.connection.notifications(for: Set(WindowServerNotification.allCases)) }
        let outcome = await withTaskGroup(of: Result<Void, DomainError<ControlReason>>.self) { group in
            group.addTask {
                await Result { () async throws(DomainError<ControlReason>) in
                    let notifications = try DomainError<ControlReason>.catching { try server.get() }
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
                    try await DomainError<ControlReason>.catching(subject: "desktop event stream") { try await events.forEach { event in await self.receive(event, from: session) } }
                }
            }
            group.addTask {
                await self.monitorDevices()
                return .success(())
            }
            _ = (socket.enabled ? stateDirectory : nil).map { directory in
                group.addTask { [logger] in
                    await Result { () async throws(DomainError<ControlReason>) in
                        try await self.serve(
                            at: directory.appending("window-control.sock"), requestTimeout: socket.requestTimeout, maxConcurrentCalls: socket.maxConcurrentCalls, maxLineBytes: socket.maxLineBytes,
                            allowedUID: socket.allowedUID ?? geteuid(), onDrop: { [logger] error in logger.warning("\(error)") })
                    }
                }
            }
            let first = await group.next()
            group.cancelAll()
            return first ?? .success(())
        }
        tap.take()?.stop()
        multitouch.take()?.stop()
        await hotkeys.unregisterAll()
        let outcomes = await withTaskCancellationShield { () async -> [Result<Void, DomainError<ControlReason>>] in
            _ = await shutdown()
            await hud.shutdown()
            return [
                await Result { () async throws(DomainError<ControlReason>) in _ = try await DomainError<ControlReason>.catching { try await hotkeys.restoreSymbolicHotKeys() } },
                Result { () throws(DomainError<ControlReason>) in try DomainError<ControlReason>.catching { try session.parkRegistry.shutdown() } }
            ]
        }
        session.workers.shutdown()
        self.session = nil
        state.layoutParkedWindows.removeAll()
        try ([outcome] + outcomes).reduce(Result<Void, DomainError<ControlReason>>.success(())) { outcome, next in outcome.flatMap { next } }.get()
    }

    public func setShortcutsSuspended(_ suspended: Bool) async {
        await registrar?.value.setSuspended(suspended)
        if suspended { tap?.cancelSwitcher() }
    }

    @discardableResult public func reloadWorkspaceLayouts() async throws(DomainError<ControlReason>) -> [WorkspaceLayoutSnapshot] {
        try await turns.perform(for: 0, cancelled: DomainError<ControlReason>(subject: "workspace layouts", reason: .cancelled)) { () async throws(DomainError<ControlReason>) in
            let loaded = try await layoutPersistence?.loadAll()
            state.workspaceLayouts = loaded?.keyed(by: \.id) ?? state.workspaceLayouts
            return published.workspaceLayouts
        }
    }

    private func monitorDevices() async {
        let updates = refreshInterval.stream(initial: [state.settings.input.multitouch.deviceRefreshInterval], bufferingPolicy: .bufferingNewest(1))
        let ticks = updates.flatMapLatest { [clock] interval in
            AsyncStream<Void>(unfolding: {
                switch interval {
                case ...Duration.zero: nil
                default: try? await clock.sleep(for: interval)
                }
            })
        }
        await ticks.forEach { _ in refreshDevices() }
    }

    private func refreshDevices(policy: MultitouchPolicy? = nil) {
        do throws(DomainError<DesktopInputReason>) {
            switch policy {
            case let policy?: try multitouch?.configure(policy)
            case nil: try multitouch?.start()
            }
        } catch where error.reason == .multitouchUnavailable {
        } catch { logger.warning("\(error)") }
    }

    private func eventTap(for policy: EventTapPolicy, broadcast: Broadcast<InputEvent>, connection: ServerConnection, hotkeys: HotkeyRegistrar) -> EventTapRouter {
        EventTapRouter(
            broadcast: broadcast, policy: policy,
            environment: { [latest] (cursor: CGPoint) -> DragEnvironmentSnapshot in
                let current = latest.withLock { state in state }
                let space = current.display(containing: cursor).flatMap { display in current.activeSpaceByDisplay[display.uuid] }
                let dropZones: DragEnvironmentSnapshot.DropPrecedence? =
                    switch space.map(current.layoutMode(for:)) {
                    case .bsp, .dwindle, .containers: .preferred
                    case .float, .strip, nil: nil
                    }
                let zones = current.displays.compactMap { display in current.zones.layout(for: current.surfaceKey(for: display)).map { layout in (display.id, layout) } }
                let activeSpaces = Set(current.activeSpaceByDisplay.values.map(\.rawValue))
                let windows = connection.windows(matching: current.settings.input.windows, reading: [.onscreen, .spaces]).filter { window in
                    window.ownerPID != ownPID && window.acceptsPointerInput && !window.tags.contains(.fullscreen)
                        && (activeSpaces.isEmpty || window.spaceIDs.isEmpty || !window.tags.isDisjoint(with: [.sticky, .superSticky]) || !activeSpaces.isDisjoint(with: window.spaceIDs))
                }
                return DragEnvironmentSnapshot(
                    displays: current.displays, zonesByDisplay: Dictionary(uniqueKeysWithValues: zones), windows: windows, focusedWindow: current.resolveWindow(for: .focused).flatMap { window in window.isFullscreen ? nil : window }, dropZones: dropZones, missionControlActive: connection.isMissionControlActive
                )
            },
            isModalLayerActive: { [latest] in latest.withLock { $0.interactionMode.isModal } },
            switcherBinding: { [latest] shortcut in latest.withLock { $0.bindings.link(for: shortcut) } },
            switcherInput: { [latest] in latest.withLock { $0.interactionMode[case: \.switcher]?.input } },
            switcherInputEnabled: { GlobalHotKey.acceptsInput && hotkeys.acceptsInput }, secureInputChanged: { [feedback] enabled in feedback.yield(.windowServer(.secureInputChanged(enabled: enabled))) }, clock: clock)
    }

    private func installInputs(_ hotkeys: HotkeyRegistrar) async throws(DomainError<ControlReason>) {
        try await turns.perform(for: 0, cancelled: DomainError<ControlReason>(subject: "input", reason: .cancelled)) { () async throws(DomainError<ControlReason>) in
            state.bindings = try await configureHotKeys(hotkeys, settings: state.settings)
            refreshDevices(policy: state.settings.input.multitouch)
        }
    }

    private func configureHotKeys(_ hotkeys: HotkeyRegistrar, settings: WindowSettings) async throws(DomainError<ControlReason>) -> BindingStore<SystemShortcut> {
        try await DomainError<ControlReason>.catching(as: ControlReason.desktopInput) { () async throws(DomainError<DesktopInputReason>) in
            let resolved = try await hotkeys.configure(bindings: settings.bindings, input: settings.input)
            try tap?.start(policy: settings.input.eventTap)
            return resolved
        }
    }

    private func receive(_ event: DesktopEvent, from session: WindowServerSession) async {
        switch event {
        case .displaysChanged:
            session.wallpaper.invalidateCache()
            _ = await dispatch(event)
            await dispatch(contentsOf: observations(in: session, frontmost: state.frontmostPID))
            tap?.drag(.refresh)
        case .frontmostChanged(let pid):
            _ = await dispatch(event)
            await dispatch(contentsOf: observations(in: session, frontmost: pid))
        case .windowServer(.missionControlChanged(active: true)):
            tap?.drag(.cancel)
            _ = await dispatch(event)
        case .windowServer(.windowDestroyed(let id)):
            session.frames.invalidate(windowID: id)
            _ = await dispatch(event)
        case .windowServer(let change):
            let observed: [DesktopEvent] =
                switch change {
                case .windowCreated(let id), .windowShown(let id), .windowTitleChanged(let id): await refreshWindow(id, in: session)
                case .windowMoved(let id), .windowResized(let id), .windowAddedToSpace(_, let id), .windowRemovedFromSpace(_, let id):
                    session.connection.window(id: id).flatMap { record in observation(of: record) }.map { observed in [observed] } ?? []
                case .windowReordered: await observations(in: session, frontmost: state.frontmostPID)
                case .frontmostApplicationChanged(let pid, _) where pid != state.frontmostPID && pid != ownPID: [.frontmostChanged(pid)] + (await observations(in: session, frontmost: pid))
                case .frontmostApplicationChanged: []
                case .windowDestroyed, .windowHidden, .missionControlChanged, .activeSpaceChanged, .applicationUnresponsive, .applicationResponsive, .secureInputChanged: []
                }
            await dispatch(contentsOf: observed + [event])
        case .input(.trackpadGesture(let gesture)) where gesture.phase != .cancelled && state.claims(gesture.kind):
            tap?.recordAppGesture(at: gesture.timestamp)
            _ = await dispatch(event)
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
                    ? SwitcherApplication(pid: pid, name: application.localizedName ?? "", bundleID: application.bundleIdentifier ?? "", isHidden: application.isHidden, launchDate: application.launchDate) : nil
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
            _ = pid == ownPID ? nil : observed.yield(.frontmostChanged(pid))
        }
        observed.onTermination = { _ in observation.invalidate() }
        return events
    }

    public var snapshot: DesktopSnapshot { published }

    public var settings: WindowSettings { state.settings }

    public func snapshots() -> AsyncStream<DesktopSnapshot> { changes.stream(initial: [snapshot], bufferingPolicy: .bufferingNewest(1)) }

    private func observations(in session: WindowServerSession, frontmost pid: pid_t?) async -> [DesktopEvent] {
        let records = session.connection.windows(matching: state.settings.input.windows, reading: .all).filter { record in record.ownerPID != ownPID }
        let unread = records.filter { record in state.windows[WindowSnapshot.ID(rawValue: record.id)]?.pid != record.ownerPID }
        async let identities = session.identities(for: unread)
        let focused: CGWindowID?
        switch pid {
        case let pid?:
            switch await Result(catching: { () async throws(DomainError<WindowServerReason>) in try await session.focusedWindow(of: pid) }) {
            case .success(let id): focused = id
            case .failure:
                let spaces = Set(state.activeSpaceByDisplay.values.map(\.rawValue))
                focused = records.first { record in
                    record.ownerPID == pid && record.tags.isDisjoint(with: [.minimized, .hidden]) && (record.spaceIDs.isEmpty || !spaces.isDisjoint(with: record.spaceIDs))
                }?.id
            }
        case nil: focused = nil
        }
        let known = await identities
        let observed = records.enumerated().compactMap { rank, record in observation(of: record, rank: rank, identity: known[record.id]) }
        return observed + [.focusObserved(focused.map(WindowSnapshot.ID.init(rawValue:)))]
    }

    private func refreshWindow(_ id: CGWindowID, in session: WindowServerSession) async -> [DesktopEvent] {
        switch session.connection.window(id: id) {
        case let record?:
            let identities = await session.identities(for: [record])
            return observation(of: record, identity: identities[id]).map { event in [event] } ?? []
        case nil: return []
        }
    }

    private func observation(of record: WindowRecord, rank: Int? = nil, identity: WindowIdentity? = nil) -> DesktopEvent? {
        let application = NSRunningApplication(processIdentifier: record.ownerPID)
        let managed = record.ownerPID != ownPID && state.settings.input.windows.matches(record, processName: application?.localizedName)
        let display = managed ? DisplayFrame.greatestOverlap(for: record.bounds, in: state.displays) ?? state.activeDisplay : nil
        return display.map { (display: DisplayFrame) -> DesktopEvent in
            let id = WindowSnapshot.ID(rawValue: record.id)
            let prior = state.windows[id].flatMap { $0.pid == record.ownerPID ? $0 : nil }
            let spaceID = record.spaceIDs.first.map(Tagged<Space, UInt64>.init(rawValue:)) ?? prior?.spaceID ?? state.activeSpaceByDisplay[display.uuid] ?? 0
            return .windowObserved(
                WindowSnapshot(
                    id: id, pid: record.ownerPID, bundleID: application?.bundleIdentifier ?? prior?.bundleID ?? "", appName: application?.localizedName ?? prior?.appName ?? "",
                    title: record.title ?? prior?.title ?? "", frame: record.bounds, displayID: display.id, spaceID: spaceID, role: identity?.role ?? prior?.role,
                    subrole: identity?.subrole ?? prior?.subrole, cornerRadii: record.resolvedCornerRadii, isMinimized: record.tags.contains(.minimized),
                    isHidden: record.tags.contains(.hidden) || application?.isHidden == true, isFullscreen: record.tags.contains(.fullscreen), isSticky: record.tags.contains(.sticky),
                    opacity: record.alpha, mruRank: prior?.mruRank ?? rank ?? state.nextMRURank,
                    stackingOrder: rank ?? prior?.stackingOrder ?? .max, creationRank: prior?.creationRank ?? state.nextCreationRank,
                    tabGroupID: identity.map(\.tabGroupID) ?? prior?.tabGroupID), nativeMembershipConfirmed: !record.spaceIDs.isEmpty)
        }
    }

    // --- [DISPATCH]

    @discardableResult func dispatch(_ event: DesktopEvent) async -> [DesktopEffect] {
        do throws(DomainError<ControlReason>) {
            return try await turns.perform(for: 0, cancelled: DomainError<ControlReason>(subject: "desktop event", reason: .cancelled)) { () async throws(DomainError<ControlReason>) in
                try await apply(event)
            }
        } catch  where error.reason == .cancelled { return [] } catch {
            logger.error("\(error)")
            return []
        }
    }

    private func apply(_ event: DesktopEvent) async throws(DomainError<ControlReason>) -> [DesktopEffect] {
        var next = state
        let actions = next.reduce(event)
        let motion: WindowMotion =
            switch (event, next.interactionMode) {
            case (.stripMotionTick, _), (_, .dragging), (_, .swiping): .instant
            default: next.settings.motion
            }
        let persistence = Result { () throws(DomainError<ControlReason>) in
            _ = try (state.zones == next.zones ? nil : settingsFile).map { file throws(DomainError<ControlReason>) in try file.save(next.settings) }
        }
        var failure: DomainError<ControlReason>?
        await actions.async.forEach { effect in
            do throws(DomainError<ControlReason>) {
                switch effect {
                case .writeFrames(let requests): try await write(requests, motion: motion, into: &next)
                case .reconcileHotKeys:
                    switch await registrar?.value {
                    case let hotkeys?: next.bindings = try await configureHotKeys(hotkeys, settings: next.settings)
                    case nil: break
                    }
                case .parkWindow(let id, _):
                    try await perform(effect, in: next)
                    next.layoutParkedWindows.insert(id)
                case .unparkWindow(let id, _):
                    try await perform(effect, in: next)
                    next.layoutParkedWindows.remove(id)
                case .focusWindow(let id, _, _) where next.layoutParkedWindows.contains(id): next.focusedWindowID = state.focusedWindowID
                case .presentFocusBorder: try await perform(next.focusBorder, in: next)
                default: try await perform(effect, in: next)
                }
            } catch {
                switch effect {
                case .parkWindow(let id, _), .unparkWindow(let id, _):
                    next.windows[id] = state.windows[id] ?? next.windows[id]
                    next.focusedWindowID = state.focusedWindowID
                case .focusWindow: next.focusedWindowID = state.focusedWindowID
                default: break
                }
                failure = failure ?? error
                logger.error("\(error)")
            }
        }
        animations.keys.filter { key in !next.isWorkspaceVisible(key) || next.layoutWorkspaces[key]?.stripMotion == nil }.forEach { key in
            animations.removeValue(forKey: key)?.cancel()
            next.layoutWorkspaces[key]?.stripMotion = nil
        }
        state = next
        try persistence.get()
        _ = try failure.map { error throws(DomainError<ControlReason>) -> Never in throw error }
        return actions
    }

    private func dispatch(contentsOf events: [DesktopEvent]) async { await events.async.forEach { event in _ = await dispatch(event) } }

    @discardableResult public func open(_ url: URL) async throws(DomainError<ControlReason>) -> WindowControlReply {
        let request: WindowControlRequest =
            switch scheme {
            case let scheme?: try WindowControlRequest(url, scheme: scheme)
            case nil: throw DomainError(subject: url.absoluteString, reason: .invalidURL(url.absoluteString))
            }
        return try await handle(request)
    }

    public func execute(_ command: WindowCommand, target: WindowTarget = .focused, shiftHeld: Bool = false) async throws(DomainError<ControlReason>) -> CommandExecutionSummary {
        try await turns.perform(for: 0, cancelled: DomainError<ControlReason>(subject: "window command", reason: .cancelled)) { () async throws(DomainError<ControlReason>) in
            try validate(command, for: target, shiftHeld: shiftHeld)
            let effects = try await apply(.execute(command: command, target: target, shiftHeld: shiftHeld))
            return CommandExecutionSummary(command: command, effectCount: effects.count, focusedWindowID: state.focusedWindowID)
        }
    }

    private func validate(_ command: WindowCommand, for target: WindowTarget, shiftHeld: Bool) throws(DomainError<ControlReason>) {
        switch command {
        case .workspace(.applyNamed(let name)) where state.workspaceLayout(named: name) == nil: throw DomainError(subject: name, reason: .layoutNotFound(name))
        case .workspace(.apply(let id)) where state.workspaceLayouts[id] == nil, .workspace(.delete(let id)) where state.workspaceLayouts[id] == nil:
            throw DomainError(subject: id.rawValue.uuidString, reason: .layoutNotFound(id.rawValue.uuidString))
        case _ where command.requiresTargetWindow(shiftHeld: shiftHeld) && state.resolveWindow(for: target) == nil: throw DomainError(subject: "window target", reason: .windowNotFound)
        default: ()
        }
    }

    public func update(_ edit: @Sendable (inout WindowSettings) -> Void) async throws(DomainError<ControlReason>) {
        try await turns.perform(for: 0, cancelled: DomainError<ControlReason>(subject: "window settings", reason: .cancelled)) { () async throws(DomainError<ControlReason>) in
            try loadSettings()
            var next = state.settings
            edit(&next)
            next.clamp()
            let previous = state.settings
            try settingsFile?.save(next)
            do throws(DomainError<ControlReason>) {
                switch await registrar?.value {
                case let hotkeys?: state.bindings = try await configureHotKeys(hotkeys, settings: next)
                case nil: break
                }
                try await DomainError<ControlReason>.catching { try await hud.configure(next.overlays) }
            } catch {
                try settingsFile?.save(previous)
                switch await registrar?.value {
                case let hotkeys?: state.bindings = try await configureHotKeys(hotkeys, settings: previous)
                case nil: break
                }
                throw error
            }
            state.settings = next
            switch (previous.input.multitouch, next.input.multitouch) {
            case let (before, after) where before != after:
                refreshDevices(policy: after)
                _ = before.deviceRefreshInterval == after.deviceRefreshInterval ? nil : refreshInterval.yield(after.deviceRefreshInterval)
            default: break
            }
            let accentChanged = previous.overlays.accent != next.overlays.accent
            let navigation = accentChanged || previous.overlays.navigation != next.overlays.navigation
                ? state.displays.map { display in DesktopEffect.refreshWorkspaceNavigation(state.workspaceKey(on: state.surfaceKey(for: display))) } : []
            let border = accentChanged || previous.overlays.focusBorder != next.overlays.focusBorder ? [state.focusBorder] : []
            let radial = state.interactionMode[case: \.radial]
            let preview = radial.map { state.showRadial($0) } ?? []
            try await DomainError<ControlReason>.catching {
                try await (navigation + border + preview).async.forEach { effect in try await perform(effect, in: state) }
            }
        }
    }

    private func loadSettings() throws(DomainError<ControlReason>) {
        let saved = try (settingsLoaded ? nil : settingsFile).flatMap { file throws(DomainError<ControlReason>) in try file.load() }
        _ = saved.map { settings in
            var loaded = settings
            loaded.clamp()
            state.settings = loaded
        }
        settingsLoaded = true
    }

    @discardableResult func shutdown() async -> [DesktopEffect] {
        exchange(&animations, with: [:]).values.forEach { $0.cancel() }
        exchange(&reveals, with: [:]).values.forEach { reveal in reveal.cancel() }
        return await dispatch(.shutdown)
    }

    // --- [EFFECTS]

    private func perform(_ effect: DesktopEffect, in desktop: DesktopState) async throws(DomainError<ControlReason>) {
        switch (effect, effects) {
        case (.persistWorkspaceLayout(let layout), _): try await layoutPersistence?.save(layout)
        case (.deleteWorkspaceLayout(let id), _): try await layoutPersistence?.delete(id)
        case (.scheduleStashReveal(let windowID, let delay), _):
            reveals.updateValue(Task { [weak self, clock] in await clock.ticks(every: delay, limit: 1) { _ = await self?.dispatch(.stashRevealDue(windowID: windowID)) } }, forKey: windowID)?.cancel()
        case (.cancelStashReveal(let windowID), _): reveals.removeValue(forKey: windowID)?.cancel()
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
                    defer { pacer.stop(); continuation.finish() }
                    await ticks.forEach { elapsed in
                        _ = await self?.dispatch(.stripMotionTick(workspace: key, motion: motion, elapsed: elapsed))
                    }
                default: _ = await self?.dispatch(.stripMotionTick(workspace: key, motion: motion, elapsed: motion.duration))
                }
            }
            animations.updateValue(task, forKey: key)?.cancel()
        case (_, nil): try await liveSession().perform(effect, settings: desktop.settings, on: desktop.activeDisplay)
        }
    }

    private func write(_ requests: [FrameWriteRequest], motion: WindowMotion, into next: inout DesktopState) async throws(DomainError<ControlReason>) {
        let active = requests.filter { !next.layoutParkedWindows.contains(.init(rawValue: $0.windowID)) }
        let receipt: (writes: [CGWindowID: FrameWriteOutcome], failures: [DomainError<WindowServerReason>])
        switch (effects, active) {
        case (_, []): receipt = ([:], [])
        case (let injected?, _):
            await injected(.writeFrames(active))
            receipt = (Dictionary(active.map { ($0.windowID, .applied($0.targetFrame)) }, uniquingKeysWith: { _, last in last }), [])
        case (nil, _):
            switch Result(catching: liveSession) {
            case .success(let session): receipt = await session.write(active, motion: motion)
            case .failure(let error):
                requests.forEach { request in next.settle(request, applied: nil, from: state) }
                throw error
            }
        }
        let failures = requests.compactMap { request -> DomainError<WindowServerReason>? in
            let result = receipt.writes[request.windowID]
            next.settle(request, applied: result?.applied, from: state)
            return switch result {
            case .applied: nil
            case .failure(let error): error
            case .skippedStale, nil: DomainError(subject: "window \(request.windowID) frame", reason: .cancelled)
            }
        } + receipt.failures
        switch failures {
        case []: break
        default: throw .init(subject: "frame writes", reason: .windowServer(.init(subject: "frame writes", reason: .attempts(failures))))
        }
    }

    private func liveSession() throws(DomainError<ControlReason>) -> WindowServerSession {
        let live: WindowServerSession =
            switch session {
            case let open?: open
            case nil: try DomainError<ControlReason>.catching { try WindowServerSession(stateDirectory: stateDirectory, hud: hud, clock: clock) }
            }
        session = live
        return live
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {
    fileprivate func claims(_ gesture: TrackpadGestureEvent.Kind) -> Bool {
        switch interactionMode {
        case .radial, .swiping: true
        case .idle: gesture.binding.flatMap { binding in policy.gestureBindings[binding] } != nil
        case .dragging, .switcher, .zoneEditing, .capturingWorkspace: false
        }
    }
}

extension Clock where Duration == Swift.Duration {
    fileprivate func ticks(every interval: Duration, limit: Int, _ tick: () async -> Void) async {
        await AsyncTimerSequence(interval: interval, clock: self).prefix(limit).forEach { _ in await tick() }
    }
}
