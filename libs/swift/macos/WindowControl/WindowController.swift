public import AccessibilityControl
internal import Algorithms
public import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import Clocks
internal import Concurrency
internal import Containers
internal import Desktop
internal import Encoding
public import Foundation
internal import Host
internal import IdentifiedCollections
public import Keyboard
public import Logging
internal import MemberwiseInit
public import Privacy
public import ServiceLifecycle
internal import System
internal import Tagged
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public actor WindowController: Service {
    enum Shutdown: Sendable {
        case closed
        case ended
    }

    @MemberwiseInit(.public) public struct ServerPolicy: Equatable, Sendable {
        public var accessibility: AccessibilityClient.Policy = .init()
        public var controlRoles: Set<NSAccessibility.Role> = [.button, .radioButton, .checkBox, .popUpButton, .menuButton, .comboBox, .textArea, .textField, .slider, .link]
        public var windows: ServerConnection.WindowPolicy = .init()
        public var parking: ParkPolicy = .automatic()
        @Init(default: nil) public var menuBarMessagingTimeout: Duration?
        public var maximumStatusItemWidthFraction: Double = 0.5
    }

    nonisolated let ownPID = ProcessInfo.processInfo.processIdentifier

    var state: DesktopState {
        didSet {
            inputs.project(state)
            state.workspacePlacementUpdates(since: oldValue).forEach(placements.yield)
            publication.publish(state)
        }
    }

    let identity = UUID()
    let stateDirectory: FilePath?
    let recovery: (executable: FilePath, arguments: [String])?
    let settingsFile: WindowSettingsFile?
    let scheme: String?
    let layoutPersistence: LayoutPersistence?
    let requesting: Set<Permission>
    private let server: ServerPolicy
    let inputFilters: [InputFilter]
    let observeContacts: (@Sendable (ContactObservation) -> Void)?
    let effects: (@Sendable (DesktopEffect) async -> Void)?
    let supplied: Operations?
    let clock: AnyClock<Duration>
    let logger: Logging.Logger
    let hud: HUDPresenter
    let feedback: Broadcast<DesktopEvent>
    let placements = Broadcast<WorkspacePlacementProgress>()
    let stop = Deferred<Shutdown, Never>()
    let lock = AsyncLock()
    let timers = DesktopTimers()
    private let completion = Deferred<Void, WindowControlError>()
    var inputs = DesktopInputs()
    let observer = DesktopObserver()
    var publication = DesktopPublication()
    private var live: (session: WindowServerSession, operations: Operations)?
    var shown = DesktopOverlays()
    private(set) var ready: Deferred<Void, WindowControlError>?
    private var hasLoadedSettings = false

    public init(
        directory: URL = defaultDirectory, scheme: String? = nil, recovery: (executable: URL, arguments: [String])? = nil, defaults: WindowSettings = .default,
        requesting permissions: Set<Permission> = [.accessibility, .listenEvent, .screenCapture], appearance: OverlayAppearance = .standard, server: ServerPolicy = .init(),
        inputFilters: [WindowController.InputFilter] = [], observeContacts: (@Sendable (WindowController.ContactObservation) -> Void)? = nil,
        logger: Logging.Logger = Logging.Logger(label: "WindowControl")
    ) {
        self.init(
            stateDirectory: FilePath(directory), scheme: scheme, recovery: recovery.flatMap { command in FilePath(command.executable).map { executable in (executable, command.arguments) } },
            initialState: DesktopState(settings: defaults), requesting: permissions, appearance: appearance, server: server, inputFilters: inputFilters, observeContacts: observeContacts,
            logger: logger)
    }

    init(
        stateDirectory: FilePath? = nil, scheme: String? = nil, recovery: (executable: FilePath, arguments: [String])? = nil, initialState: DesktopState = DesktopState(),
        layoutPersistence: LayoutPersistence? = nil, requesting permissions: Set<Permission> = [.accessibility, .listenEvent, .screenCapture], appearance: OverlayAppearance = .standard,
        server: ServerPolicy = .init(), inputFilters: [InputFilter] = [], observeContacts: (@Sendable (ContactObservation) -> Void)? = nil, effects: (@Sendable (DesktopEffect) async -> Void)? = nil,
        operations: Operations? = nil, clock: any Clock<Duration> = ContinuousClock(), logger: Logging.Logger = Logging.Logger(label: "WindowControl")
    ) {
        state = initialState
        (self.server, self.inputFilters, self.observeContacts) = (server, inputFilters, observeContacts)
        (self.stateDirectory, self.recovery, self.scheme, self.effects, self.logger) = (stateDirectory, recovery, scheme, effects, logger)
        (requesting, supplied, self.clock, feedback) = (permissions, operations, AnyClock(clock), Broadcast<DesktopEvent>())
        settingsFile = stateDirectory.map { directory in WindowSettingsFile(path: directory.appending("window-settings.json"), defaults: initialState.settings) }
        self.layoutPersistence = layoutPersistence ?? stateDirectory.map { directory in LayoutPersistence.file(directory: directory.appending("layouts")) { error in logger.warning("\(error)") } }
        hud = HUDPresenter(clock: clock, settings: initialState.settings.overlays, appearance: appearance, requestingScreenCapture: permissions.contains(.screenCapture), send: feedback.yield)
    }

    public static var defaultDirectory: URL { .applicationSupportDirectory.appending(component: Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName) }

    public var snapshot: DesktopSnapshot { publication.isNested ? DesktopSnapshot(state) : publication.snapshot(of: state) }
    public var settings: WindowSettings { state.settings }
    public var inputAvailability: DesktopInputAvailability { inputs.availability(of: state.bindings) }

    public func snapshots() -> AsyncStream<DesktopSnapshot> { publication.stream(of: state) }
    public func workspacePlacements() -> AsyncStream<WorkspacePlacementProgress> { placements.stream(initial: [state.pendingWorkspacePlacement?.progress].compactMap(\.self)) }

    // --- [LIFECYCLE] -------------------------------------------------------------------

    public func run() async throws(WindowControlError) {
        try WindowControlError.require(!stop.isResolved, .windowServer(.notOpen))
        try WindowControlError.require(ready == nil, .alreadyRunning)
        ready = Deferred()
        let failure = await WindowControlError.failure { () async throws(WindowControlError) in
            try WindowControlError.checkCancellation()
            try await WindowControlError.catching {
                try await ProcessInfo.processInfo.withActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Window shortcuts and gestures") {
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask { try await self.observeDesktop() }
                        group.addTask { [stop] in _ = await stop.outcome() }
                        _ = try await group.next()
                        group.cancelAll()
                        try await group.waitForAll()
                    }
                }
            }
            try WindowControlError.checkCancellation()
        }
        try await finish(after: failure)
    }

    public func close() async throws(WindowControlError) {
        switch (stop.resolve(.closed), ready) {
        case (true, nil):
            try await finish()
            return
        case (true, let opening?):
            opening.resolve(with: .failure(.windowServer(.notOpen)))
            stopInputs()
        case (false, _): ()
        }
        try await completion.wait().get()
    }

    private func finish(after failure: WindowControlError? = nil) async throws(WindowControlError) {
        stop.resolve(.ended)
        let ending: WindowControlError? =
            switch (stop.result, failure) {
            case (.success(.closed)?, .cancelled?), (.success(.closed)?, .windowServer(.cancelled)?), (.success(.closed)?, .windowServer(.notOpen)?): nil
            default: failure
            }
        ready?.resolve(with: .failure(ending ?? .windowServer(.notOpen)))
        let restoration = await withTaskCancellationShield { await WindowControlError.failure(of: restoreDesktop) }
        let outcome = WindowControlError([ending, restoration]).map(Result<Void, WindowControlError>.failure) ?? .success(())
        publication.changes.finish()
        placements.finish()
        feedback.finish()
        completion.resolve(with: outcome)
        try outcome.get()
    }

    private func restoreDesktop() async throws(WindowControlError) {
        let pending = try await lock.withLock { () async throws(WindowControlError) in
            observer.focus = nil
            return timers.cancel() + observer.retired()
        }
        await pending.async.forEach { task in await task.value }
        try await lock.withLock { () async throws(WindowControlError) in
            let registrar = inputs.registrar.take()
            let shortcuts = await registrar?.restore()
            (state.bindings, inputs.registrations) = (BindingStore(), [:])
            let desktop = await WindowControlError.failure { () async throws(WindowControlError) in try await apply(.shutdown) }
            await hud.shutdown()
            shown = DesktopOverlays()
            let session = live.take()?.session
            let parked = await session?.close()
            state.forgetParking(state.parkedWindows)
            try WindowControlError([shortcuts, desktop, parked.map(WindowControlError.windowServer)])?.raise()
        }
    }

    @MainActor public static func restoreSystemKeys(directory: URL = defaultDirectory) throws(WindowControlError) {
        let path = try WindowControlError.require(FilePath(directory), or: .invalidURL(directory.absoluteString))
        try HotkeyRegistrar(broadcast: Broadcast(), journal: systemOverrides(in: path)).restore()?.raise()
    }

    static func systemOverrides(in directory: FilePath) -> FilePath { directory.appending("system-overrides.json") }

    func withDesktop<Value>(_ operation: () async throws(WindowControlError) -> Value) async throws(WindowControlError) -> Value {
        try await lock.withLock { () async throws(WindowControlError) in
            try requireOpen()
            return try await operation()
        }
    }

    func requireOpen() throws(WindowControlError) {
        try WindowControlError.require(!stop.isResolved, .windowServer(.notOpen))
        try WindowControlError.checkCancellation()
    }

    var session: WindowServerSession? { live?.session }
    var activeOperations: Operations? { supplied ?? live?.operations }

    func liveSession() async throws(WindowControlError) -> WindowServerSession { try await connect().session }

    func operations() async throws(WindowControlError) -> Operations {
        switch supplied {
        case let supplied?: supplied
        case nil: try await connect().operations
        }
    }

    private func connect() async throws(WindowControlError) -> (session: WindowServerSession, operations: Operations) {
        switch live {
        case let open?: return open
        case nil:
            try requireOpen()
            try loadSettings()
            try await loadLayouts()
            try requireOpen()
            let session = try await WindowControlError.catching {
                try await WindowServerSession(
                    stateDirectory: stateDirectory, hud: hud, settings: state.settings, server: server, requestingScreenCapture: requesting.contains(.screenCapture), clock: clock)
            }
            do throws(WindowControlError) { try requireOpen() } catch {
                throw await withTaskCancellationShield {
                    await hud.shutdown()
                    return await error.adding([session.close().map(WindowControlError.windowServer)])
                }
            }
            let opened = (session, session.operations)
            live = opened
            return opened
        }
    }

    // --- [SETTINGS] --------------------------------------------------------------------

    var temporaryDisplays: Set<UUID> { Set(state.displays.lazy.filter { display in display.configuration.registeredUUID == nil }.map(\.uuid)) }

    @discardableResult public func reloadWorkspaceLayouts() async throws(WindowControlError) -> [WorkspaceLayoutSnapshot] {
        try await withDesktop { () async throws(WindowControlError) in
            try await loadLayouts()
            return snapshot.workspaceLayouts
        }
    }

    public func update(_ edit: @Sendable (inout WindowSettings) -> Void) async throws(WindowControlError) {
        let (reopen, errors) = try await withDesktop { () async throws(WindowControlError) -> (Bool, [WindowControlError?]) in
            try loadSettings()
            let previous = state.settings
            let requested = previous.with(edit)
            let filtering = previous.input.windows != requested.input.windows
            let revision = try settingsFile?.save(requested, excludingDisplays: temporaryDisplays)
            let adoption = await Result { () async throws(WindowControlError) in try await adopt(requested, over: previous, filtering: filtering) }
            let diagnostic = try adoption.mapError { failure in
                let restoration = withTaskCancellationShield { WindowControlError.failure { () throws(WindowControlError) in try revision?.rollback() } }
                observer.reread(when: filtering && !stop.isResolved)
                return failure.adding([revision?.diagnostic, restoration])
            }.get()
            let settings = state.settings
            let input = settings.input
            let unsaved =
                requested.input.windows == input.windows
                ? nil : WindowControlError.failure { () throws(WindowControlError) in try settingsFile?.save(settings, excludingDisplays: temporaryDisplays).diagnostic?.raise() }
            switch session {
            case let session? where (previous.policy.frameWrite, previous.policy.spaceSwitchTimeout) != (settings.policy.frameWrite, settings.policy.spaceSwitchTimeout):
                await session.parkRegistry.configure(framePolicy: settings.policy.frameWrite, settlingWithin: settings.policy.spaceSwitchTimeout)
            default: ()
            }
            let devices = previous.input.multitouch == input.multitouch ? nil : inputs.refreshDevices(input.multitouch)
            switch inputs.tap {
            case .some where (previous.socket, previous.input.eventBufferCapacity) != (settings.socket, input.eventBufferCapacity):
                logger.notice("Socket and event buffer settings take effect at the next controller start")
            default: ()
            }
            let readmission =
                switch session {
                case let session? where filtering && !stop.isResolved: await apply(observations: windowObservations(in: session))
                default: [WindowControlError]()
                }
            let targets = filtering || previous.input.eventTap.drag != input.eventTap.drag ? WindowControlError.failure(of: refreshDragTargets) : nil
            return (previous.input.eventTap != input.eventTap, [revision?.diagnostic, diagnostic, unsaved, devices, targets] + readmission.map(Optional.some))
        }
        let tap = reopen ? await configureEventTap() : nil
        try WindowControlError(errors + [tap])?.raise()
    }

    private func loadLayouts() async throws(WindowControlError) {
        switch layoutPersistence {
        case let store?:
            let layouts = try await store.loadAll()
            try requireOpen()
            state.workspaceLayouts = layouts.keyed(by: \.id)
        case nil: return
        }
    }

    private func loadSettings() throws(WindowControlError) {
        let loaded = hasLoadedSettings ? nil : try settingsFile?.load()
        hasLoadedSettings = true
        switch loaded {
        case (let settings, let refused?)?:
            state.settings = settings
            logger.warning("Settings this version cannot read keep their defaults: \(refused)")
        case (let settings, nil)?: state.settings = settings
        case nil: return
        }
    }

    private func adopt(_ next: WindowSettings, over previous: WindowSettings, filtering: Bool) async throws(WindowControlError) -> WindowControlError? {
        try requireOpen()
        let isRebinding = (previous.bindings, previous.input.hyperKey, previous.input.reservedShortcutCacheTTL) != (next.bindings, next.input.hyperKey, next.input.reservedShortcutCacheTTL)
        let bindings = isRebinding ? try await configureHotKeys(next) : nil
        let presentation = await Result { () async throws(WindowControlError) -> HUDPresenter? in
            try requireOpen()
            switch (next.overlays, next.policy.spaceSwitchTimeout) {
            case (previous.overlays, previous.policy.spaceSwitchTimeout): return nil
            default:
                try await WindowControlError.catching { try await hud.configure(next.overlays, settlingWithin: next.policy.spaceSwitchTimeout) }
                return hud
            }
        }
        do throws(WindowControlError) {
            try presentation.failure?.raise()
            try requireOpen()
            let exclusions =
                switch session {
                case let session? where filtering: await removeExcludedWindows(from: session, matching: next.input.windows)
                default: [WindowControlError]()
                }
            let accepted = exclusions.isEmpty ? next : next.with { $0.input.windows = previous.input.windows }
            try requireOpen()
            let delivery = await WindowControlError.failure { () async throws(WindowControlError) in try await apply(.settingsChanged(accepted)) }
            let diagnostic = WindowControlError(exclusions.map(Optional.some) + [delivery])
            switch bindings {
            case _ where state.settings != accepted: throw diagnostic ?? .cancelled
            case let bindings? where !stop.isResolved:
                inputs.tap?.cancelSwitcher()
                state.bindings = bindings
            default: ()
            }
            return diagnostic
        } catch where !stop.isResolved {
            throw await withTaskCancellationShield {
                let presenter = presentation.success.flatMap(\.self)
                let overlays = await WindowServerError.failure { () async throws(WindowServerError) in
                    try await presenter?.configure(previous.overlays, settlingWithin: previous.policy.spaceSwitchTimeout)
                }
                let keys = bindings == nil ? nil : await WindowControlError.failure { () async throws(WindowControlError) in _ = try await configureHotKeys(previous, compensating: true) }
                return error.adding([overlays.map(WindowControlError.windowServer), keys])
            }
        } catch { throw error }
    }

    private func removeExcludedWindows(from session: WindowServerSession, matching filter: WindowFilterPolicy) async -> [WindowControlError] {
        do throws(WindowServerError) {
            let excluded = try session.connection.windows(.ids(managedWindowIDs.sorted())).filter { record in
                let name = filter.excludedProcessNames.isEmpty ? nil : ServerConnection.processDisplayName(of: record.ownerPID)
                return state.windows[.init(rawValue: record.id)]?.matches(record) != true || !filter.matches(record, processName: name)
            }
            return await collecting(excluded.elements, releaseWindow)
        } catch { return [.windowServer(error)] }
    }

    private func releaseWindow(_ record: WindowRecord) async throws(WindowControlError) {
        switch state.windows[.init(rawValue: record.id)] {
        case let window? where try WindowControlError.catching({ try window.matches(record) && WindowServerSession.isLiving(window.process) }): try await restore(window, from: record)
        case .some, nil: ()
        }
        try await apply(.windowServer(.window(record.id, .destroyed)))
    }

    private func restore(_ window: WindowSnapshot, from record: WindowRecord) async throws(WindowControlError) {
        switch state.interactionMode {
        case .dragging(let drag) where drag.windowID == window.id: try await apply(.interactionCancelled)
        default: ()
        }
        switch state.managed[window.id] {
        case let held? where held.isParked:
            try await perform(.unparkWindow(window: window, targetSpaceID: window.spaceID), in: state)
            state.managed[window.id]?.isParked = false
        case .some, nil: ()
        }
        var next = state
        let frame = state.stash[id: window.id]?.restoredFrame ?? state.managed[window.id]?.releaseFrame
        let restoration = frame.flatMap { frame in next.move(window.id, to: frame, animates: false, reasserting: record.bounds != frame) }
        _ = try await write([restoration].compactMap(\.self), motion: .instant, policy: state.policy.frameWrite, from: state, into: &next)
    }

    // --- [EVENTS] ----------------------------------------------------------------------

    func dispatch(_ event: DesktopEvent) async { await observe { () async throws(WindowControlError) in try await apply(event) } }

    @discardableResult func apply(observations: [DesktopEvent]) async -> [WindowControlError] {
        publication.nest(1)
        defer {
            publication.nest(-1)
            followWindows()
            publication.publish(state)
        }
        return await collecting(observations) { event async throws(WindowControlError) in try await self.apply(event) }
    }

    private func collecting<Element: Sendable>(_ elements: [Element], _ body: @escaping @Sendable (Element) async throws(WindowControlError) -> Void) async -> [WindowControlError] {
        let failures = await Array(elements.async.compactMap { element in await WindowControlError.failure { () async throws(WindowControlError) in try await body(element) } })
        failures.forEach { error in logger.error("\(error)") }
        return failures
    }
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

struct DesktopPublication {
    let changes = Broadcast<DesktopSnapshot>()
    private var latest: DesktopSnapshot?
    private var depth = 0

    var isNested: Bool { depth > 0 }

    mutating func snapshot(of state: DesktopState) -> DesktopSnapshot {
        let value = latest ?? DesktopSnapshot(state)
        latest = value
        return value
    }

    mutating func stream(of state: DesktopState) -> AsyncStream<DesktopSnapshot> { changes.stream(initial: [snapshot(of: state)], bufferingPolicy: .bufferingNewest(1)) }

    mutating func publish(_ state: DesktopState) {
        switch (isNested, changes.hasSubscribers) {
        case (_, false): latest = nil
        case (true, true): ()
        case (false, true):
            let value = DesktopSnapshot(state)
            let previous = exchange(&latest, with: value)
            (value == previous ? nil : changes)?.yield(value)
        }
    }

    mutating func nest(_ step: Int) { depth += step }
}
