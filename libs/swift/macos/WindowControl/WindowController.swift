internal import Algorithms
internal import Applications
internal import AsyncAlgorithms
internal import Clocks
internal import Concurrency
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Files
public import Foundation
internal import Host
internal import IdentifiedCollections
public import Keyboard
public import Logging
internal import Processes
public import Privacy
public import ServiceLifecycle
internal import System
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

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
    private var cached: DesktopSnapshot?
    private var delivered: DesktopSnapshot?
    private var depth = 0

    var isNested: Bool { depth > 0 }

    mutating func snapshot(of state: DesktopState) -> DesktopSnapshot {
        let value = cached ?? DesktopSnapshot(state)
        cached = value
        return value
    }

    mutating func stream(of state: DesktopState) -> AsyncStream<DesktopSnapshot> {
        let opening = snapshot(of: state)
        deliver([opening])
        return changes.stream(initial: [opening], bufferingPolicy: .bufferingNewest(1))
    }

    mutating func publish(_ state: DesktopState) {
        cached = changes.hasSubscribers && depth == 0 ? DesktopSnapshot(state) : nil
        deliver([cached].compactMap(\.self))
    }

    private mutating func deliver(_ snapshots: [DesktopSnapshot]) {
        let changed = snapshots.filter { snapshot in snapshot != delivered }
        delivered = changed.last ?? delivered
        changed.forEach(changes.yield)
    }

    mutating func nest(_ step: Int) { depth += step }
}

public actor WindowController: Service {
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
    let effects: (@Sendable (DesktopEffect) async -> Void)?
    let supplied: Operations?
    let clock: AnyClock<Duration>
    let logger: Logging.Logger
    let hud: HUDPresenter
    let feedback: Broadcast<DesktopEvent>
    let placements = Broadcast<WorkspacePlacementProgress>()
    let stop = Deferred<Void, Never>()
    let lock = AsyncLock()
    let timers = DesktopTimers()
    private let completion = Deferred<Void, WindowControlError>()
    var inputs = DesktopInputs()
    var observer = DesktopObserver()
    var publication = DesktopPublication()
    var session: WindowServerSession?
    var shown = DesktopOverlays()
    private(set) var ready: Deferred<Void, WindowControlError>?
    private var unread: WindowSettingsFile?

    public static var defaultDirectory: URL { .applicationSupportDirectory.appending(component: Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName) }

    public init(
        directory: URL = defaultDirectory, scheme: String? = nil, recovery: (executable: URL, arguments: [String])? = nil, defaults: WindowSettings = .default,
        requesting permissions: Set<Permission> = [.accessibility, .listenEvent, .screenCapture], appearance: OverlayAppearance = .standard, logger: Logging.Logger = Logging.Logger(label: "WindowControl")
    ) {
        self.init(
            stateDirectory: FilePath(directory), scheme: scheme, recovery: recovery.flatMap { command in FilePath(command.executable).map { executable in (executable, command.arguments) } }, initialState: DesktopState(settings: defaults),
            requesting: permissions, appearance: appearance, logger: logger)
    }

    init(
        stateDirectory: FilePath? = nil, scheme: String? = nil, recovery: (executable: FilePath, arguments: [String])? = nil, initialState: DesktopState = DesktopState(),
        layoutPersistence: LayoutPersistence? = nil, requesting permissions: Set<Permission> = [.accessibility, .listenEvent, .screenCapture], appearance: OverlayAppearance = .standard,
        effects: (@Sendable (DesktopEffect) async -> Void)? = nil, operations: Operations? = nil, clock: any Clock<Duration> = ContinuousClock(),
        logger: Logging.Logger = Logging.Logger(label: "WindowControl")
    ) {
        var initial = initialState
        initial.settings.clamp()
        state = initial
        (self.stateDirectory, self.recovery, self.scheme, self.effects, self.logger) = (stateDirectory, recovery, scheme, effects, logger)
        (requesting, supplied, self.clock, feedback) = (permissions, operations, AnyClock(clock), Broadcast<DesktopEvent>())
        settingsFile = stateDirectory.map { directory in WindowSettingsFile(path: directory.appending("window-settings.json"), defaults: initial.settings) }
        unread = settingsFile
        self.layoutPersistence = layoutPersistence ?? stateDirectory.map { directory in LayoutPersistence.file(directory: directory.appending("layouts")) { error in logger.warning("\(error)") } }
        hud = HUDPresenter(clock: clock, settings: initial.settings.overlays, appearance: appearance, requestingScreenCapture: permissions.contains(.screenCapture), send: feedback.yield)
    }

    public var snapshot: DesktopSnapshot { publication.snapshot(of: state) }

    public var settings: WindowSettings { state.settings }

    public var inputAvailability: DesktopInputAvailability { inputs.availability(of: state.bindings) }

    public func snapshots() -> AsyncStream<DesktopSnapshot> { publication.stream(of: state) }

    public func workspacePlacements() -> AsyncStream<WorkspacePlacementProgress> { placements.stream(initial: [state.pendingWorkspacePlacement?.progress].compactMap(\.self)) }

    // --- [LIFECYCLE]

    func withDesktop<Value>(_ operation: () async throws(WindowControlError) -> Value) async throws(WindowControlError) -> Value {
        try await lock.withLock { () async throws(WindowControlError) in
            try WindowControlError.require(!stop.isResolved, .windowServer(.notOpen))
            try WindowControlError.checkCancellation()
            return try await operation()
        }
    }

    public func run() async throws(WindowControlError) {
        try WindowControlError.require(!stop.isResolved, .windowServer(.notOpen))
        try WindowControlError.require(ready == nil, .alreadyRunning)
        ready = Deferred()
        let failure = await WindowControlError.failure { () async throws(WindowControlError) in
            try WindowControlError.checkCancellation()
            try await ProcessInfo.processInfo.withActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Window shortcuts and gestures") { () async throws(WindowControlError) in
                try await Task.race(observeDesktop, against: { [stop] in await stop.outcome().map { _ in .success(()) } })
            }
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
        let isExpected = !stop.resolve() && [.cancelled, .windowServer(.cancelled), .windowServer(.notOpen)].contains(failure)
        let ending = isExpected ? nil : failure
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
            inputs.stop()
            return timers.cancel() + observer.cancel()
        }
        await pending.async.forEach { task in await task.value }
        try await lock.withLock { () async throws(WindowControlError) in
            let shortcuts = await inputs.registrar.take()?.restore()
            (state.bindings, inputs.registrations) = (BindingStore(), [:])
            let desktop = await WindowControlError.failure { () async throws(WindowControlError) in _ = try await apply(.shutdown) }
            await hud.shutdown()
            shown = DesktopOverlays()
            let live = session.take()
            let parked = await WindowControlError.failure { () async throws(WindowControlError) in try await WindowControlError.catching { try await live?.close() } }
            state.forgetParking(state.parkedWindows)
            try WindowControlError([shortcuts, desktop, parked])?.raise()
        }
    }

    static func systemOverrides(in directory: FilePath) -> FilePath { directory.appending("system-overrides.json") }

    @MainActor public static func restoreSystemKeys(directory: URL = defaultDirectory) throws(WindowControlError) {
        try HotkeyRegistrar(broadcast: Broadcast(), journal: systemOverrides(in: FilePath(directory.path(percentEncoded: false)))).restore()?.raise()
    }

    func liveSession() async throws(WindowControlError) -> WindowServerSession {
        switch session {
        case let open?: return open
        case nil:
            try loadSettings()
            state.workspaceLayouts = try await layoutPersistence?.loadAll().keyed(by: \.id) ?? state.workspaceLayouts
            try WindowControlError.checkCancellation()
            let live = try await WindowControlError.catching {
                try await WindowServerSession(stateDirectory: stateDirectory, hud: hud, overlays: state.settings.overlays, requestingScreenCapture: requesting.contains(.screenCapture), clock: clock)
            }
            session = live
            return live
        }
    }

    // --- [SETTINGS]

    var temporaryDisplays: Set<UUID> { Set(state.displays.lazy.filter { display in display.configuration.registeredUUID == nil }.map(\.uuid)) }

    @discardableResult public func reloadWorkspaceLayouts() async throws(WindowControlError) -> [WorkspaceLayoutSnapshot] {
        try await withDesktop { () async throws(WindowControlError) in
            state.workspaceLayouts = try await layoutPersistence?.loadAll().keyed(by: \.id) ?? state.workspaceLayouts
            return snapshot.workspaceLayouts
        }
    }

    private func loadSettings() throws(WindowControlError) {
        switch try unread?.load() {
        case (let settings, let refused?)?:
            state.settings = settings
            logger.warning("Settings this version cannot read keep their defaults: \(refused)")
        case (let settings, nil)?: state.settings = settings
        case nil: ()
        }
        unread = nil
    }

    public func update(_ edit: @Sendable (inout WindowSettings) -> Void) async throws(WindowControlError) {
        try await withDesktop { () async throws(WindowControlError) in
            try loadSettings()
            let previous = state.settings
            var next = previous
            edit(&next)
            next.clamp()
            let revision = try settingsFile?.save(next, excludingDisplays: temporaryDisplays)
            do throws(WindowControlError) { try await stage(next, over: previous) } catch {
                throw error.adding([revision?.diagnostic, WindowControlError.failure { () throws(WindowControlError) in try revision?.rollback() }])
            }
            let filtered = previous.input.windows == next.input.windows ? nil : session
            let exclusions =
                switch filtered {
                case let session?: await removeExcludedWindows(from: session, matching: next.input.windows)
                case nil: [WindowControlError]()
                }
            next.input.windows = exclusions.isEmpty ? next.input.windows : previous.input.windows
            let unsaved = WindowControlError.failure { () throws(WindowControlError) in
                let file = exclusions.isEmpty ? nil : settingsFile
                try file?.save(next, excludingDisplays: temporaryDisplays).diagnostic?.raise()
            }
            let unconfigured = await WindowControlError.failure { () async throws(WindowControlError) in _ = try await apply(.settingsChanged(next)) }
            let tap = previous.input.eventTap == next.input.eventTap ? nil : await configureEventTap(next.input.eventTap)
            let devices =
                previous.input.multitouch == next.input.multitouch
                ? nil : WindowControlError.failure { () throws(WindowControlError) in try inputs.refreshDevices(policy: next.input.multitouch) }
            switch inputs.registrar {
            case .some where (previous.socket, previous.input.eventBufferCapacity) != (next.socket, next.input.eventBufferCapacity):
                logger.notice("Socket and event buffer settings take effect at the next controller start")
            case .some, nil: ()
            }
            let readmission =
                switch filtered {
                case let session?: await apply(observations: windowObservations(in: session))
                case nil: [WindowControlError]()
                }
            let targets = WindowControlError.failure(of: refreshDragTargets)
            try WindowControlError([revision?.diagnostic, unsaved, unconfigured, tap, devices, targets] + (exclusions + readmission).map(Optional.some))?.raise()
        }
    }

    private func stage(_ next: WindowSettings, over previous: WindowSettings) async throws(WindowControlError) {
        let isRebinding = (previous.bindings, previous.input.hyperKey, previous.input.reservedShortcutCacheTTL) != (next.bindings, next.input.hyperKey, next.input.reservedShortcutCacheTTL)
        let bindings = isRebinding ? try await configureHotKeys(next) : nil
        let presenter = previous.overlays == next.overlays ? nil : hud
        do throws(WindowServerError) { try await presenter?.configure(next.overlays) } catch {
            let restoration = await withTaskCancellationShield {
                await WindowControlError.failure { () async throws(WindowControlError) in
                    state.bindings = bindings == nil ? state.bindings : try await configureHotKeys(previous, compensating: true) ?? state.bindings
                }
            }
            throw WindowControlError.windowServer(error).adding([restoration])
        }
        switch bindings {
        case let bindings?:
            inputs.tap?.cancelSwitcher()
            state.bindings = bindings
        case nil: ()
        }
    }

    private func removeExcludedWindows(from session: WindowServerSession, matching filter: WindowFilterPolicy) async -> [WindowControlError] {
        do throws(WindowServerError) {
            let excluded = try session.connection.windows(.ids(managedWindowIDs.sorted())).filter { record in
                let name = filter.excludedProcessNames.isEmpty ? nil : ServerConnection.processDisplayName(of: record.ownerPID)
                return state.windows[.init(rawValue: record.id)]?.matches(record) != true || !filter.matches(record, processName: name)
            }
            return await collecting(excluded.elements) { record async throws(WindowControlError) in try await releaseWindow(record) }
        } catch { return [.windowServer(error)] }
    }

    private func releaseWindow(_ record: WindowRecord) async throws(WindowControlError) {
        switch state.windows[.init(rawValue: record.id)] {
        case let window? where window.matches(record) && window.process?.hasExited != true: try await restore(window, from: record)
        case .some, nil: ()
        }
        _ = try await apply(.windowServer(.window(record.id, .destroyed)))
    }

    private func restore(_ window: WindowSnapshot, from record: WindowRecord) async throws(WindowControlError) {
        switch state.interactionMode {
        case .dragging(let drag) where drag.windowID == window.id: _ = try await apply(.interactionCancelled)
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
        _ = try await write([restoration].compactMap(\.self), motion: .instant, policy: FrameWritePolicy(), from: state, into: &next)
    }

    // --- [DISPATCH]

    @discardableResult func dispatch(_ event: DesktopEvent) async -> [DesktopEffect] {
        do throws(WindowControlError) { return try await withDesktop { () async throws(WindowControlError) in try await apply(event).effects } } catch .cancelled { return [] } catch {
            logger.error("\(error)")
            return []
        }
    }

    func observe(_ work: () async -> Void) async {
        do throws(WindowControlError) { try await withDesktop { () async throws(WindowControlError) in await work() } } catch .cancelled { return } catch { logger.error("\(error)") }
    }

    @discardableResult func apply(observations: [DesktopEvent]) async -> [WindowControlError] {
        publication.nest(1)
        defer {
            publication.nest(-1)
            followWindows()
            publication.publish(state)
        }
        return await collecting(observations) { event async throws(WindowControlError) in _ = try await apply(event) }
    }

    private func collecting<Element: Sendable>(_ elements: [Element], _ body: (Element) async throws(WindowControlError) -> Void) async -> [WindowControlError] {
        var failures: [WindowControlError] = []
        await elements.async.forEach { element in
            do throws(WindowControlError) { try await body(element) } catch {
                logger.error("\(error)")
                failures.append(error)
            }
        }
        return failures
    }
}
