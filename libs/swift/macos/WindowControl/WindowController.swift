internal import AppKit
internal import Concurrency
public import CoreGraphics
internal import Desktop
public import Errors
internal import Foundation
public import KeyLayout
public import Logging
public import System
public import WindowLayout
public import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

public struct CommandExecutionSummary: Equatable, Codable, Sendable {
    public let command: WindowCommand
    public let effectCount: Int
    public let focusedWindowID: CGWindowID?

    public init(command: WindowCommand, effectCount: Int, focusedWindowID: CGWindowID?) {
        self.command = command
        self.effectCount = effectCount
        self.focusedWindowID = focusedWindowID
    }
}

public struct DesktopStateSummary: Equatable, Codable, Sendable {
    public let displayCount: Int
    public let windowCount: Int
    public let focusedWindowID: CGWindowID?
    public let activeDisplayID: UInt32?
    public let activeSpaceID: UInt64?
    public let stashedWindowCount: Int
    public let workspaceLayoutCount: Int
    public let activeVirtualWorkspace: Int
    public let interactionMode: String

    public init(from state: DesktopState) {
        displayCount = state.displays.count
        windowCount = state.windows.count
        focusedWindowID = state.focusedWindowID
        activeDisplayID = state.activeDisplayID
        activeSpaceID = state.activeSpaceID
        stashedWindowCount = state.stash.entries.count
        workspaceLayoutCount = state.workspaceLayouts.count
        activeVirtualWorkspace = state.activeVirtualWorkspace
        interactionMode = state.interactionMode.wireName
    }
}

public struct WindowControllerPolicy: Sendable {
    public var eventTap: EventTapPolicy
    public var hotkeys: HotkeyPolicy
    public var multitouch: MultitouchPolicy
    public var drag: DragMonitorPolicy
    public var windows: WindowFilterPolicy
    public var hyperKey: HyperKeyPolicy?

    public static let `default` = Self()

    public init(
        eventTap: EventTapPolicy = .default,
        hotkeys: HotkeyPolicy = .default,
        multitouch: MultitouchPolicy = .default,
        drag: DragMonitorPolicy = .default,
        windows: WindowFilterPolicy = .init(includeMinimized: true, minimumAlpha: .zero),
        hyperKey: HyperKeyPolicy? = nil,
    ) {
        self.eventTap = eventTap
        self.hotkeys = hotkeys
        self.multitouch = multitouch
        self.drag = drag
        self.windows = windows
        self.hyperKey = hyperKey
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public actor WindowController {
    // --- [PROPERTIES]

    public let stateDirectory: FilePath?
    public private(set) var state: DesktopState
    private let effects: (@Sendable (DesktopEffect) async -> Void)?
    private var executor: LiveEffectExecutor?
    private let hud: HUDPresenter
    private let feedback: Broadcast<DesktopEvent>
    private var running = false
    private var registrar: HotkeyRegistrar?
    public let inputPolicy: WindowControllerPolicy
    private let dragState: LatestSampleMailbox<DesktopState>
    private let layoutPersistence: LayoutPersistence?
    private let clock: any Clock<Duration>
    private let logger: Logger
    private var stashRevealTasks: [CGWindowID: Task<Void, Never>] = [:]

    // --- [DERIVED_PATHS]

    public static func spacesJournalPath(in directory: FilePath?) -> FilePath? {
        directory?.appending("spaces-journal.json")
    }

    public static func hotkeysJournalPath(in directory: FilePath?) -> FilePath? {
        directory?.appending("hotkeys-journal.json")
    }

    public static func layoutsDirectoryPath(in directory: FilePath?) -> FilePath? {
        directory?.appending("layouts")
    }

    // --- [INITIALIZATION]

    public init(
        stateDirectory: FilePath? = nil,
        initialState: DesktopState = DesktopState(),
        inputPolicy: WindowControllerPolicy = .default,
        layoutPersistence: LayoutPersistence? = nil,
        effects: (@Sendable (DesktopEffect) async -> Void)? = nil,
        clock: any Clock<Duration> = ContinuousClock(),
        logger: Logger = Logger(label: "WindowControl"),
    ) {
        self.inputPolicy = inputPolicy
        self.stateDirectory = stateDirectory
        self.state = initialState
        self.layoutPersistence = layoutPersistence ?? Self.layoutsDirectoryPath(in: stateDirectory).map { LayoutPersistence.file(directory: $0) }
        self.effects = effects
        let dragState = LatestSampleMailbox<DesktopState>()
        dragState.post(initialState)
        self.dragState = dragState
        let feedback = Broadcast<DesktopEvent>()
        self.feedback = feedback
        self.hud = HUDPresenter(clock: clock) { event in feedback.yield(event) }
        self.clock = clock
        self.logger = logger
    }

    // --- [LIFECYCLE]

    public func run() async throws(DomainError<ControlReason>) {
        guard !running else { throw DomainError<ControlReason>(subject: "window controller", reason: .alreadyRunning) }
        running = true
        defer { running = false }
        try await loadSavedLayouts()
        let session = try liveExecutor().session
        let policy = inputPolicy
        let hyperKey = policy.hyperKey.map { settings in HyperKeyRemapper(source: settings.source, destination: settings.destination) }
        if let hyperKey, !hyperKey.enable() {
            throw DomainError<ControlReason>(subject: "Hyper key", reason: .desktopInput(DomainError<DesktopInputReason>(subject: "Hyper key", reason: .keyMappingFailed)))
        }
        defer {
            if let hyperKey, !hyperKey.disable() {
                logger.error("Failed to remove Hyper key mapping")
            }
        }
        let dragState = dragState
        let drag = DragMonitor(
            snapshotProvider: { cursor in
                guard let current = dragState.peek() else { return DragEnvironmentSnapshot(displays: []) }
                let ownPID = ProcessInfo.processInfo.processIdentifier
                let windows = session.catalog.windows(matching: policy.windows).filter { window in
                    window.ownerPID != ownPID && !window.isMinimized && !window.tags.contains(.hidden) && window.alpha > .zero
                }
                let target = windows.first { window in window.bounds.contains(cursor) }
                let display = current.display(containing: cursor)
                let prefersDropZones =
                    display.flatMap { display in current.activeSpaceByDisplay[display.uuid] }.map { spaceID in
                        [.bsp, .dwindle, .containers].contains(current.layoutMode(for: spaceID))
                    } ?? false
                return DragEnvironmentSnapshot(
                    displays: current.displays.map { display in .init(displayID: display.id, bounds: display.bounds, usableBounds: display.usableBounds) },
                    zonesByDisplay: Dictionary(
                        uniqueKeysWithValues: current.displays.compactMap { display in
                            current.zones.layout(for: current.surfaceKey(for: display)).map { (display.id, $0) }
                        }
                    ),
                    draggingWindowID: target?.id,
                    draggingWindowFrame: target?.bounds,
                    windows: windows,
                    prefersDropZones: prefersDropZones,
                    missionControlActive: session.connection.isMissionControlActive,
                )
            },
            policy: policy.drag,
        )
        let tap = EventTapRouter(policy: policy.eventTap, dragMonitor: drag, clock: clock)
        let multitouch = MultitouchRecognizer(connection: session.connection, policy: policy.multitouch)
        let registrar = await HotkeyRegistrar(stateDirectory: stateDirectory, policy: policy.hotkeys)
        let inputStreams = [tap.events(), await registrar.events(), multitouch.events(), drag.events()]
        let registration = Result { () throws(DomainError<WindowServerReason>) in
            try session.connection.notifications(for: Set(WindowServerNotification.allCases))
        }
        let serverEvents =
            switch registration {
                case .success(let stream): stream
                case .failure(let error): throw DomainError<ControlReason>(error)
            }
        self.registrar = registrar
        let topology = DisplayTopologyMonitor(catalog: session.catalog, connection: session.connection).snapshots()
        let (events, continuation) = AsyncStream<Result<DesktopEvent, DomainError<ControlReason>>>.makeStream()
        let hudEvents = feedback.stream()
        do throws(DomainError<DesktopInputReason>) {
            _ = try await registrar.recoverPendingSymbolicHotKeyJournal()
            try await registrar.reconcile(state.bindings.bindings.map { link in .init(id: link.id.uuidString, shortcut: link.trigger) })
            try tap.start()
            do throws(DomainError<DesktopInputReason>) {
                try multitouch.start()
            } catch  where error.reason == .multitouchUnavailable {
                logger.info("No multitouch devices available: \(error)")
            }
        } catch {
            tap.stop()
            multitouch.stop()
            await registrar.unregisterAll()
            self.registrar = nil
            throw DomainError<ControlReason>(subject: error.subject, reason: .desktopInput(error))
        }
        defer { continuation.finish() }

        let streamFailure: DomainError<ControlReason>? = await withDiscardingTaskGroup { group in
            defer { group.cancelAll() }
            if policy.multitouch.deviceRefreshInterval > .zero {
                group.addTask { [clock, logger] in
                    while !Task.isCancelled {
                        do {
                            try await clock.sleep(for: policy.multitouch.deviceRefreshInterval)
                        } catch {
                            return
                        }
                        guard !Task.isCancelled else { return }
                        do throws(DomainError<DesktopInputReason>) {
                            try multitouch.start()
                        } catch  where error.reason == .multitouchUnavailable {
                            continue
                        } catch {
                            logger.error("Multitouch device refresh failed: \(error)")
                        }
                    }
                }
            }
            for stream in inputStreams {
                group.addTask {
                    for await event in stream {
                        guard !Task.isCancelled else { break }
                        continuation.yield(.success(.input(event)))
                    }
                }
            }
            group.addTask {
                do {
                    for try await event in serverEvents {
                        guard !Task.isCancelled else { break }
                        continuation.yield(.success(.windowServer(event)))
                    }
                    if !Task.isCancelled { continuation.finish() }
                } catch {
                    continuation.yield(.failure(DomainError<ControlReason>(eventSource: error)))
                }
            }
            group.addTask {
                do {
                    for try await snapshot in topology {
                        guard !Task.isCancelled else { break }
                        continuation.yield(
                            .success(
                                .displaysChanged(
                                    displays: snapshot.workAreas.map(\.displayFrame),
                                    activeDisplayID: snapshot.activeDisplayID,
                                    spacesByDisplay: snapshot.spacesByDisplay,
                                )
                            )
                        )
                    }
                    if !Task.isCancelled { continuation.finish() }
                } catch {
                    continuation.yield(.failure(DomainError<ControlReason>(eventSource: error)))
                }
            }
            group.addTask {
                for await event in hudEvents {
                    guard !Task.isCancelled else { break }
                    continuation.yield(.success(event))
                }
            }

            for await outcome in events {
                guard !Task.isCancelled else { break }
                let event: DesktopEvent
                switch outcome {
                    case .failure(let error): return error
                    case .success(let value): event = value
                }
                switch event {
                    case .displaysChanged:
                        _ = await dispatch(event)
                        await observeWindows(in: session)
                        drag.refreshEnvironment()
                    case .windowServer(let serverEvent):
                        drag.setMissionControlActive(session.connection.isMissionControlActive)
                        switch serverEvent {
                            case .windowCreated(let id), .windowShown(let id), .windowMoved(let id),
                                .windowResized(let id), .windowTitleChanged(let id),
                                .windowAddedToSpace(_, let id), .windowRemovedFromSpace(_, let id):
                                if let record = session.catalog.window(id: id) {
                                    await observe(record)
                                }
                            case .windowReordered, .frontmostApplicationChanged:
                                await observeWindows(in: session)
                                _ = await dispatch(event)
                                tap.setModalLayerActive(state.interactionMode.isModal)
                                continue
                            case .windowDestroyed, .windowHidden, .missionControlChanged,
                                .activeSpaceChanged, .applicationUnresponsive, .applicationResponsive, .secureInputChanged:
                                break
                        }
                        _ = await dispatch(event)
                    case .input(.trackpadGesture(let gesture)):
                        let isBound =
                            switch state.interactionMode {
                                case .radial: true
                                case .idle: GestureBinding(gesture.kind).map { binding in state.policy.gestureBindings[binding] != nil } ?? false
                                case .dragging, .switcher, .zoneEditing: false
                            }
                        if isBound, gesture.phase != .cancelled {
                            tap.recordAppGesture(at: gesture.timestamp)
                        }
                        _ = await dispatch(event)
                    default:
                        _ = await dispatch(event)
                }
                tap.setModalLayerActive(state.interactionMode.isModal)
            }
            return nil
        }

        tap.stop()
        multitouch.stop()
        await registrar.unregisterAll()
        self.registrar = nil
        let (hotkeyTeardown, parkTeardown) = await withTaskCancellationShield { () async -> (Result<Void, DomainError<ControlReason>>, Result<Void, DomainError<ControlReason>>) in
            _ = await shutdown()
            let hotkeys = await Result { () async throws(DomainError<ControlReason>) in
                do throws(DomainError<DesktopInputReason>) {
                    try await registrar.restoreSymbolicHotKeys()
                } catch {
                    throw DomainError<ControlReason>(subject: error.subject, reason: .desktopInput(error))
                }
            }
            let parks = Result { () throws(DomainError<ControlReason>) in
                do throws(DomainError<WindowServerReason>) {
                    try session.parkRegistry.shutdown()
                } catch {
                    throw DomainError<ControlReason>(error)
                }
            }
            return (hotkeys, parks)
        }
        try hotkeyTeardown.get()
        try parkTeardown.get()
        if let streamFailure { throw streamFailure }
    }

    private func observeWindows(in session: WindowServerSession) async {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let records = session.catalog.windows(matching: inputPolicy.windows).filter { window in window.ownerPID != ownPID }
        for (rank, record) in records.enumerated() {
            await observe(record, rank: rank)
        }
        let activeSpaces = Set(state.activeSpaceByDisplay.values)
        let focused = records.first { window in
            !window.isMinimized && !window.tags.contains(.hidden)
                && (window.spaceIDs.isEmpty || !activeSpaces.isDisjoint(with: window.spaceIDs))
        }?.id
        _ = await dispatch(.focusObserved(focused))
    }

    private func observe(_ record: WindowRecord, rank: Int? = nil) async {
        guard record.ownerPID != ProcessInfo.processInfo.processIdentifier,
            inputPolicy.windows.matches(record),
            let display = DisplayFrame.greatestOverlap(for: record.bounds, in: state.displays) ?? state.activeDisplay
        else { return }
        let prior = state.windows[record.id]
        let application = NSRunningApplication(processIdentifier: record.ownerPID)
        let spaceID = record.spaceIDs.first ?? prior?.spaceID ?? state.activeSpaceByDisplay[display.uuid] ?? 0
        let snapshot = WindowSnapshot(
            id: record.id,
            pid: record.ownerPID,
            bundleID: application?.bundleIdentifier ?? prior?.bundleID ?? "",
            appName: application?.localizedName ?? record.ownerName ?? prior?.appName ?? "",
            title: record.title ?? prior?.title ?? "",
            frame: record.bounds,
            displayID: display.id,
            spaceID: spaceID,
            role: prior?.role,
            subrole: prior?.subrole,
            cornerRadii: record.resolvedCornerRadii,
            isMinimized: record.isMinimized,
            isHidden: record.tags.contains(.hidden) || application?.isHidden == true,
            isFullscreen: record.isFullscreen,
            isSticky: record.isSticky,
            opacity: record.alpha,
            mruRank: rank ?? prior?.mruRank ?? state.nextMRURank,
            creationRank: prior?.creationRank ?? state.nextCreationRank,
            tabGroupID: prior?.tabGroupID,
        )
        _ = await dispatch(.windowObserved(snapshot))
    }

    // --- [DISPATCH]

    @discardableResult
    public func dispatch(_ event: DesktopEvent) async -> [DesktopEffect] {
        let effects = WindowControlReducer.reduce(state: &state, event: event)
        dragState.post(state)
        for effect in effects {
            await perform(effect)
        }
        return effects
    }

    public func execute(
        _ command: WindowCommand,
        target: WindowTarget = .focused,
        shiftHeld: Bool = false,
    ) async throws(DomainError<ControlReason>) -> CommandExecutionSummary {
        if command.requiresTargetWindow(shiftHeld: shiftHeld), state.resolveWindow(for: target) == nil {
            throw DomainError<ControlReason>(subject: "window target", reason: .windowNotFound)
        }
        let effects = await dispatch(.execute(command: command, target: target, shiftHeld: shiftHeld))
        return CommandExecutionSummary(
            command: command,
            effectCount: effects.count,
            focusedWindowID: state.focusedWindowID,
        )
    }

    public func query(_ kind: WindowQueryKind) -> WindowQueryResponse {
        switch kind {
            case .state:
                .state(DesktopStateSummary(from: state))
            case .windows:
                .windows(items: state.orderedWindows)
            case .displays:
                .displays(items: state.displays)
            case .focusedWindow:
                .focusedWindow(window: state.focusedWindowID.flatMap { id in state.windows[id] })
            case .zones:
                .zones(store: state.zones)
            case .stashed:
                .stashed(entries: state.stash.entries.values.sorted { lhs, rhs in lhs.windowID < rhs.windowID })
            case .workspaces:
                .workspaces(
                    layouts: state.workspaceLayouts.values.sorted { lhs, rhs in lhs.name < rhs.name },
                    activeVirtualWorkspace: state.activeVirtualWorkspace,
                )
            case .interactionMode:
                .interactionMode(mode: state.interactionMode.wireName)
        }
    }

    public func applyWorkspaceLayout(named name: String) async throws(DomainError<ControlReason>) -> [DesktopEffect] {
        guard
            let matched = state.workspaceLayouts.values.first(where: { layout in
                layout.name.caseInsensitiveCompare(name) == .orderedSame
            })
        else {
            throw DomainError<ControlReason>(subject: name, reason: .layoutNotFound(name))
        }
        return await dispatch(.workspaceLayoutApply(id: matched.id))
    }

    public func loadSavedLayouts() async throws(DomainError<ControlReason>) {
        guard let layoutPersistence else { return }
        let loaded = try await layoutPersistence.loadAll()
        for layout in loaded {
            state.workspaceLayouts[layout.id] = layout
        }
    }

    public func updatePolicy(_ edit: @Sendable (inout DesktopPolicy) -> Void) {
        var next = state.policy
        edit(&next)
        state.policy = next
        dragState.post(state)
    }

    public func updateBindings(_ bindings: BindingStore<SystemShortcut>) async throws(DomainError<ControlReason>) {
        do throws(DomainError<DesktopInputReason>) {
            try await registrar?.reconcile(bindings.bindings.map { link in .init(id: link.id.uuidString, shortcut: link.trigger) })
            state.bindings = bindings
        } catch {
            throw DomainError<ControlReason>(subject: error.subject, reason: .desktopInput(error))
        }
    }

    @discardableResult
    public func shutdown() async -> [DesktopEffect] {
        for task in stashRevealTasks.values {
            task.cancel()
        }
        stashRevealTasks.removeAll()
        return await dispatch(.shutdown)
    }

    // --- [EFFECT_EXECUTION]

    private func perform(_ effect: DesktopEffect) async {
        do throws(DomainError<ControlReason>) {
            switch effect {
                case .persistWorkspaceLayout(let layout):
                    try await layoutPersistence?.save(layout)
                case .deleteWorkspaceLayout(let id):
                    try await layoutPersistence?.delete(id)
                case .scheduleStashReveal(let windowID, let delay):
                    scheduleStashRevealTask(windowID: windowID, delay: delay)
                case .cancelStashReveal(let windowID):
                    stashRevealTasks.removeValue(forKey: windowID)?.cancel()
                default:
                    if let effects {
                        await effects(effect)
                    } else {
                        let executor = try liveExecutor()
                        await executor.perform(effect, policy: state.policy)
                    }
            }
        } catch {
            logger.error("Desktop effect failed: \(error)")
        }
    }

    private func liveExecutor() throws(DomainError<ControlReason>) -> LiveEffectExecutor {
        if let executor { return executor }
        do throws(DomainError<WindowServerReason>) {
            let session = try WindowServerSession(stateDirectory: stateDirectory, clock: clock)
            _ = try session.parkRegistry.recoverPendingJournal()
            let executor = LiveEffectExecutor(session: session, hud: hud, logger: logger, clock: clock)
            self.executor = executor
            return executor
        } catch {
            throw DomainError<ControlReason>(subject: error.subject, reason: .windowServer(error))
        }
    }

    private func scheduleStashRevealTask(windowID: CGWindowID, delay: Duration) {
        stashRevealTasks.removeValue(forKey: windowID)?.cancel()
        let activeClock = clock
        stashRevealTasks[windowID] = Task { [weak self] in
            do {
                try await activeClock.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await completeStashReveal(windowID: windowID)
        }
    }

    private func completeStashReveal(windowID: CGWindowID) async {
        stashRevealTasks.removeValue(forKey: windowID)
        _ = await dispatch(.stashRevealDue(windowID: windowID))
    }
}
