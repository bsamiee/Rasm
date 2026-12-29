internal import Algorithms
internal import AppIntents
internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Clocks
internal import Concurrency
internal import Containers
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
    public let resolvedWindow: WindowSnapshot?
    public let submitted: [WindowSnapshot.ID: SystemWindowCommand]
    public let placement: WorkspacePlacementProgress?
    public let frames: [WindowFrameChange]
    public let spaceSwitch: NativeSpaceSwitch?
    public let focusedWindowID: WindowSnapshot.ID?

    public var resolvedWindowID: WindowSnapshot.ID? { resolvedWindow?.id }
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
    private let clock: AnyClock<Duration>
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
    private var windowWatch: (events: ServerConnection.Notifications, subscribed: Set<CGWindowID>?, retry: AsyncStream<Void>.Continuation)?
    private var dock: ProcessInstance?
    private var shown = DesktopOverlays()
    private let stop = Deferred<Void, Never>()
    private let completion = Deferred<Void, WindowControlError>()
    private var registrar: HotkeyRegistrar?
    private var keyboardLayouts: [KeyboardLayout]?
    private var shortcutError: WindowControlError?
    private var eventTapError: WindowControlError?
    private var trackpadError: WindowControlError?
    private var tap: EventTapRouter?
    private var dragConfirmation = DragConfirmation()
    private var isOnConsole = true
    private var ready: Deferred<Void, WindowControlError>?
    private var multitouch: MultitouchRecognizer?
    private var focusObservation: (pid: pid_t, process: ProcessInstance?, task: Task<Void, Never>)?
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
        layoutPersistence: LayoutPersistence? = nil, looks: OverlayLooks = .standard, effects: (@Sendable (DesktopEffect) async -> Void)? = nil, clock: any Clock<Duration> = ContinuousClock(),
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
        self.clock = AnyClock(clock)
        self.logger = logger
        self.feedback = feedback
        hud = HUDPresenter(clock: clock, settings: initial.settings.overlays, looks: looks, send: feedback.yield)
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

    private func withDesktop<Value>(_ operation: () async throws(WindowControlError) -> Value) async throws(WindowControlError) -> Value {
        try await lock.withLock { () async throws(WindowControlError) in
            switch stop.isResolved {
            case false: try await operation()
            case true: throw .windowServer(.notOpen)
            }
        }
    }

    public func run() async throws(WindowControlError) {
        switch (stop.isResolved, ready) {
        case (true, _): throw .windowServer(.notOpen)
        case (false, .some): throw .alreadyRunning
        case (false, nil): ready = Deferred()
        }
        let failure = await WindowControlError.failure { () async throws(WindowControlError) in
            try await Task.race(observeDesktop, against: { [stop] in await stop.outcome().map { _ in .success(()) } })
        }
        try await finish(after: failure)
    }

    public func close() async throws(WindowControlError) {
        switch (stop.resolve(), ready) {
        case (true, nil): try await finish()
        default: try await withTaskCancellationShield { () async throws(WindowControlError) in try await completion.value() }
        }
    }

    private func finish(after failure: WindowControlError? = nil) async throws(WindowControlError) {
        let ending: WindowControlError? =
            switch (stop.resolve(), failure) {
            case (false, .cancelled), (false, .windowServer(.cancelled)), (false, .windowServer(.notOpen)): nil
            default: failure
            }
        ready?.resolve(with: .failure(ending ?? .windowServer(.notOpen)))
        let restoration = await withTaskCancellationShield { await WindowControlError.failure(of: restoreDesktop) }
        let outcome = WindowControlError([ending, restoration]).map(Result<Void, WindowControlError>.failure) ?? .success(())
        changes.finish()
        placements.finish()
        feedback.finish()
        completion.resolve(with: outcome)
        try outcome.get()
    }

    private func observeDesktop() async throws(WindowControlError) {
        try WindowControlError.checkCancellation()
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Window shortcuts and gestures")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        unsafe AppDependencyManager.shared.add { [weak self] () async throws(any Error) -> WindowController in
            switch self {
            case let controller? where !controller.stop.isResolved:
                try await controller.ready?.value()
                return controller
            default: throw WindowControlError.windowServer(.notOpen)
            }
        }
        let inputs = Broadcast<InputEvent>()
        let hotkeys = await HotkeyRegistrar(broadcast: inputs, journal: stateDirectory.map(Self.systemOverrides), recovery: recovery)
        registrar = hotkeys
        let session = try await withDesktop { () async throws(WindowControlError) in try await liveSession() }
        try WindowControlError.checkCancellation()
        await Permission.request([.accessibility]).forEach { missing in logger.warning("\(missing)") }
        try WindowControlError.checkCancellation()
        let host = merge(await WindowServerSession.workspaceEvents(excluding: ownPID), KeyboardLayout.layoutChanges.map(DesktopEvent.keyboardLayoutChanged))
        let topology = Result { () throws(DesktopError) in try DisplayTopology.changes(on: session.connection) }
        let router = EventTapRouter(
            broadcast: inputs, policy: state.settings.input.eventTap, context: TapContext(missionControlActive: state.isMissionControlActive, desktop: .init(state)),
            acceptsHeldKeys: { GlobalHotKey.acceptsInput && hotkeys.acceptsInput })
        let moves = router.pointerMoves.stream(bufferingPolicy: .bufferingNewest(1))
        let capacity = state.settings.input.eventBufferCapacity
        let missed: @Sendable (Int) -> Void = { [logger] count in logger.warning("Missed \(count) desktop events. Cancelling the interrupted interaction.") }
        let controls = inputs.desktopEvents(capacity, onDrop: missed, mapping: DesktopEvent.input)
        let panels = feedback.desktopEvents(capacity, onDrop: missed, mapping: \.self)
        let local = merge(merge(controls, moves.map(DesktopEvent.input)), panels, host)
        tap = router
        multitouch = MultitouchRecognizer(connection: session.connection, policy: state.settings.input.multitouch, broadcast: inputs) { [latest] kind in latest.withLock { $0.claims(kind) } }
        let socket = state.settings.socket
        let notifications = try WindowControlError.catching { try session.connection.notifications(for: Set(WindowServerNotification.allCases)) }
        let (retries, retry) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        windowWatch = (notifications, [], retry)
        switch managedWindowIDs {
        case let ids where !ids.isEmpty:
            watch(ids)
            retry.yield()
        default: ()
        }
        defer {
            windowWatch = nil
            retry.finish()
            notifications.cancel()
        }
        let outcome = await withTaskGroup(of: WindowControlError?.self) { group in
            group.addTask {
                await retries.forEach { _ in await self.retryWindowWatch(in: session) }
                return nil
            }
            group.addTask {
                await WindowControlError.failure { () async throws(WindowControlError) in
                    let displays = try topology.mapError(WindowControlError.desktop).get().map(DesktopEvent.init)
                    try await self.installInputs(hotkeys)
                    let native = notifications.map { change -> DesktopEvent in
                        switch change {
                        case .activeSpaceChanged: return DesktopEvent(await DisplayTopology.current(on: session.connection))
                        case .window(let id, .moved): await self.hud.followBorder(of: id)
                        default: ()
                        }
                        session.wallpaper.invalidate(for: change, on: session.connection)
                        return .windowServer(change)
                    }
                    let events = merge(native, displays, local).coalesced(by: \.coalescingKey, limit: capacity).cancelOnGracefulShutdown()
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
        switch outcome {
        case let failure?: throw failure
        case nil: ()
        }
    }

    private func restoreDesktop() async throws(WindowControlError) {
        try await lock.withLock { () async throws(WindowControlError) in
            let pending = Array(exchange(&timers, with: [:]).values) + [focusObservation.take()?.task].compactMap(\.self)
            pending.forEach { task in task.cancel() }
            tap.take()?.stop()
            multitouch.take()?.stop()
            await pending.async.forEach { task in await task.value }
            let shortcuts = await registrar.take()?.restore()
            state.bindings = BindingStore()
            registrations = [:]
            let desktop = await WindowControlError.failure { () async throws(WindowControlError) in _ = try await apply(.shutdown) }
            await hud.shutdown()
            shown = DesktopOverlays()
            let parked = await WindowControlError.failure { () async throws(WindowControlError) in
                let live = session.take()
                _ = try await WindowControlError.catching { try await live?.close() }
            }
            state.forgetParking(state.parkedWindows)
            switch WindowControlError([desktop, parked, shortcuts]) {
            case let failure?: throw failure
            case nil: ()
            }
        }
    }

    private static func systemOverrides(in directory: FilePath) -> FilePath { directory.appending("system-overrides.json") }

    @MainActor public static func restoreSystemKeys(directory: URL = defaultDirectory) throws(WindowControlError) {
        let hotkeys = HotkeyRegistrar(broadcast: Broadcast(), journal: systemOverrides(in: directory.filePath))
        switch hotkeys.restore() {
        case let failure?: throw failure
        case nil: ()
        }
    }

    @discardableResult public func reloadWorkspaceLayouts() async throws(WindowControlError) -> [WorkspaceLayoutSnapshot] {
        try await withDesktop { () async throws(WindowControlError) in
            state.workspaceLayouts = try await layoutPersistence?.loadAll().keyed(by: \.id) ?? state.workspaceLayouts
            return snapshot.workspaceLayouts
        }
    }

    private func liveSession() async throws(WindowControlError) -> WindowServerSession {
        switch session {
        case let open?: return open
        case nil:
            try loadSettings()
            state.workspaceLayouts = try await layoutPersistence?.loadAll().keyed(by: \.id) ?? state.workspaceLayouts
            try WindowControlError.checkCancellation()
            let live = try await WindowControlError.catching { try await WindowServerSession(stateDirectory: stateDirectory, hud: hud, overlays: state.settings.overlays, clock: clock) }
            session = live
            return live
        }
    }

    // --- [SETTINGS]

    public func update(_ edit: @Sendable (inout WindowSettings) -> Void) async throws(WindowControlError) {
        try await withDesktop { () async throws(WindowControlError) in
            try loadSettings()
            var next = state.settings
            edit(&next)
            let previous = state.settings
            let keyboardChanged = previous.bindings != next.bindings || previous.input.hyperKey != next.input.hyperKey || previous.input.reservedShortcutCacheTTL != next.input.reservedShortcutCacheTTL
            let shortcutUpdate: (registrar: HotkeyRegistrar?, tap: EventTapRouter?) =
                switch keyboardChanged {
                case true: (registrar, tap)
                case false: (nil, nil)
                }
            try settingsFile?.save(next)
            let bindings: BindingStore<SystemShortcut>
            do throws(WindowControlError) {
                bindings =
                    switch shortcutUpdate.registrar {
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
                        switch shortcutUpdate.registrar {
                        case let hotkeys?: state.bindings = try await configureHotKeys(hotkeys, settings: previous)
                        case nil: ()
                        }
                    }
                    return [saved, shortcuts]
                }
                throw error.adding(rollback)
            }
            shortcutUpdate.tap?.cancelSwitcher()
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
            case .some where previous.socket != next.socket || previous.input.eventBufferCapacity != next.input.eventBufferCapacity:
                logger.notice("Socket and event buffer settings take effect at the next controller start")
            case .some, nil: ()
            }
            let readmission: [WindowControlError] =
                switch rescanning {
                case let session?: await apply(observations: windowObservations(in: session))
                case nil: []
                }
            switch session {
            case let live? where rescanning != nil || next.input.eventTap.drag != previous.input.eventTap.drag: refreshDragTargets(in: live)
            default: ()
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
        let records: IdentifiedArrayOf<WindowRecord>
        switch Result(catching: { () throws(WindowServerError) in try session.connection.windows(.ids(tracked.map(\.rawValue))) }) {
        case .success(let confirmed): records = confirmed
        case .failure(let refusal): return [WindowControlError.windowServer(refusal)]
        }
        let excluded = records.filter { record in
            let id = WindowSnapshot.ID(rawValue: record.id)
            let name = filter.excludedProcessNames.isEmpty ? nil : session.connection.processDisplayName(of: record.ownerPID)
            return state.windows[id]?.matches(record) != true || !filter.matches(record, processName: name)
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
        case let window? where window.matches(record) && window.process?.hasExited != true:
            switch state.interactionMode {
            case .dragging(let drag) where drag.windowID == id: _ = try await apply(.interactionCancelled)
            default: ()
            }
            switch id {
            case _ where state.managed[id]?.isParked == true:
                try await perform(.unparkWindow(windowID: id, targetSpaceID: window.spaceID), in: state)
                state.managed[id]?.isParked = false
            default: ()
            }
            var next = state
            let frame = state.stash[id: id]?.restoredFrame ?? state.managed[id]?.releaseFrame
            let restoration = frame.flatMap { next.move(id, to: $0, animates: false, reasserting: record.bounds != $0) }
            _ = try await write([restoration].compactMap(\.self), motion: .instant, policy: FrameWritePolicy(), from: state, into: &next)
        default: ()
        }
        _ = try await apply(.windowServer(.window(record.id, .destroyed)))
    }

    // --- [INPUT]

    public func setShortcutsSuspended(_ suspended: Bool) async {
        await observe {
            await registrar?.setSuspended(suspended)
            registrations = await registrar?.registrationAvailability ?? [:]
            switch (suspended, tap) {
            case (true, let tap?): tap.cancelSwitcher()
            default: ()
            }
        }
    }

    private func installInputs(_ hotkeys: HotkeyRegistrar) async throws(WindowControlError) {
        try await withDesktop { () async throws(WindowControlError) in
            do throws(WindowControlError) { state.bindings = try await configureHotKeys(hotkeys, settings: state.settings) } catch { logger.warning("Desktop shortcuts unavailable", error: error) }
            await Permission.request([.listenEvent]).forEach { missing in logger.warning("\(missing)") }
            configureEventTap(state.settings.input.eventTap)
            refreshDevices(policy: state.settings.input.multitouch)
        }
    }

    private func configureHotKeys(_ hotkeys: HotkeyRegistrar, settings: WindowSettings) async throws(WindowControlError) -> BindingStore<SystemShortcut> {
        do throws(WindowControlError) {
            var input = settings.input
            input.hyperKey = consoleHyperKey(input.hyperKey)
            let shortcuts = try await hotkeys.configure(bindings: settings.bindings, input: input, eventTap: tap, layouts: keyboardLayouts)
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

    private func consoleHyperKey(_ policy: HyperKeyPolicy?) -> HyperKeyPolicy? {
        switch (isOnConsole, policy) {
        case (true, let policy?): policy
        default: nil
        }
    }

    private func remapHyperKey(with hotkeys: HotkeyRegistrar) async {
        do throws(WindowControlError) { try await withDesktop { () async throws(WindowControlError) in try await hotkeys.remap(consoleHyperKey(state.settings.input.hyperKey)) } } catch {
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
        let input = state.settings.input
        let selection: WindowSelection =
            switch (tap, input.eventTap.drag) {
            case (.some, .some): .onscreen
            default: .ids([])
            }
        switch Result(catching: { () throws(WindowServerError) in try session.connection.windows(selection, excludingDesktopElements: true, matching: input.windows, reading: [.spaces]) }) {
        case .success(let listed):
            let records = listed.filter(state.acceptsDragTarget).elements
            tap?.update { context in context.windows = records }
        case .failure(let error): logger.debug("Drag targets stay as they were: \(error)")
        }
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
        do throws(WindowControlError) { try await withDesktop { () async throws(WindowControlError) in await work() } } catch .cancelled {} catch { logger.error("\(error)") }
    }

    private var managedWindowIDs: Set<CGWindowID> { Set(state.windows.keys.lazy.map(\.rawValue)) }

    @discardableResult private func watch(_ windows: Set<CGWindowID>) -> Bool {
        switch windowWatch {
        case let active? where windows != active.subscribed:
            do throws(WindowServerError) {
                try active.events.watch(windows)
                windowWatch?.subscribed = windows
                return true
            } catch {
                windowWatch?.subscribed = nil
                logger.error("Could not subscribe to window changes", error: error)
                active.retry.yield()
                return false
            }
        default: return true
        }
    }

    private func retryWindowWatch(in session: WindowServerSession) async {
        let interval = state.settings.input.windowNotificationRetryInterval
        switch await Result(catching: { try await clock.sleep(for: interval) }) {
        case .success:
            await observe {
                await apply(observations: windowObservations(in: session))
                refreshDragTargets(in: session)
            }
        case .failure: ()
        }
    }

    private func watched(
        _ ids: [CGWindowID]? = nil, in session: WindowServerSession, reading fields: WindowRecord.Fields = .standard, pending: WorkspacePlacementPlan? = nil
    ) async -> IdentifiedArrayOf<WindowRecord>? {
        let subscribed = windowWatch?.subscribed
        do throws(WindowServerError) {
            let candidates =
                switch ids {
                case let ids?: try session.connection.windows(.ids(ids), reading: fields)
                case nil: try session.observationRecords(in: state, pending: pending)
                }
            switch (ids, pending) {
            case (nil, nil):
                let missing = managedWindowIDs.subtracting(candidates.ids)
                let listed = try session.connection.windows(.ids(missing.sorted()), reading: [])
                let gone = missing.filter { id in listed[id: id].flatMap { record in state.previousWindow(for: record) } == nil }
                switch gone {
                case []: ()
                default:
                    gone.forEach(session.connection.frameWriter.invalidate(windowID:))
                    await apply(observations: gone.sorted().map { id in .windowServer(.window(id, .destroyed)) })
                }
            case (let requested?, _) where requested.contains(where: { candidates[id: $0] == nil }): windowWatch?.retry.yield()
            default: ()
            }
            switch windowWatch {
            case let active? where subscribed?.isSuperset(of: candidates.ids) != true || active.subscribed?.isSuperset(of: candidates.ids) != true:
                let current = try watch(managedWindowIDs.union(candidates.ids)) ? session.connection.windows(.ids(Array(candidates.ids)), reading: fields) : nil
                let records: IdentifiedArrayOf<WindowRecord>? = current?.filter { live in candidates[id: live.id]?.sameOwner(as: live) == true }
                switch records {
                case let records? where records.count != candidates.count: active.retry.yield()
                default: ()
                }
                return records
            default: return candidates
            }
        } catch {
            windowWatch?.retry.yield()
            return nil
        }
    }

    private func windowObservations(in session: WindowServerSession, pending: WorkspacePlacementPlan? = nil) async -> [DesktopEvent] {
        switch await watched(in: session, pending: pending) {
        case let current?: await session.observations(current, in: state, pending: pending)
        case nil: []
        }
    }

    private func windowObservations(_ ids: [CGWindowID], in session: WindowServerSession, reading: WindowRecord.Fields = .all) async -> [DesktopEvent] {
        switch await watched(ids, in: session, reading: reading) {
        case let current?: await session.windowObservations(current, in: state)
        case nil: []
        }
    }

    private func reconcile(_ event: DesktopEvent, in session: WindowServerSession) async {
        switch event {
        case .displaysChanged(_, _, _, _, let current):
            session.wallpaper.invalidate()
            switch current {
            case let owner? where owner != dock:
                do throws(WindowServerError) {
                    let released = try await session.parkRegistry.reconcileSpaces()
                    state.forgetParking(released.map { entry in WindowSnapshot.ID(rawValue: entry.id) })
                    dock = owner
                } catch { logger.error("Could not reconcile parked windows after the Dock changed", error: error) }
            default: ()
            }
            let front = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier }
            let observations: [DesktopEvent] =
                switch front {
                case ownPID?, state.frontmostPID: [event]
                default: [.frontmostChanged(front), event]
                }
            await apply(observations: observations)
            await apply(observations: windowObservations(in: session))
            refreshDragTargets(in: session)
            ready?.resolve()
        case .keyboardLayoutChanged(let layouts):
            keyboardLayouts = layouts
            let shortcuts = SystemWindowCommand.switcherShortcuts(on: layouts)
            tap?.update { context in context.switcherShortcuts = shortcuts }
            await apply(observations: [event])
        case .frontmostChanged(let pid): await observeFrontmost(pid, in: session)
        case .input(.hotKeyAvailabilityChanged): registrations = await registrar?.registrationAvailability ?? [:]
        case .input(.eventTapCutOff(let until)):
            let error = WindowControlError.eventTapCutOff(until: until)
            eventTapError = error
            logger.error("\(error)")
        case .input(.eventTapRestored): eventTapError = nil
        case .interactionCancelled:
            dragConfirmation = DragConfirmation()
            await apply(observations: [event])
        case .input(.dragHover(let hover)) where !hover.grip.isModifierDrag:
            let interval = state.settings.input.eventTap.drag?.confirmationInterval ?? .zero
            let confirmed = dragConfirmation.admit(hover, at: .now, askingEvery: interval) { try? session.connection.window(id: hover.grip.window.id, reading: []) }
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
            await apply(observations: [event])
            let remaining = state.windows.values.filter { window in window.pid == pid }.map(\.id.rawValue).sorted()
            let replacement = Result { () throws(WindowServerError) in try session.connection.window(id: id, reading: []) }
            switch replacement {
            case .success(.some):
                await apply(observations: windowObservations(remaining + [id], in: session, reading: .standard))
                refreshDragTargets(in: session)
            case .failure: windowWatch?.retry.yield()
            case .success(nil) where !remaining.isEmpty: await apply(observations: windowObservations(remaining, in: session, reading: .standard))
            case .success(nil): ()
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
            await apply(observations: [.windowsReordered(ServerConnection.stackedWindowIDs.map(WindowSnapshot.ID.init(rawValue:)))])
            refreshDragTargets(in: session)
        case .windowServer(.window(let id, .moved)), .windowServer(.window(let id, .resized)):
            switch await watched([id], in: session, reading: [.spaces])?[id: id] {
            case let record? where state.previousWindow(for: record) == nil || state.windows[.init(rawValue: id)]?.process?.hasExited == true:
                await apply(observations: windowObservations([id], in: session) + [event])
                refreshDragTargets(in: session)
            case let record?:
                let snapshot = session.snapshot(of: record, in: state)
                let target = snapshot != nil && state.acceptsDragTarget(record) ? record : nil
                tap?.update { context in context.replace(id, with: target) }
                await apply(observations: [snapshot.map(DesktopEvent.windowObserved) ?? event])
            case nil: tap?.update { context in context.replace(id, with: nil) }
            }
        case .windowServer(.window(let id, .addedToSpace)), .windowServer(.window(let id, .removedFromSpace)):
            let observed = await windowObservations([id], in: session)
            let observations: [DesktopEvent] =
                switch (observed, state.windows[.init(rawValue: id)]) {
                case ([], let window?): [.windowObserved(window.with { $0.nativeMembershipConfirmed = false }), event]
                default: observed + [event]
                }
            await apply(observations: observations)
            refreshDragTargets(in: session)
        case .windowServer(.window(let id, .shown)), .windowServer(.window(let id, .created)), .windowServer(.window(let id, .titleChanged)):
            await apply(observations: windowObservations([id], in: session) + [event])
            refreshDragTargets(in: session)
        default: await apply(observations: [event])
        }
    }

    private func observeFrontmost(_ pid: pid_t?, in session: WindowServerSession) async {
        let observing = pid != nil && focusObservation?.pid == pid && state.frontmostPID == pid && focusObservation?.process?.hasExited != true
        switch (observing, state.focusedWindowID) {
        case (true, .some): return
        case (true, nil): break
        case (false, _):
            let prior = focusObservation.take()?.task
            prior?.cancel()
            await prior?.value
            await apply(observations: [.frontmostChanged(pid)])
            focusObservation = pid.map { pid in
                (
                    pid, try? ProcessInstance(of: pid),
                    Task { [weak self, logger] in
                        do throws(WindowServerError) {
                            let changes = try await session.connection.focusedWindowChanges(of: pid)
                            await changes.forEach { result in await self?.observeFocus(result, of: pid, in: session) }
                        } catch where Task.isCancelled {} catch { logger.debug("\(error)") }
                        await self?.finishFocusObservation(of: pid)
                    }
                )
            }
        }
        await apply(observations: windowObservations(in: session))
        refreshDragTargets(in: session)
    }

    private func finishFocusObservation(of pid: pid_t) {
        switch focusObservation?.pid {
        case let current? where current == pid && !Task.isCancelled: focusObservation = nil
        default: ()
        }
    }

    private func observeFocus(_ change: Result<CGWindowID?, WindowServerError>, of pid: pid_t, in session: WindowServerSession) async {
        await observe {
            let focused: CGWindowID?
            switch change {
            case _ where state.frontmostPID != pid || focusObservation?.process?.hasExited == true || Task.isCancelled, .failure(.cancelled): return
            case .success(let id): focused = id
            case .failure: focused = await session.readFocus(of: pid)
            }
            switch focused {
            case _ where Task.isCancelled || focusObservation?.process?.hasExited == true: return
            case nil: await apply(observations: [.focusObserved(nil)])
            case let number?:
                let id = WindowSnapshot.ID(rawValue: number)
                switch try? session.connection.window(id: number, reading: []) {
                case let live? where live.ownerPID == pid:
                    switch state.windows[id] {
                    case let previous? where previous.matches(live) && previous.process?.hasExited != true && state.pendingWorkspacePlacement?.expectsWindow(pid: pid) != true: ()
                    default:
                        await apply(observations: windowObservations([number], in: session))
                        refreshDragTargets(in: session)
                    }
                    let refreshed = state.windows[id]
                    let matches = refreshed?.matches(live) == true && refreshed?.process?.hasExited != true
                    await apply(observations: [.focusObserved(matches ? id : nil)])
                default: windowWatch?.retry.yield()
                }
            }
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
        try await ready?.value()
        return try await withDesktop { () async throws(WindowControlError) in
            switch (ready, effects) {
            case (nil, nil):
                let session = try await liveSession()
                await reconcile(DesktopEvent(await DisplayTopology.current(on: session.connection)), in: session)
                try WindowControlError.checkCancellation()
            default: ()
            }
            let shiftHeld = modifiers.contains(.shift)
            let window: WindowSnapshot? =
                switch target {
                case .instance:
                    switch state.resolveWindow(for: target) {
                    case let match? where match.process?.hasExited != true: match
                    default: throw WindowControlError.windowNotFound
                    }
                default: command.requiresTargetWindow(shiftHeld: shiftHeld) ? state.resolveWindow(for: target) : nil
                }
            try validate(command, window: window, shiftHeld: shiftHeld)
            let resolved = window.map { window in WindowTarget.window(id: window.id) } ?? target
            let priorRevision = state.workspacePlacementRevision
            let result = try await apply(.execute(command: command, target: resolved, shiftHeld: shiftHeld))
            let submitted = result.effects.compactMap { $0[case: \.performSystemCommand] }.map { ($0.windowID, $0.command) }
            let placement = priorRevision == state.workspacePlacementRevision ? nil : state.pendingWorkspacePlacement?.progress
            return CommandExecutionSummary(
                command: command, target: target, modifiers: modifiers, resolvedWindow: window, submitted: Dictionary(submitted, uniquingKeysWith: { _, last in last }), placement: placement,
                frames: result.frames, spaceSwitch: result.spaceSwitch, focusedWindowID: state.focusedWindowID)
        }
    }

    public func applyWorkspaceLayout(_ id: WorkspaceLayoutSnapshot.ID, onProgress: @Sendable (WorkspacePlacementProgress) -> Void = { _ in }) async throws(WindowControlError) {
        let updates = placements.stream()
        let revision =
            switch try await execute(.workspace(.apply(id: id))).placement {
            case let started?: started.revision
            case nil: throw WindowControlError.layoutNotFound(id.rawValue.uuidString)
            }
        @Sendable func report(_ placement: WorkspacePlacementProgress) -> Bool {
            onProgress(placement)
            return placement.pending == 0
        }
        _ = await updates.first { @Sendable placement in placement.revision == revision && report(placement) }
        try WindowControlError.checkCancellation()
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
        do throws(WindowControlError) { return try await withDesktop { () async throws(WindowControlError) in try await apply(event).effects } } catch .cancelled { return [] } catch {
            logger.error("\(error)")
            return []
        }
    }

    @discardableResult private func apply(observations: [DesktopEvent]) async -> [WindowControlError] {
        observationDepth += 1
        defer {
            observationDepth -= 1
            _ = observationDepth == 0 && watch(managedWindowIDs)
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
        case (.windowServer(.window(let id, .destroyed)), _, _):
            tap?.update { context in context.replace(id, with: nil) }
            event = received
        case (.workspacePlacementExpired(let revision), let session?, let placement?) where placement.revision == revision && placement.hasPending:
            await apply(observations: windowObservations(in: session, pending: placement))
            event = received
        case (.windowObserved(let window), _, let placement?) where window.process == nil && placement.expectsWindow(pid: window.pid):
            event = .windowObserved(window.with { current in current.process = try? ProcessInstance(of: window.pid) })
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
        switch next.interactionMode {
        case .zoneEditing(var edit) where edit.layout == nil:
            edit.layout = ZoneLayout(name: String(localized: "Custom Grid", bundle: .module), kind: .columns(count: 2), spacing: next.policy.padding.windowGap)
            next.interactionMode = .zoneEditing(edit)
        default: ()
        }
        let planned = reduced + workspaces.flatMap { key in next.reconcile(key) }
        var failures: [WindowControlError] = []
        var frames: [WindowFrameChange] = []
        var spaceSwitch: NativeSpaceSwitch?
        var actions: [DesktopEffect] = []
        var arrivals: [(target: WindowSnapshot, observed: WindowRecord?)] = []
        await planned.async.forEach { effect in
            switch effect {
            case .switchNativeSpace(let target) where effects == nil:
                do throws(WindowControlError) {
                    let connection = try await liveSession().connection
                    let display = next.pendingActivation?.destination.surface.displayUUID ?? next.activeDisplay?.uuid
                    let switched = try await WindowControlError.catching {
                        try await connection.switchSpace(to: target, settlingWithin: next.policy.spaceSwitchTimeout, on: display, clock: self.clock)
                    }
                    spaceSwitch = switched
                    actions += next.settle(switched, layout: await connection.spaceLayout)
                } catch {
                    failures.append(error)
                    next.pendingActivation = nil
                }
            case .moveWindowToSpace(let window, let destination) where effects == nil:
                do throws(WindowControlError) {
                    let session = try await liveSession()
                    let move = await Result { () async throws(WindowServerError) in try await session.move(window, to: destination.surface.spaceID, settlingWithin: next.policy.spaceSwitchTimeout) }
                    actions += next.moveWorkspaceWindow(window, to: destination, after: move)
                    switch move {
                    case .success(let record): arrivals.append((next.windows[window.id] ?? window, record))
                    case .failure(.windowServer(let status)) where status.code == .notImplemented: ()
                    case .failure(.cancelled): failures.append(.cancelled)
                    case .failure(let error):
                        arrivals.append((window, nil))
                        failures.append(.windowServer(error))
                    }
                } catch { failures.append(error) }
            default: actions.append(effect)
            }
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
        do throws(WindowControlError) { try await prepare(required, in: &next, saving: settingsToSave) } catch {
            let disagreements = arrivals.compactMap { target, record -> WindowControlError? in
                let refusal = state.confirmTransfer(of: target, observed: record)
                return record.flatMap { _ in refusal.map(WindowControlError.windowServer) }
            }
            switch spaceSwitch {
            case .some: state.activeSpaceByDisplay = next.activeSpaceByDisplay
            case nil: ()
            }
            throw error.adding(failures + disagreements)
        }
        let writing = Dictionary(remaining.enumerated().flatMap { index, effect in (effect[case: \.writeFrames] ?? []).map { ($0.windowID, index) } }, uniquingKeysWith: max)
        var source = state
        let observed: [WindowSnapshot] =
            switch event {
            case .windowObserved(let window): [window]
            case .windowsObserved(let windows): windows
            default: []
            }
        let writtenSources = observed.compactMap { window -> WindowSnapshot? in
            switch next.windows[window.id] {
            case let current? where writing[window.id.rawValue] != nil && current.matches(window): window.with { $0.creationRank = current.creationRank }
            default: nil
            }
        }
        writtenSources.forEach { window in
            let id = window.id
            switch source.windows.updateValue(window, forKey: id)?.creationRank {
            case window.creationRank?: ()
            default:
                source.managed[id] = nil
                source.stash[id: id] = nil
            }
        }
        failures += arrivals.compactMap { target, record -> WindowControlError? in
            switch record {
            case let observed? where writing[observed.id] == nil: next.confirmTransfer(of: target, observed: observed).map(WindowControlError.windowServer)
            default: nil
            }
        }
        let unshown = await WindowControlError.failure { () async throws(WindowControlError) in try await show(next.interactionOverlays(retaining: shown), in: next) }
        failures += [unshown].compactMap(\.self)
        var focusAccepted = false
        var unconfirmedFocus: [CGWindowID] = []
        var restored: OrderedSet<LogicalWorkspaceKey> = []
        var departures: [DesktopEvent] = []
        await remaining.enumerated().async.forEach { index, effect in
            do throws(WindowControlError) {
                switch effect {
                case .writeFrames(let batch):
                    let requests = OrderedDictionary(batch.filter { writing[$0.windowID] == index }.map { ($0.windowID, $0) }) { _, last in last }.values.elements
                    let writes = try await write(requests, motion: motion, policy: policy, from: source, into: &next) { id in departures.append(.windowServer(.window(id, .destroyed))) }
                    switch event {
                    case .execute:
                        frames += requests.compactMap { request in
                            let id = WindowSnapshot.ID(rawValue: request.windowID)
                            return switch (source.windows[id], writes[request.windowID], next.windows[id]) {
                            case (let window?, .applied, let settled?) where settled.matches(window):
                                WindowFrameChange(windowID: request.windowID, previous: window.frame, requested: request.targetFrame, achieved: settled.frame)
                            default: nil
                            }
                        }
                    default: ()
                    }
                case .reconcileHotKeys:
                    switch registrar {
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
                    let owner = try await WindowControlError.catching { try await target.launch(fallbackBundleID: bundleID) }
                    next.acceptWorkspaceLaunch(target, bundleID: bundleID, owner: owner)
                case .focusWindow(let id, let pid, _, _):
                    focusAccepted = false
                    switch next.windows[id] {
                    case let window? where window.pid == pid && next.managed[id]?.isParked != true && window.nativeMembershipConfirmed:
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
        defer { schedule(state.timers) }
        switch departures {
        case []:
            _ = observationDepth == 0 && previous.windows.keys != next.windows.keys && watch(managedWindowIDs)
            let unsettled = await WindowControlError.failure { () async throws(WindowControlError) in try await show(next.overlays, in: next) }
            failures += [unsettled].compactMap(\.self)
        default: failures += await withTaskCancellationShield { await apply(observations: departures) }
        }
        switch session {
        case let session? where !unconfirmedFocus.isEmpty:
            let front = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier }
            let focused: CGWindowID? =
                switch front {
                case let pid? where pid != ownPID: await session.readFocus(of: pid)
                default: nil
                }
            let affected = OrderedSet(unconfirmedFocus + [focused].compactMap(\.self))
            let observed = await windowObservations(Array(affected), in: session, reading: .standard)
            await apply(observations: [.frontmostChanged(front)] + observed)
            do throws(WindowControlError) { _ = try await apply(.focusObserved(focused.map(WindowSnapshot.ID.init(rawValue:))), reconciling: restored) } catch { logger.error("\(error)") }
        default: ()
        }
        switch next.workspacePlacementFeedback(since: previous) {
        case let effect?: do throws(WindowControlError) { try await perform(effect, in: next) } catch { logger.warning("\(error)") }
        case nil: ()
        }
        switch (event, previous.interactionMode[case: \.switcher], failures.first, session) {
        case (.input(.switcher(let act)), let switcher?, let failure?, let live?) where act.choosesCandidate:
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
                do throws(WindowControlError) { try await perform(effect, in: next) } catch {
                    switch (effect, error) {
                    case (.unparkWindow(let id, _), .windowServer(.absent)):
                        state.forgetParking([id])
                        undo.removeAll { $0.window == id }
                    case (.parkWindow(let id, _, _), _), (.unparkWindow(let id, _), _):
                        state.windows[id]?.nativeMembershipConfirmed = false
                        undo.removeAll { $0.window == id }
                    default: ()
                    }
                    throw error
                }
                let inverse: (window: WindowSnapshot.ID?, effect: DesktopEffect)?
                switch effect {
                case .parkWindow(let id, _, _) where next.managed[id]?.isParked != true:
                    next.managed[id, default: ManagedWindow()].isParked = true
                    inverse = (id, .unparkWindow(windowID: id, targetSpaceID: state.windows[id]?.spaceID))
                case .unparkWindow(let id, _) where next.managed[id]?.isParked == true:
                    next.managed[id]?.isParked = false
                    inverse = (state.windows[id] ?? next.windows[id]).map { (id, state.parking($0)) }
                case .persistWorkspaceLayout(let layout): inverse = (nil, state.workspaceLayouts[layout.id].map(DesktopEffect.persistWorkspaceLayout) ?? .deleteWorkspaceLayout(id: layout.id))
                case .deleteWorkspaceLayout(let id): inverse = state.workspaceLayouts[id].map { (nil, .persistWorkspaceLayout($0)) }
                default: inverse = nil
                }
                undo += inverse.map { [$0] } ?? []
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
                            session.flatMap { session in (try? session.connection.window(id: window.rawValue)).flatMap { session.snapshot(of: $0, in: state) } }.map { observed in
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
        case (_, nil): try await liveSession().perform(effect, in: desktop)
        }
    }

    // --- [TIMERS]

    private func schedule(_ wanted: Set<DesktopTimer>) {
        timers.keys.filter { !wanted.contains($0) }.forEach { timer in timers.removeValue(forKey: timer)?.cancel() }
        wanted.subtracting(timers.keys).forEach { timer in timers[timer] = start(timer) }
    }

    private func start(_ timer: DesktopTimer) -> Task<Void, Never>? {
        switch timer {
        case _ where stop.isResolved: nil
        case .stashReveal(let id): fire(.stashRevealDue(windowID: id), after: state.policy.stash.hoverRevealDebounce)
        case .hoverFocus(let id):
            state.windows[id].map { window in
                Task { [weak self, clock, policy = state.policy.hoverFocus] in await clock.ticks(every: policy?.delay ?? .zero, limit: 1) { await self?.arriveHover(at: window) } }
            }
        case .placementExpiry(let revision): fire(.workspacePlacementExpired(revision: revision), after: state.policy.windowReadinessTimeout)
        case .stripMotion(let key, _) where effects == nil: state.layoutWorkspaces[key]?.stripMotion.map { motion in animate(motion, of: key, on: state.display(uuid: key.surface.displayUUID)?.id) }
        case .stripMotion: nil
        }
    }

    private func fire(_ event: DesktopEvent, after delay: Duration) -> Task<Void, Never> { Task { [weak self, clock] in await clock.ticks(every: delay, limit: 1) { await self?.dispatch(event) } } }

    private func arriveHover(at target: WindowSnapshot) async {
        let front = state.frontmostPID
        let candidate = await session?.connection.hoverCandidate(target, from: front)
        await observe {
            switch state.windows[target.id] {
            case let live? where !Task.isCancelled && live.creationRank == target.creationRank:
                let settled = state.hover.window == target.id && state.hover.spaces == state.activeSpaceByDisplay && state.frontmostPID == front
                let visible = settled && state.managed[target.id]?.isParked != true && state.isProjectedVisible(live) && live.process?.hasExited != true
                let reached = visible && (effects != nil || candidate.flatMap { record in session?.connection.pointerWindow(live).map { hit in record.sameOwner(as: hit.record) } } == true)
                await apply(observations: [.hoverFocusDue(windowID: target.id, isReachable: reached)])
            default: return
            }
        }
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
                await ticks.forEach { elapsed in await self?.dispatch(.stripMotionTick(workspace: key, motion: motion, elapsed: elapsed)) }
            default: await self?.dispatch(.stripMotionTick(workspace: key, motion: motion, elapsed: motion.duration))
            }
        }
    }

    private func write(
        _ requests: [FrameWriteRequest], motion: WindowMotion, policy: FrameWritePolicy, from previous: DesktopState, into next: inout DesktopState, onDeparture: (CGWindowID) -> Void = { _ in }
    ) async throws(WindowControlError) -> [CGWindowID: FrameWriteOutcome] {
        let (parked, active) = requests.partitioned { next.managed[.init(rawValue: $0.windowID)]?.isParked != true }
        parked.forEach { request in next.settleWorkspacePlacement(next.pendingWorkspacePlacement?.write(matching: request), accepted: false) }
        let receipt: (report: FrameWriteReport, failures: [WindowServerError])
        switch (effects, active) {
        case (_, []): receipt = (FrameWriteReport(), [])
        case (let injected?, _):
            await injected(.writeFrames(active))
            let outcomes = Dictionary(active.map { ($0.windowID, FrameWriteOutcome.applied($0.targetFrame)) }, uniquingKeysWith: { _, last in last })
            receipt = (FrameWriteReport(outcomes: outcomes), [])
        case (nil, _):
            switch await Result(catching: liveSession) {
            case .success(let session): receipt = await session.write(active, in: next, motion: motion, policy: policy)
            case .failure(let error):
                active.forEach { request in _ = next.settle(request, with: nil, from: previous) }
                throw error
            }
        }
        let transfers = Set(
            (effects == nil ? active : []).compactMap { request -> CGWindowID? in
                let id = WindowSnapshot.ID(rawValue: request.windowID)
                let source = previous.managed[id]?.home?.surface ?? previous.windows[id].flatMap(previous.workspaceSurface(for:))
                return switch source {
                case let source? where next.stash[id: id] == nil && next.windows[id].flatMap(next.workspaceSurface(for:)) != source: request.windowID
                default: nil
                }
            })
        let records = transfers.isEmpty ? nil : (try? session?.connection.windows(.ids(Array(transfers)), reading: [.spaces]))
        let placements = active.compactMap { request -> WindowServerError? in
            let result = receipt.report.outcomes[request.windowID]
            let arrival: WindowRecord?? = transfers.contains(request.windowID) ? .some(records?[id: request.windowID]) : nil
            let refused = next.settle(request, with: result, from: previous, confirmingArrival: arrival)
            switch (result, refused) {
            case (_, .cancelled): return .cancelled
            case (.failure(.noSuchProcess), _), (_, .noSuchProcess): onDeparture(request.windowID)
            case (.failure(.absent), _), (_, .unansweredMayHaveRun): windowWatch?.retry.yield()
            default: ()
            }
            return switch result {
            case .applied: refused
            case .failure(let error): error
            case .superseded, nil: WindowServerError.cancelled
            }
        }
        let restorations = receipt.report.restorationFailures.sorted { lhs, rhs in lhs.key < rhs.key }.map(\.value)
        switch WindowServerError(placements + receipt.failures + restorations) {
        case nil: return receipt.report.outcomes
        case let failure?: throw WindowControlError.windowServer(failure)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Broadcast {
    func desktopEvents(_ capacity: Int, onDrop: @escaping @Sendable (Int) -> Void, mapping: @escaping @Sendable (Element) -> DesktopEvent) -> some AsyncSequence<DesktopEvent, Never> & Sendable {
        stream(bufferingNewest: capacity).flatMap { missed, element in
            switch missed {
            case 0: return [mapping(element)].async
            default:
                onDrop(missed)
                return [DesktopEvent.interactionCancelled, mapping(element)].async
            }
        }
    }
}

extension DesktopState {
    fileprivate func acceptsDragTarget(_ window: WindowRecord) -> Bool {
        let id = WindowSnapshot.ID(rawValue: window.id)
        return windows[id]?.matches(window) == true && managed[id]?.isParked != true && window.ownerPID != ownPID && window.acceptsPointerInput && !window.tags.contains(.fullscreen)
            && window.matches(visibleSpaces: activeSpaceByDisplay.values)
    }
}

extension Clock where Duration == Swift.Duration {
    fileprivate func ticks(every interval: Duration, limit: Int = .max, _ tick: () async -> Void) async {
        await AsyncTimerSequence(interval: interval, clock: self).prefix(limit).forEach { _ in await tick() }
    }
}
