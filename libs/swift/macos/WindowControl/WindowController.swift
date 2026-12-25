internal import Algorithms
internal import AppIntents
internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Files
public import Foundation
internal import IdentifiedCollections
internal import Interface
public import Keyboard
public import Logging
internal import OrderedCollections
internal import Pointer
public import Privacy
internal import Processes
public import ServiceLifecycle
internal import System
public import Tagged
internal import Trackpad
public import WindowServer
internal import os

// --- [VALUES] --------------------------------------------------------------------------

private let ownPID = ProcessInfo.processInfo.processIdentifier

// --- [TYPES] ---------------------------------------------------------------------------

public struct CommandExecutionSummary: Equatable, Codable, Sendable {
    public let command: WindowCommand
    public let target: WindowTarget
    public let modifiers: Set<Modifier>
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

public actor WindowController: Service {
    private(set) var state: DesktopState {
        didSet {
            let next = state
            latest.withLock { current in current = next }
            let desktop = TapContext.Desktop(next)
            let affectedTap = TapContext.Desktop(oldValue) == desktop ? nil : tap
            affectedTap?.update { context in context.desktop = desktop }
            tap?.followPointer(next.readsPointer)
            state.workspacePlacementUpdates(since: oldValue).forEach(placements.yield)
            publish()
        }
    }
    private let stateDirectory: FilePath?
    private let recovery: (executable: FilePath, arguments: [String])?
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
    private let lock = AsyncLock()
    private var published: DesktopSnapshot?
    private var session: WindowServerSession?
    private var shown = DesktopOverlays()
    private var registrar: Task<HotkeyRegistrar, Never>?
    private var shortcutError: WindowControlError?
    private var eventTapError: WindowControlError?
    private var trackpadError: WindowControlError?
    private var tap: EventTapRouter?
    private var dragConfirmation = DragConfirmation()
    private var isOnConsole = true
    private var ready: Deferred<Void, WindowControlError>?
    private var multitouch: MultitouchRecognizer?
    private var focusObservation: (pid: pid_t, task: Task<Void, Never>)?
    private var settingsLoaded = false
    private var timers: [DesktopTimer: Task<Void, Never>] = [:]

    public static var defaultDirectory: URL { .applicationSupportDirectory.appending(component: Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName) }

    public init(
        directory: URL = defaultDirectory, scheme: String? = nil, recovery: (executable: URL, arguments: [String])? = nil, defaults: WindowSettings = .default,
        logger: Logging.Logger = Logging.Logger(label: "WindowControl")
    ) {
        self.init(
            stateDirectory: directory.filePath, scheme: scheme, recovery: recovery.map { command in (command.executable.filePath, command.arguments) }, initialState: DesktopState(settings: defaults),
            logger: logger)
    }

    init(
        stateDirectory: FilePath? = nil, scheme: String? = nil, recovery: (executable: FilePath, arguments: [String])? = nil, initialState: DesktopState = DesktopState(),
        layoutPersistence: LayoutPersistence? = nil, effects: (@Sendable (DesktopEffect) async -> Void)? = nil, clock: any Clock<Duration> = ContinuousClock(),
        logger: Logging.Logger = Logging.Logger(label: "WindowControl")
    ) {
        let feedback = Broadcast<DesktopEvent>()
        var initial = initialState
        initial.settings.clamp()
        state = initial
        self.stateDirectory = stateDirectory
        self.recovery = recovery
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
        timers.values.forEach { timer in timer.cancel() }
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

    // --- [LIFECYCLE]

    public func run() async throws(WindowControlError) {
        let inputs = Broadcast<InputEvent>()
        let claimed: Task<HotkeyRegistrar, Never> =
            switch registrar {
            case nil: Task { @MainActor [stateDirectory, recovery] in HotkeyRegistrar(broadcast: inputs, journal: stateDirectory.map(Self.systemOverrides), recovery: recovery) }
            case _?: throw WindowControlError.alreadyRunning
            }
        registrar = claimed
        defer { registrar = nil }
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Window shortcuts and gestures")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let ready = Deferred<Void, WindowControlError>()
        self.ready = ready
        defer { ready.resolve(with: .failure(.cancelled)) }
        unsafe AppDependencyManager.shared.add { [self, ready] in
            try await ready.value()
            return self
        }
        try loadSettings()
        try await WindowControlError.catching { try await hud.configure(state.settings.overlays) }
        try await reloadWorkspaceLayouts()
        let session = try await liveSession()
        await Permission.request([.accessibility]).forEach { missing in logger.warning("\(missing)") }
        let hotkeys = await claimed.value
        let host = merge(await WindowServerSession.workspaceEvents(excluding: ownPID), KeyboardLayout.inputSourceChanges().map(DesktopEvent.keyboardLayoutChanged))
        let topology = Result { () throws(DesktopError) in try DisplayTopology.changes(on: session.connection) }
        let router = EventTapRouter(broadcast: inputs, policy: state.settings.input.eventTap, acceptsHeldKeys: { GlobalHotKey.acceptsInput && hotkeys.acceptsInput })
        let moves = router.pointerMoves.stream(bufferingPolicy: .bufferingNewest(1))
        let local = merge(merge(inputs.stream(), moves).map(DesktopEvent.input), feedback.stream(), host)
        tap = router
        multitouch = MultitouchRecognizer(connection: session.connection, policy: state.settings.input.multitouch, broadcast: inputs) { [latest] kind in latest.withLock { $0.claims(kind) } }
        let socket = state.settings.socket
        let server = Result { () throws(WindowServerError) in try session.connection.notifications(for: Set(WindowServerNotification.allCases)) }
        let outcome = await withTaskGroup(of: WindowControlError?.self) { group in
            group.addTask {
                await WindowControlError.failure { () async throws(WindowControlError) in
                    let notifications = try server.mapError { error in WindowControlError.windowServer(error) }.get()
                    let displays = try topology.mapError { error in WindowControlError.desktop(error) }.get().map { (snapshot: DisplayTopology) -> DesktopEvent in
                        .displaysChanged(
                            displays: snapshot.displays, activeDisplayID: snapshot.activeDisplayID, spacesByDisplay: snapshot.spacesByDisplay.mapValues(Tagged<Space, UInt64>.init(rawValue:)),
                            managed: OrderedSet(snapshot.managedSpaces.flatMap { display, spaces in spaces.map { space in ZoneSurfaceKey(displayUUID: display, spaceID: .init(rawValue: space)) } }))
                    }
                    try await self.installInputs(hotkeys)
                    let native = notifications.map { change -> DesktopEvent in
                        session.wallpaper.invalidate(for: change, on: session.connection)
                        return .windowServer(change)
                    }
                    let events = merge(native, displays, local).coalesced(by: \.coalescingKey, limit: 256).cancelOnGracefulShutdown()
                    try await WindowControlError.catching { try await events.forEach { event in await self.receive(event, from: session) } }
                }
            }
            group.addTask {
                await self.act(onEach: await MultitouchDevice.changes(), orWarn: "Trackpads connected from now on stay unused") { await self.reattachDevices(attempts: 4, after: .seconds(1)) }
                return nil
            }
            group.addTask {
                await self.act(onEach: await UserKeyMappings.arrivals(), orWarn: "The hyper key stays off on a keyboard connected from now on") { await self.remapHyperKey(with: hotkeys) }
                return nil
            }
            group.addTask {
                await self.monitorEventTap()
                return nil
            }
            group.addTask {
                await self.followConsole(with: hotkeys)
                return nil
            }
            group.addTask {
                await self.followAccessibility()
                return nil
            }
            switch (socket.enabled, stateDirectory) {
            case (true, let directory?):
                group.addTask { [logger] in
                    await WindowControlError.failure { () async throws(WindowControlError) in
                        try await self.serve(at: directory.appending("window-control.sock"), socket, onDrop: { [logger] error in logger.warning("\(error)") })
                    }
                }
            case (false, _), (_, nil): ()
            }
            let first = await group.next()
            group.cancelAll()
            return first.flatMap(\.self)
        }
        focusObservation.take()?.task.cancel()
        tap.take()?.stop()
        multitouch.take()?.stop()
        let remapping = await hotkeys.unregisterAll()
        state.bindings = BindingStore()
        registrations = [:]
        let restoration = await withTaskCancellationShield { () async -> [WindowControlError?] in
            let desktop = await WindowControlError.failure { () async throws(WindowControlError) in try await shutdown() }
            await hud.shutdown()
            shown = DesktopOverlays()
            let shortcuts = await hotkeys.restoreSymbolicHotKeys().failures
            let parked = await WindowControlError.failure { () async throws(WindowControlError) in try await WindowControlError.catching { try await session.parkRegistry.shutdown() } }
            return [desktop, parked] + shortcuts.map(Optional.some)
        }
        session.connection.accessibility.shutdown()
        self.session = nil
        state.layoutParkedWindows.removeAll()
        switch WindowControlError([outcome, remapping] + restoration) {
        case let failure?: throw failure
        case nil: ()
        }
    }

    private static func systemOverrides(in directory: FilePath) -> FilePath { directory.appending("system-overrides.json") }

    @MainActor public static func restoreSystemKeys(directory: URL = defaultDirectory) throws(WindowControlError) {
        let hotkeys = HotkeyRegistrar(broadcast: Broadcast(), journal: systemOverrides(in: directory.filePath))
        switch WindowControlError([hotkeys.unregisterAll()] + hotkeys.restoreSymbolicHotKeys().failures.map(Optional.some)) {
        case let failure?: throw failure
        case nil: ()
        }
    }

    @discardableResult public func reloadWorkspaceLayouts() async throws(WindowControlError) -> [WorkspaceLayoutSnapshot] {
        try await lock.withLock { () async throws(WindowControlError) in
            let loaded = try await layoutPersistence?.loadAll()
            state.workspaceLayouts = loaded?.keyed(by: \.id) ?? state.workspaceLayouts
            return snapshot.workspaceLayouts
        }
    }

    private func liveSession() async throws(WindowControlError) -> WindowServerSession {
        switch session {
        case let open?: return open
        case nil:
            let live = try WindowControlError.catching { try WindowServerSession(stateDirectory: stateDirectory, hud: hud, clock: clock) }
            session = live
            do throws(WindowServerError) { _ = try await live.parkRegistry.recoverPendingJournal() } catch {
                switch error {
                case .recoveryPending: logger.warning("Parked windows remain pending recovery", error: error)
                default:
                    session = nil
                    throw WindowControlError.windowServer(error)
                }
            }
            do throws(WindowServerError) { try live.showHiddenWindows() } catch { logger.warning("Windows hidden by an animation could not be shown again", error: error) }
            return live
        }
    }

    func shutdown() async throws(WindowControlError) {
        exchange(&timers, with: [:]).values.forEach { timer in timer.cancel() }
        _ = try await lock.withLock { () async throws(WindowControlError) in try await apply(.shutdown) }
    }

    // --- [SETTINGS]

    public func update(_ edit: @Sendable (inout WindowSettings) -> Void) async throws(WindowControlError) {
        try await lock.withLock { () async throws(WindowControlError) in
            try loadSettings()
            var next = state.settings
            edit(&next)
            let previous = state.settings
            let hotkeys = await registrar?.value
            let keyboardChanged = previous.bindings != next.bindings || previous.input.hyperKey != next.input.hyperKey || previous.input.reservedShortcutCacheTTL != next.input.reservedShortcutCacheTTL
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
                let rollback = await withTaskCancellationShield { () async -> [WindowControlError?] in
                    let saved = WindowControlError.failure { () throws(WindowControlError) in try settingsFile?.save(previous) }
                    let shortcuts = await WindowControlError.failure { () async throws(WindowControlError) in
                        switch updatingKeys {
                        case let hotkeys?: state.bindings = try await configureHotKeys(hotkeys, settings: previous)
                        case nil: ()
                        }
                    }
                    return [saved, shortcuts]
                }
                throw error.adding(rollback)
            }
            switch keyboardChanged {
            case true: tap?.cancelSwitcher()
            case false: ()
            }
            state.bindings = bindings
            let rescanning = previous.input.windows == next.input.windows ? nil : session
            let exclusionErrors =
                switch rescanning {
                case let session?: await removeExcludedWindows(from: session, matching: next.input.windows)
                case nil: [WindowControlError]()
                }
            let unsaved = WindowControlError.failure { () throws(WindowControlError) in
                switch exclusionErrors {
                case []: ()
                default:
                    next.input.windows = previous.input.windows
                    try settingsFile?.save(next)
                }
            }
            let unconfigured = await WindowControlError.failure { () async throws(WindowControlError) in _ = try await apply(.settingsChanged(next)) }
            let tapRefusal: WindowControlError? =
                switch next.input.eventTap {
                case previous.input.eventTap: nil
                default: configureEventTap(next.input.eventTap)
                }
            let deviceRefusal = previous.input.multitouch == next.input.multitouch ? nil : refreshDevices(policy: next.input.multitouch)
            switch registrar {
            case .some where previous.socket != next.socket: logger.notice("Socket settings take effect at the next controller start")
            case .some, nil: ()
            }
            let readmission: [WindowControlError] =
                switch rescanning {
                case let session?: await apply(observations: session.observations(in: state))
                case nil: []
                }
            let refusals: [WindowControlError] = [unsaved, unconfigured, tapRefusal, deviceRefusal].compactMap(\.self)
            switch WindowControlError(exclusionErrors + refusals + readmission) {
            case let failure?: throw failure
            case nil: ()
            }
        }
    }

    private func loadSettings() throws(WindowControlError) {
        let saved = try (settingsLoaded ? nil : settingsFile).flatMap { file throws(WindowControlError) in try file.load() }
        switch saved {
        case (let loaded, let refused)?:
            state.settings = loaded
            _ = refused.map { refused in logger.warning("Settings this version cannot read keep their defaults: \(refused)") }
        case nil: ()
        }
        settingsLoaded = true
    }

    private func removeExcludedWindows(from session: WindowServerSession, matching filter: WindowFilterPolicy) async -> [WindowControlError] {
        let tracked = state.windows.keys.sorted()
        let queried = tracked.isEmpty ? [] : session.connection.observedWindows(tracked.map(\.rawValue), reading: .all)
        let records: IdentifiedArrayOf<WindowRecord>
        switch queried {
        case let confirmed?: records = confirmed
        case nil:
            let refusal = WindowServerError.unanswered
            return [WindowControlError.windowServer(refusal)]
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
            switch state.stash[id: id]?.restoredFrame ?? state.deferredUnstashFrames[id] {
            case let frame? where frame != window.frame:
                let request = FrameWriteRequest(windowID: record.id, pid: window.pid, targetFrame: frame)
                var next = state
                _ = try await write([request], motion: .instant, policy: FrameWritePolicy(), from: state, into: &next)
            default: ()
            }
        default: ()
        }
        _ = try await apply(.windowServer(.window(record.id, .destroyed)))
    }

    // --- [INPUT]

    public func setShortcutsSuspended(_ suspended: Bool) async {
        await registrar?.value.setSuspended(suspended)
        registrations = await registrar?.value.registrationAvailability ?? [:]
        let suspendedTap = suspended ? tap : nil
        suspendedTap?.cancelSwitcher()
    }

    private func installInputs(_ hotkeys: HotkeyRegistrar) async throws(WindowControlError) {
        try await lock.withLock { () async throws(WindowControlError) in
            do throws(WindowControlError) { state.bindings = try await configureHotKeys(hotkeys, settings: state.settings) } catch { logger.warning("Desktop shortcuts unavailable", error: error) }
            await Permission.request([.listenEvent]).forEach { missing in logger.warning("\(missing)") }
            configureEventTap(state.settings.input.eventTap)
            refreshDevices(policy: state.settings.input.multitouch)
        }
    }

    private func configureHotKeys(_ hotkeys: HotkeyRegistrar, settings: WindowSettings) async throws(WindowControlError) -> BindingStore<SystemShortcut> {
        do throws(WindowControlError) {
            var input = settings.input
            input.hyperKey = isOnConsole ? input.hyperKey : nil
            let shortcuts = try await hotkeys.configure(bindings: settings.bindings, input: input, eventTap: tap)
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

    private func monitorEventTap() async {
        await clock.ticks(every: state.settings.input.eventTap.recoveryDelay) {
            tap?.setCondition(.accessible, isMet: Permission.accessibility.status() == .granted)
            switch tap {
            case let tap? where tap.isAdmitted && (!tap.isRunning || eventTapError.map({ error in error[case: \.eventTapCutOff] == nil }) == true):
                switch Result(catching: { () throws(WindowControlError) in try tap.start(policy: state.settings.input.eventTap) }) {
                case .success:
                    eventTapError = nil
                    await GlobalHotKey.retryUnavailable()
                    logger.info("Restored desktop event tap")
                case .failure(let error): eventTapError = error
                }
            case let tap: tap?.refresh()
            }
        }
    }

    private func followConsole(with hotkeys: HotkeyRegistrar) async {
        switch Result(catching: { () throws(DesktopError) in try LoginSession.systemEvents() }) {
        case .success(let events):
            await chain([()].async, events).map { _ in (CGSessionCopyCurrentDictionary() as? [String: Any])?[kCGSessionOnConsoleKey] as? Bool != false }.removeDuplicates().forEach { onConsole in
                isOnConsole = onConsole
                admitEventTap(where: .onConsole, isMet: onConsole)
                await remapHyperKey(with: hotkeys)
            }
        case .failure(let error): logger.warning("Input is filtered for other login sessions too: \(error)")
        }
        _ = await Deferred<Void, Never>().outcome()
    }

    private func remapHyperKey(with hotkeys: HotkeyRegistrar) async {
        do throws(WindowControlError) { try await lock.withLock { () async throws(WindowControlError) in try await hotkeys.remap(isOnConsole ? state.settings.input.hyperKey : nil) } } catch {
            logger.warning("The hyper key could not follow the keyboards or the login session", error: error)
        }
    }

    private func followAccessibility() async {
        switch Result(catching: { () throws(PrivacyError) in try Permission.changes(of: [.accessibility]) }) {
        case .success(let changes): await changes.forEach { statuses in admitEventTap(where: .accessible, isMet: statuses[.accessibility] == .granted) }
        case .failure(let error): logger.warning("A change of the accessibility permission is noticed late: \(error)")
        }
        _ = await Deferred<Void, Never>().outcome()
    }

    private func admitEventTap(where condition: TapCondition, isMet: Bool) {
        tap?.setCondition(condition, isMet: isMet)
        configureEventTap(state.settings.input.eventTap)
    }

    private func refreshDragTargets(in session: WindowServerSession) {
        let records =
            state.settings.input.eventTap.drag.map { _ in session.connection.windows(matching: state.settings.input.windows, reading: [.onscreen, .spaces]).filter(state.acceptsDragTarget).elements }
            ?? []
        tap?.update { context in context.windows = records }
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

    private func act(onEach arrivals: some AsyncSequence<Void, any Error> & Sendable, orWarn warning: String, _ body: @Sendable () async -> Void) async {
        switch await Result(catching: { try await arrivals.debounce(for: .milliseconds(250)).forEach { _ in await body() } }) {
        case .success: ()
        case .failure(let error): logger.warning("\(warning): \(error)")
        }
        _ = await Deferred<Void, Never>().outcome()
    }

    private func reattachDevices(attempts: Int, after pause: Duration) async {
        switch refreshDevices() {
        case .some where attempts > 1:
            switch await Result(catching: { try await clock.sleep(for: pause) }) {
            case .success: await reattachDevices(attempts: attempts - 1, after: pause * 2)
            case .failure: ()
            }
        case .some, nil: ()
        }
    }

    // --- [SNAPSHOTS]

    public func snapshots() -> AsyncStream<DesktopSnapshot> { changes.stream(initial: [snapshot], bufferingPolicy: .bufferingNewest(1)) }

    public func workspacePlacements() -> AsyncStream<WorkspacePlacementProgress> { placements.stream(initial: state.pendingWorkspacePlacement.map { [$0.progress] } ?? []) }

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

    // --- [OBSERVATION]

    private func receive(_ event: DesktopEvent, from session: WindowServerSession) async { await observe { await reconcile(event, in: session) } }

    private func observe(_ work: () async -> Void) async {
        do throws(WindowControlError) { try await lock.withLock { () async throws(WindowControlError) in await work() } } catch .cancelled {} catch { logger.error("\(error)") }
    }

    private func reconcile(_ event: DesktopEvent, in session: WindowServerSession) async {
        switch event {
        case .displaysChanged:
            session.wallpaper.invalidate()
            await apply(observations: [event])
            await refreshObservations(in: session)
            refreshDragTargets(in: session)
            ready?.resolve()
        case .keyboardLayoutChanged(let layout):
            let legends = Dictionary(uniqueKeysWithValues: (0..<128 as Range<CGKeyCode>).compactMap { code in layout?.legend(for: code)?.lowercased().first.map { legend in (code, legend) } })
            tap?.update { context in context.legends = legends }
            await apply(observations: [event])
        case .frontmostChanged(let pid): await observeFrontmost(pid, in: session)
        case .input(.hotKeyAvailabilityChanged): registrations = await registrar?.value.registrationAvailability ?? [:]
        case .input(.eventTapCutOff(let until)):
            let error = WindowControlError.eventTapCutOff(until: until)
            eventTapError = error
            logger.error("\(error)")
        case .input(.eventTapRestored): eventTapError = nil
        case .input(.dragHover(let hover)) where !hover.grip.isModifierDrag:
            let interval = state.settings.input.eventTap.drag?.confirmationInterval ?? .zero
            let confirmed = dragConfirmation.admit(hover, at: .now, askingEvery: interval) { session.connection.window(id: hover.grip.window.id, reading: []) }
            await apply(observations: confirmed.map { hover in .input(.dragHover(hover)) })
        case .windowServer(.secureInputChanged(let isActive)):
            tap?.update { context in context.secureInputActive = isActive }
            await apply(observations: [event])
        case .windowServer(.missionControlChanged(let isActive)):
            tap?.update { context in context.missionControlActive = isActive }
            await apply(observations: [event])
            refreshDragTargets(in: session)
        case .windowServer(.window(let id, .destroyed)):
            let pid = state.windows[.init(rawValue: id)]?.pid
            session.connection.frameWriter.invalidate(windowID: id)
            tap?.update { context in context.replace(id, with: nil) }
            await apply(observations: [event])
            switch pid {
            case let pid?:
                let remaining = state.windows.values.filter { window in window.pid == pid }.map(\.id.rawValue).sorted()
                let records = remaining.isEmpty ? [] : session.connection.windows(remaining)
                await apply(observations: session.windowObservations(records, in: state))
            case nil: ()
            }
        case .windowServer(.window(let id, .hidden)):
            tap?.update { context in context.replace(id, with: nil) }
            await apply(observations: [event])
        case .windowServer(.frontmostApplicationChanged(let pid)) where pid != ownPID:
            await observeFrontmost(pid, in: session)
            await apply(observations: [event])
        case .windowServer(.application(let pid, isResponsive: true)) where pid == state.frontmostPID:
            await observeFrontmost(pid, in: session)
            await apply(observations: [event])
        case .windowServer(.window(_, .reordered)):
            await apply(observations: [.windowsReordered(ServerConnection.stackedWindows.map { record in .init(rawValue: record.id) })])
            refreshDragTargets(in: session)
        case .windowServer(.window(let id, .moved)), .windowServer(.window(let id, .resized)):
            let record = session.connection.window(id: id, reading: state.windows[.init(rawValue: id)] == nil ? .all : [.spaces])
            let snapshot = record.flatMap { session.snapshot(of: $0, in: state) }
            let target = record.flatMap { value in snapshot != nil && state.acceptsDragTarget(value) ? value : nil }
            tap?.update { context in context.replace(id, with: target) }
            await apply(observations: [snapshot.map(DesktopEvent.windowObserved) ?? event])
        case .windowServer(.window(let id, .shown)), .windowServer(.window(let id, .created)), .windowServer(.window(let id, .addedToSpace)), .windowServer(.window(let id, .removedFromSpace)):
            await apply(observations: session.windowObservations(id, in: state) + [event])
            refreshDragTargets(in: session)
        case .windowServer(.window(let id, .titleChanged)): await apply(observations: session.windowObservations(id, in: state) + [event])
        case .windowServer(.activeSpaceChanged):
            await apply(observations: [event])
            refreshDragTargets(in: session)
        default: await apply(observations: [event])
        }
    }

    private func observeFrontmost(_ pid: pid_t?, in session: WindowServerSession) async {
        switch (focusObservation?.pid, pid) {
        case (let old?, let new?) where old == new: ()
        case (_, let pid):
            focusObservation.take()?.task.cancel()
            await apply(observations: [.frontmostChanged(pid)])
            focusObservation = pid.map { pid in
                (
                    pid,
                    Task { [weak self, logger] in
                        do throws(WindowServerError) {
                            let changes = try await session.connection.focusedWindowChanges(of: pid)
                            await changes.forEach { _ in await self?.observeFocus(of: pid, in: session) }
                        } catch where Task.isCancelled {} catch { logger.debug("\(error)") }
                        await self?.finishFocusObservation(of: pid)
                    }
                )
            }
            await refreshObservations(in: session)
        }
    }

    private func observeFocus(of pid: pid_t, in session: WindowServerSession) async { await observe { await refreshObservations(in: session, focusOnlyFor: pid) } }

    private func finishFocusObservation(of pid: pid_t) {
        switch focusObservation?.pid {
        case let current? where current == pid && !Task.isCancelled: focusObservation = nil
        default: ()
        }
    }

    private func refreshObservations(in session: WindowServerSession, focusOnlyFor owner: pid_t? = nil) async {
        switch owner {
        case let pid? where state.frontmostPID == pid && !Task.isCancelled:
            let filter = state.settings.input.windows
            let spaces = state.activeSpaceByDisplay.values.map(\.rawValue)
            switch await session.focusCandidate(of: pid, visibleSpaces: spaces, fallingBackTo: session.connection.observedWindows(matching: filter, reading: [.spaces])) {
            case .success(let focused) where !Task.isCancelled:
                let id = focused.map(WindowSnapshot.ID.init(rawValue:))
                switch id {
                case let id? where state.windows[id]?.pid != pid || state.pendingWorkspacePlacement?.expectsProcess(pid) == true:
                    await apply(observations: session.windowObservations(id.rawValue, in: state))
                default: ()
                }
                await apply(observations: [.focusObserved(id.flatMap { state.windows[$0]?.pid == pid ? $0 : nil })])
            default: ()
            }
        case nil: await apply(observations: session.observations(in: state))
        case .some: ()
        }
    }

    // --- [COMMANDS]

    @discardableResult public func open(_ url: URL) async throws(WindowControlError) -> WindowControlReply {
        let request: WindowControlRequest =
            switch scheme {
            case let scheme?: try WindowControlRequest(url, scheme: scheme)
            case nil: throw WindowControlError.invalidURL(url.absoluteString)
            }
        try await ready?.value()
        return try await handle(request)
    }

    public func execute(_ command: WindowCommand, target: WindowTarget = .focused, modifiers: Set<Modifier> = []) async throws(WindowControlError) -> CommandExecutionSummary {
        try await lock.withLock { () async throws(WindowControlError) in
            let shiftHeld = modifiers.contains(.shift)
            let window = command.requiresTargetWindow(shiftHeld: shiftHeld) ? state.resolveWindow(for: target) : nil
            try validate(command, window: window, shiftHeld: shiftHeld)
            let resolved = window.map { window in WindowTarget.window(id: window.id) } ?? target
            let result = try await apply(.execute(command: command, target: resolved, shiftHeld: shiftHeld))
            return CommandExecutionSummary(
                command: command, target: target, modifiers: modifiers, resolvedWindowID: window?.id, frames: result.frames, spaceSwitch: result.spaceSwitch, focusedWindowID: state.focusedWindowID)
        }
    }

    public func applyWorkspaceLayout(_ id: WorkspaceLayoutSnapshot.ID, onProgress: @Sendable (WorkspacePlacementProgress) -> Void = { _ in }) async throws(WindowControlError) {
        _ = try await execute(.workspace(.apply(id: id)))
        switch state.pendingWorkspacePlacement?.layout.id {
        case id:
            _ = await workspacePlacements().first { placement in
                switch placement.layoutID {
                case id:
                    onProgress(placement)
                    return placement.pending == 0
                default: return true
                }
            }
        default: ()
        }
    }

    private func validate(_ command: WindowCommand, window: WindowSnapshot?, shiftHeld: Bool) throws(WindowControlError) {
        switch command {
        case .paired(let primary, let opposite): try validate(shiftHeld ? opposite : primary, window: window, shiftHeld: false)
        case .workspace(.setLayoutMode(let destination, _)): try validate(destination)
        case .workspace(.moveWindow) where window.flatMap(state.workspaceMembershipSource(for:)) == nil: throw WindowControlError.windowNotFound
        case .workspace(.moveWindow(let destination)): try validate(.logical(key: destination))
        case .workspace(.switchTo(let slot, let surface)):
            switch surface ?? state.activeDisplay.map(state.surfaceKey(for:)) {
            case let destination?: try validate(.logical(key: LogicalWorkspaceKey(surface: destination, slot: slot)))
            case nil: throw WindowControlError.windowServer(.absent)
            }
        case .workspace(.applyNamed(let name)) where state.workspaceLayout(named: name) == nil: throw WindowControlError.layoutNotFound(name)
        case .workspace(.apply(let id)) where state.workspaceLayouts[id] == nil, .workspace(.delete(let id)) where state.workspaceLayouts[id] == nil:
            throw WindowControlError.layoutNotFound(id.rawValue.uuidString)
        case _ where command.requiresTargetWindow(shiftHeld: shiftHeld) && window == nil: throw WindowControlError.windowNotFound
        default: ()
        }
    }

    private func validate(_ destination: WorkspaceTarget) throws(WindowControlError) {
        switch state.workspaceKey(for: destination) {
        case let key? where state.accepts(key): ()
        default: throw WindowControlError.windowServer(.absent)
        }
    }

    // --- [DISPATCH]

    @discardableResult func dispatch(_ event: DesktopEvent) async -> [DesktopEffect] {
        do throws(WindowControlError) { return try await lock.withLock { () async throws(WindowControlError) in try await apply(event).effects } } catch .cancelled { return [] } catch {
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
            await apply(observations: session.observations(in: state, pending: placement))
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
        var reduced = next.reduce(event)
        switch (layoutPersistence, next.pendingWorkspacePlacement?.layout) {
        case (let persistence?, let layout?) where next.workspacePlacementRevision != state.workspacePlacementRevision:
            let located = await persistence.located(layout)
            next = state
            next.workspaceLayouts[layout.id] = located
            reduced = next.reduce(event)
        case (_, _): ()
        }
        let planned = reduced + workspaces.flatMap { key in next.reconcile(key) }
        let actions: [DesktopEffect]
        var failures: [WindowControlError] = []
        var frames: [WindowFrameChange] = []
        var spaceSwitch: NativeSpaceSwitch?
        switch planned.compactMap({ $0[case: \.switchNativeSpace] }).first {
        case let target? where effects == nil:
            do throws(WindowControlError) {
                let connection = try await liveSession().connection
                let display: UUID? =
                    switch target {
                    case .spaceID: next.pendingActivation?.destination.surface.displayUUID
                    case .space, .next, .previous: next.activeDisplay?.uuid
                    }
                let switched = try await WindowControlError.catching { try await connection.switchSpace(to: target, settlingWithin: next.policy.spaceSwitchTimeout, on: display, clock: self.clock) }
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
        let (motion, policy): (WindowMotion, FrameWritePolicy) =
            switch (event, next.interactionMode) {
            case (.stripMotionTick, _), (_, .dragging), (_, .swiping): (.instant, FrameWritePolicy(settlingDelays: []))
            default: (next.settings.motion, FrameWritePolicy())
            }
        let settingsToSave: WindowSettings? =
            switch event {
            case .settingsChanged: nil
            default: state.zones == next.zones ? nil : next.settings
            }
        let (required, remaining) = actions.partitioned { effect in
            switch effect {
            case .parkWindow, .unparkWindow, .persistWorkspaceLayout, .deleteWorkspaceLayout: false
            default: true
            }
        }
        try await prepare(required, in: &next, saving: settingsToSave)
        let interaction = next.overlays
        let unshown = await WindowControlError.failure { () async throws(WindowControlError) in
            try await show(DesktopOverlays(panel: interaction.panel, preview: interaction.preview, border: shown.border, navigation: shown.navigation), in: next)
        }
        failures += [unshown].compactMap(\.self)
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
                    let writes = try await write(requests, motion: motion, policy: policy, from: source, into: &next)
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
                case .focusWindow(let id, let pid, _, _):
                    focusAccepted = false
                    switch next.windows[id] {
                    case let window? where window.pid == pid && !next.layoutParkedWindows.contains(id) && window.nativeMembershipConfirmed:
                        try await perform(effect, in: next)
                        next.focusedWindowID = id
                        next.frontmostPID = pid == ownPID ? next.frontmostPID : pid
                        next.nextMRURank += 1
                        next.windows[id]?.mruRank = -next.nextMRURank
                        focusAccepted = true
                    default: throw WindowControlError.windowNotFound
                    }
                case .warpCursor where !focusAccepted, .flashToast where !failures.isEmpty: ()
                default: try await perform(effect, in: next)
                }
            } catch {
                switch effect {
                case .focusWindow(let id, _, _, _):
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
        next.endHiddenMotions()
        switch next.command(boundTo: event) {
        case let command? where effects == nil && failures.isEmpty && actions.contains(where: { effect in effect.is(\.writeFrames) }): await hud.announce(String(localized: command.title))
        case .some, nil: ()
        }
        let previous = exchange(&state, with: next)
        schedule(next.timers)
        let unsettled = await WindowControlError.failure { () async throws(WindowControlError) in try await show(next.overlays, in: next) }
        failures += [unsettled].compactMap(\.self)
        let live = previous.windows.keys == next.windows.keys ? nil : session
        live?.connection.setObservedWindows(next.windows.keys.sorted().lazy.map(\.rawValue))
        switch session {
        case let session? where !unconfirmedFocus.isEmpty:
            let front = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier }
            let focused: CGWindowID? =
                switch front {
                case let pid? where pid != ownPID:
                    switch await Result(catching: { () async throws(WindowServerError) in try await session.connection.focusedWindow(of: pid) }) {
                    case .success(let id): id
                    case .failure: nil
                    }
                default: nil
                }
            let affected = OrderedSet(unconfirmedFocus + [focused].compactMap(\.self))
            let observed = await session.windowObservations(session.connection.windows(Array(affected)), in: state)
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
        switch WindowControlError(failures) {
        case let failure?: throw failure
        case nil: return (actions, frames, spaceSwitch)
        }
    }

    // --- [EFFECTS]

    private func prepare(_ required: [DesktopEffect], in next: inout DesktopState, saving settings: WindowSettings?) async throws(WindowControlError) {
        var undo: [(window: WindowSnapshot.ID?, effect: DesktopEffect)] = []
        do throws(WindowControlError) {
            try await required.async.forEach { effect async throws(WindowControlError) in
                switch effect {
                case .parkWindow(let id, _, _) where !next.layoutParkedWindows.contains(id):
                    next.layoutParkedWindows.insert(id)
                    undo.append((id, .unparkWindow(windowID: id, targetSpaceID: state.windows[id]?.spaceID)))
                case .unparkWindow(let id, _) where next.layoutParkedWindows.contains(id):
                    next.layoutParkedWindows.remove(id)
                    (state.windows[id] ?? next.windows[id]).map { window in undo.append((id, state.parking(window))) }
                case .persistWorkspaceLayout(let layout): undo.append((nil, state.workspaceLayouts[layout.id].map(DesktopEffect.persistWorkspaceLayout) ?? .deleteWorkspaceLayout(id: layout.id)))
                case .deleteWorkspaceLayout(let id): state.workspaceLayouts[id].map { layout in undo.append((nil, .persistWorkspaceLayout(layout))) }
                default: ()
                }
                try await perform(effect, in: next)
            }
            _ = try settings.map { next throws(WindowControlError) in try settingsFile?.save(next) }
        } catch {
            let failures = await withTaskCancellationShield {
                var failures: [WindowControlError] = []
                await undo.reversed().async.forEach { id, effect in
                    do throws(WindowControlError) { try await perform(effect, in: state) } catch {
                        failures.append(error)
                        id.map { window in
                            state.windows[window]?.nativeMembershipConfirmed = false
                            session.flatMap { session in session.connection.window(id: window.rawValue, reading: .all).flatMap { session.snapshot(of: $0, in: state) } }.map { observed in
                                feedback.yield(.windowObserved(observed))
                            }
                        }
                    }
                }
                return failures
            }
            throw error.adding(failures)
        }
    }

    private func show(_ overlays: DesktopOverlays, in desktop: DesktopState) async throws(WindowControlError) {
        let isNeeded = effects == nil && (session != nil || overlays != DesktopOverlays())
        let live = isNeeded ? try await liveSession() : nil
        shown = overlays
        await live?.show(overlays, in: desktop)
    }

    private func perform(_ effect: DesktopEffect, in desktop: DesktopState) async throws(WindowControlError) {
        switch (effect, effects) {
        case (.persistWorkspaceLayout(let layout), _): try await layoutPersistence?.save(layout)
        case (.deleteWorkspaceLayout(let id), _): try await layoutPersistence?.delete(id)
        case (_, let injected?): await injected(effect)
        case (_, nil): try await liveSession().perform(effect, settings: desktop.settings, on: desktop.activeDisplay)
        }
    }

    // --- [TIMERS]

    private func schedule(_ wanted: Set<DesktopTimer>) {
        timers.filter { timer, _ in !wanted.contains(timer) }.values.forEach { task in task.cancel() }
        let started = wanted.subtracting(timers.keys).compactMap { timer in start(timer).map { task in (timer, task) } }
        timers = timers.filter { timer, _ in wanted.contains(timer) }.merging(started) { running, _ in running }
    }

    private func start(_ timer: DesktopTimer) -> Task<Void, Never>? {
        switch timer {
        case .stashReveal(let id): fire(.stashRevealDue(windowID: id), after: state.policy.stash.hoverRevealDebounce)
        case .hoverFocus(let id): Task { [weak self, clock, policy = state.policy.hoverFocus] in await clock.ticks(every: policy?.delay ?? .zero, limit: 1) { await self?.arriveHover(at: id) } }
        case .placementExpiry(let revision): fire(.workspacePlacementExpired(revision: revision), after: state.policy.windowReadinessTimeout)
        case .stripMotion(let key, _): effects == nil ? state.layoutWorkspaces[key]?.stripMotion.map { motion in animate(motion, of: key, on: state.display(uuid: key.surface.displayUUID)?.id) } : nil
        }
    }

    private func fire(_ event: DesktopEvent, after delay: Duration) -> Task<Void, Never> { Task { [weak self, clock] in await clock.ticks(every: delay, limit: 1) { await self?.carryOut(event) } } }

    private func carryOut(_ event: DesktopEvent) async { _ = await withTaskCancellationShield { await dispatch(event) } }

    private func arriveHover(at id: WindowSnapshot.ID) async {
        let isReachable =
            switch session {
            case let session? where effects == nil: await session.connection.isReachedByPointer(id.rawValue, from: state.frontmostPID)
            case .some, nil: effects != nil
            }
        await carryOut(.hoverFocusDue(windowID: id, isReachable: isReachable))
    }

    private func animate(_ motion: StripMotion, of key: LogicalWorkspaceKey, on display: Display.ID?) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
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
                await ticks.forEach { elapsed in await self?.carryOut(.stripMotionTick(workspace: key, motion: motion, elapsed: elapsed)) }
            default: await self?.carryOut(.stripMotionTick(workspace: key, motion: motion, elapsed: motion.duration))
            }
        }
    }

    private func write(
        _ requests: [FrameWriteRequest], motion: WindowMotion, policy: FrameWritePolicy, from previous: DesktopState, into next: inout DesktopState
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
            case .success(let session):
                receipt = await session.write(
                    active, in: next.displays, motion: motion, policy: policy, proxyStyle: next.settings.overlays.proxy, fallbackCornerRadii: next.policy.fallbackWindowCornerRadii)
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
                return source != nil && source != target && next.stash[id: id] == nil ? request.windowID : nil
            })
        let arrivals = transfers.isEmpty ? [] : session?.connection.windows(Array(transfers), reading: [.spaces]) ?? []
        let failures: [WindowServerError] =
            requests.compactMap { request in
                let result = receipt.writes[request.windowID]
                let verification = effects == nil && transfers.contains(request.windowID) ? arrivals : nil
                let refused = next.settle(request, with: result, from: previous, confirmingWith: verification)
                return switch result {
                case .applied: refused
                case .failure(let error): error
                case .superseded, nil: WindowServerError.cancelled
                }
            } + receipt.failures
        switch WindowServerError(failures) {
        case nil: return receipt.writes
        case let failure?: throw WindowControlError.windowServer(failure)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {
    fileprivate func acceptsDragTarget(_ window: WindowRecord) -> Bool {
        window.ownerPID != ownPID && window.acceptsPointerInput && !window.tags.contains(.fullscreen) && window.matches(visibleSpaces: activeSpaceByDisplay.values.lazy.map(\.rawValue))
    }
}

extension Clock where Duration == Swift.Duration {
    fileprivate func ticks(every interval: Duration, limit: Int = .max, _ tick: () async -> Void) async {
        await AsyncTimerSequence(interval: interval, clock: self).prefix(limit).forEach { _ in await tick() }
    }
}
