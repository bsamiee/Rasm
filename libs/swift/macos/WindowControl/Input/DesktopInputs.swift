internal import AppIntents
internal import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import Clocks
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
internal import HIDDevices
internal import IdentifiedCollections
internal import Keyboard
internal import Logging
internal import OrderedCollections
internal import Pointer
internal import Privacy
internal import ServiceLifecycle
internal import System
internal import Tagged
internal import Trackpad
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

struct DesktopInputs {
    @MainActor final class Console {
        var awake = true
        var active = true
        private var suspended = false
        private var availability: LoginSession.Availability?

        nonisolated init() {}

        var available: Bool { availability == .available }
        var secured: Bool { !available || CGEventSource.isSecureInputEnabled }

        func setSuspended(_ suspended: Bool, for hotkeys: HotkeyRegistrar?) -> [SystemShortcut: GlobalHotKey.Availability] {
            self.suspended = suspended
            hotkeys?.setSuspended(suspended || !available)
            return hotkeys?.registrationAvailability ?? [:]
        }

        func revoke(_ router: EventTapRouter?, hotkeys: HotkeyRegistrar?) {
            availability = nil
            router?.setCondition(.onConsole, isMet: false)
            hotkeys?.setSuspended(true)
        }

        func refresh(_ router: EventTapRouter, hotkeys: HotkeyRegistrar, logger: Logging.Logger, stop: Deferred<WindowController.Shutdown, Never>) -> Bool {
            let reading = Result { () throws(DesktopError) -> LoginSession.Availability in awake && active ? try LoginSession.currentAvailability() : .notOnConsole }
            switch reading {
            case .failure(let error): logger.warning("Could not read the login session", error: error)
            case .success: ()
            }
            let next = reading.success ?? .notOnConsole
            switch next {
            case _ where stop.isResolved || Task.isCancelled || availability == next: return false
            case .available:
                router.update { $0.secureInputActive = true }
                router.setCondition(.onConsole, isMet: true)
                hotkeys.setSuspended(suspended)
            case .displayAsleep, .notOnConsole, .screenLocked: revoke(router, hotkeys: hotkeys)
            }
            availability = next
            return true
        }
    }

    var registrar: HotkeyRegistrar?
    fileprivate var devices: (tap: EventTapRouter, multitouch: MultitouchRecognizer, keyboards: DeviceWatch)?
    var tap: EventTapRouter? { devices?.tap }
    var multitouch: MultitouchRecognizer? { devices?.multitouch }
    var layouts: [KeyboardLayout]? { didSet { shortcuts = nil } }
    private var shortcuts: (bindings: [SystemWindowCommand: KeyChord], resolved: OrderedDictionary<SystemShortcut, SystemWindowCommand>)?
    var registrations: [SystemShortcut: GlobalHotKey.Availability] = [:]
    var shortcutError: WindowControlError?
    var tapError: WindowControlError?
    fileprivate var trackpadError: WindowControlError?
    var drags = DragConfirmation()
    fileprivate var isInstalled = false
    fileprivate let console = Console()
    fileprivate let recovery = Broadcast<Duration>()
    fileprivate var revision: UInt64 = 0

    fileprivate var needsBindings: Bool { shortcutError != nil || registrations.values.contains(.cancelled) }
    fileprivate var needsRegistration: Bool {
        registrations.values.contains { status in
            switch status {
            case .unavailable, .sharingConflict, .unmapped: true
            default: false
            }
        }
    }

    func availability(of shortcuts: BindingStore<SystemShortcut>) -> DesktopInputAvailability {
        let permissions: [Permission] = [.accessibility, .listenEvent, .screenCapture]
        return DesktopInputAvailability(
            admitsHeldSwitcher: tap?.admitsHeldInput == true, trackpadCount: multitouch?.activeDeviceCount ?? 0, shortcuts: shortcuts, registrations: registrations, shortcutError: shortcutError,
            eventTapError: tapError, trackpadError: trackpadError, permissions: Dictionary(uniqueKeysWithValues: permissions.map { permission in (permission, permission.status()) }))
    }

    mutating func project(_ state: DesktopState) {
        switch tap {
        case let tap?:
            let configuration = state.settings.overlays.switcher
            let bindings = configuration.commandShortcuts
            let resolved = shortcuts.flatMap { cached in cached.bindings == bindings ? cached.resolved : nil } ?? configuration.switcherShortcuts(on: layouts ?? [])
            shortcuts = (bindings, resolved)
            tap.project(state, shortcuts: resolved)
        case nil: ()
        }
    }

    mutating func refreshDevices(_ policy: MultitouchPolicy) -> WindowControlError? {
        switch multitouch {
        case let coordinator? where isInstalled:
            trackpadError = WindowControlError.failure { () throws(WindowControlError) in try coordinator.configure(policy) }
            return trackpadError
        default: return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowController {
    func observeDesktop() async throws(WindowControlError) {
        try requireOpen()
        unsafe AppDependencyManager.shared.add { [weak self, ready, stop] () async throws(any Error) -> WindowController in
            try await ready?.value()
            try WindowControlError.require(!stop.isResolved, .windowServer(.notOpen))
            return try WindowControlError.require(self, or: .windowServer(.notOpen))
        }
        let session = try await withDesktop { () async throws(WindowControlError) in try await liveSession() }
        let watch = try WindowControlError.catching { try WindowSubscription(session.connection.notifications(for: Set(WindowServerNotification.allCases))) }
        let (activeSpaces, trigger) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observer.windows = watch
        defer {
            observer.end(watch)
            trigger.finish()
        }
        let topology = try WindowControlError.catching { try DisplayTopology.changes(on: session.connection, including: activeSpaces) }
        let host = merge(await WindowServerSession.workspaceEvents(excluding: ownPID), KeyboardLayout.layoutChanges.map(DesktopEvent.keyboardLayoutChanged))
        let keyboards = await UserKeyMappings.discovery()
        defer { keyboards.cancel() }
        let trackpads = await MultitouchDevice.discovery()
        defer { trackpads.cancel() }
        let (keyboardWatch, trackpadWatch) = (DeviceWatch(keyboards), DeviceWatch(trackpads))
        let refresh: @Sendable () async -> DeviceRefreshPolicy = { await self.state.settings.input.deviceRefresh }
        try WindowControlError.require(current(watch: watch.id), .cancelled)
        let permissions = [Permission.accessibility, .listenEvent].filter(requesting.contains)
        let denied = permissions.isEmpty ? [] : await Permission.request(permissions)
        denied.forEach { error in logger.warning("\(error)") }
        try WindowControlError.require(current(watch: watch.id), .cancelled)
        let events = Broadcast<InputEvent>()
        let hotkeys = await HotkeyRegistrar(broadcast: events, journal: stateDirectory.map(Self.systemOverrides), recovery: recovery, clock: clock)
        try WindowControlError.require(current(watch: watch.id), .cancelled)
        let capacity = state.settings.input.eventBufferCapacity
        let router = EventTapRouter(
            broadcast: events, policy: state.settings.input.eventTap, context: TapContext(secureInputActive: true, missionControlActive: state.isMissionControlActive, desktop: .init(state)),
            inputFilters: inputFilters, capacity: capacity, acceptsHeldKeys: { [weak hotkeys] in GlobalHotKey.acceptsInput && hotkeys?.acceptsInput == true }, clock: clock,
            raise: { [weak self] request async throws(WindowControlError) in try await self?.raise(request) ?? false })
        router.setCondition(.onConsole, isMet: false)
        router.setCondition(.accessible, isMet: false)
        let coordinator = MultitouchRecognizer(
            client: .live { [weak self] origin in await self?.confirmsRegion(of: origin) == true }, watch: trackpadWatch, policy: state.settings.input.multitouch, broadcast: events,
            projection: router.desktop.projection, observeContacts: observeContacts, capacity: capacity,
            sendersChanged: { [weak router] senders in router?.update { context in context.gestureSenders = senders } }, terminated: { [weak router] gesture in router?.recordAppGesture(gesture) })
        router.connect(coordinator)
        inputs.devices = (router, coordinator, keyboardWatch)
        let workspace = NSWorkspace.shared.notificationCenter
        let (refreshes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let console = inputs.console
        let sleep = workspace.addObserver(of: NSWorkspace.self, for: .willSleep) { [weak router, weak hotkeys] _ in
            console.awake = false
            console.revoke(router, hotkeys: hotkeys)
            signal.yield()
        }
        let wake = workspace.addObserver(of: NSWorkspace.self, for: .didWake) { _ in
            console.awake = true
            signal.yield()
        }
        let resign = workspace.addObserver(of: NSWorkspace.self, for: .sessionDidResignActive) { [weak router, weak hotkeys] _ in
            console.active = false
            console.revoke(router, hotkeys: hotkeys)
            signal.yield()
        }
        let resume = workspace.addObserver(of: NSWorkspace.self, for: .sessionDidBecomeActive) { _ in
            console.active = true
            signal.yield()
        }
        let buffered = events.stream(bufferingNewest: capacity) { event in DesktopEvent.input(event).coalescingKey }
        let controls = buffered.prefix { [stop] _ in !Task.isCancelled && !stop.isResolved }.desktopEvents(
            onDrop: { [weak router, logger] count in
                router?.interrupt()
                logger.warning("Missed \(count) desktop events. Cancelling the interrupted interaction.")
            }, mapping: DesktopEvent.input)
        let moves = router.pointerMoves.stream(bufferingPolicy: .bufferingNewest(1)).map(DesktopEvent.input)
        let local = merge(merge(controls, moves), feedback.stream(), host)
        let (native, notices) = AsyncStream<DesktopEvent>.makeStream()
        let socket = state.settings.socket
        let failure = await withTaskGroup(of: WindowControlError?.self) { group in
            group.addTask { [stop] in
                await watch.retries.prefix { _ in !stop.isResolved && !Task.isCancelled }.forEach { _ in await self.retryWindowWatch(in: session, watch: watch.id) }
                return nil
            }
            group.addTask { [stop] in
                defer { notices.finish() }
                return await WindowControlError.failure { () async throws(WindowControlError) in
                    try await WindowControlError.catching {
                        try await watch.events.prefix { _ in !Task.isCancelled && !stop.isResolved }.forEach { change in
                            session.wallpaper.invalidate(for: change, on: session.connection)
                            await self.receiveInputCondition(change, watch: watch.id, refreshing: signal)
                            switch change {
                            case .activeSpaceChanged: trigger.yield()
                            default: notices.yield(.windowServer(change))
                            }
                        }
                    }
                }
            }
            group.addTask { [stop] in
                await WindowControlError.failure { () async throws(WindowControlError) in
                    try await self.installInputs(hotkeys, observing: trackpadWatch, watch: watch.id)
                    let events = merge(native, topology.map(DesktopEvent.init), local).coalesced(by: \.coalescingKey, limit: capacity).cancelOnGracefulShutdown()
                    await events.prefix { _ in !stop.isResolved && !Task.isCancelled }.forEach { event in await self.receive(event, from: session, watch: watch.id) }
                }
            }
            async let _: Void = follow("trackpads") { () async throws(any Error) in
                defer { coordinator.stop() }
                try await trackpadWatch.follow(clock: self.clock, policy: refresh, applying: { change in coordinator.devicesChanged(change) }, refreshing: { await self.refreshTrackpads() })
            }
            async let _: Void = follow("keyboards") { () async throws(any Error) in
                try await keyboardWatch.follow(
                    clock: self.clock, policy: refresh, applying: { change in await self.keyboardChanged(change, for: hotkeys) }, refreshing: { await self.refreshKeyboards() })
            }
            async let _: Void = follow("the login session") { () async throws(any Error) in
                try await LoginSession.systemEvents().prefix { _ in !Task.isCancelled && !self.stop.isResolved }.forEach { _ in signal.yield() }
            }
            async let _: Void = monitorInputs(refreshingOn: refreshes)
            switch stateDirectory {
            case let directory? where socket.enabled:
                group.addTask { [logger] in
                    await WindowControlError.failure { () async throws(WindowControlError) in
                        try await self.serve(at: directory.appending("window-control.sock"), socket, onDrop: { error in logger.warning("\(error)") })
                    }
                }
            default: ()
            }
            let first = await withTaskCancellationHandler {
                await group.next()
            } onCancel: { [stop] in
                stop.resolve(.ended)
                router.setCondition(.onConsole, isMet: false)
            }
            stop.resolve(.ended)
            stopInputs()
            group.cancelAll()
            workspace.removeObserver(sleep)
            workspace.removeObserver(wake)
            workspace.removeObserver(resign)
            workspace.removeObserver(resume)
            signal.finish()
            observer.end(watch)
            await console.revoke(router, hotkeys: hotkeys)
            var failures = [first.flatMap(\.self)]
            while let failure = await group.next() { failures.append(failure == .cancelled ? nil : failure) }
            return WindowControlError(failures)
        }
        await withTaskCancellationShield {
            await router.finish()
            await coordinator.finish()
        }
        try failure?.raise()
    }

    private func follow(_ subject: String, _ observation: @Sendable () async throws(any Error) -> Void) async {
        do { try await observation() } catch where Task.isCancelled { return } catch { logger.warning("Stopped observing \(subject)", error: error) }
    }

    // --- [INSTALLATION] ----------------------------------------------------------------

    func stopInputs() {
        let devices = inputs.devices.take()
        inputs.isInstalled = false
        devices?.tap.stop()
        devices?.multitouch.stop()
        inputs.recovery.finish()
    }

    public func setShortcutsSuspended(_ suspended: Bool) async {
        await observe { () async throws(WindowControlError) in
            let registrations = await inputs.console.setSuspended(suspended, for: inputs.registrar)
            try requireOpen()
            inputs.registrations = registrations
            inputs.tap?.cancelSwitcher()
        }
    }

    func configureHotKeys(_ settings: WindowSettings, compensating: Bool = false) async throws(WindowControlError) -> BindingStore<SystemShortcut>? {
        switch inputs.registrar {
        case nil: return nil
        case let hotkeys?:
            let evidence = inputs.devices?.keyboards.evidence()
            let configure = { @MainActor [tap = inputs.tap, layouts = inputs.layouts, console = inputs.console, stop] () throws(WindowControlError) in
                try WindowControlError.checkCancellation()
                try WindowControlError.require(!stop.isResolved, .windowServer(.notOpen))
                let bindings = try hotkeys.configure(
                    bindings: settings.bindings, input: settings.input, eventTap: tap, layouts: layouts, onConsole: console.available, compensating: compensating,
                    whileCurrent: { !stop.isResolved && evidence?() != false })
                return (bindings, hotkeys.registrationAvailability)
            }
            do throws(WindowControlError) {
                let (bindings, registrations) = try await configure()
                try WindowControlError.require(!stop.isResolved && inputs.registrar === hotkeys, .windowServer(.notOpen))
                (inputs.shortcutError, inputs.registrations) = (nil, registrations)
                return bindings
            } catch {
                inputs.shortcutError = error
                throw error
            }
        }
    }

    private func installInputs(_ hotkeys: HotkeyRegistrar, observing trackpads: DeviceWatch, watch: UUID) async throws(WindowControlError) {
        await trackpads.caughtUp()
        await inputs.devices?.keyboards.caughtUp()
        let router = try WindowControlError.require(inputs.tap, or: .cancelled)
        let layouts = await KeyboardLayout.layouts()
        _ = await inputs.console.refresh(router, hotkeys: hotkeys, logger: logger, stop: stop)
        try await withDesktop { () async throws(WindowControlError) in
            try WindowControlError.require(current(watch: watch), .cancelled)
            (inputs.registrar, inputs.layouts) = (hotkeys, layouts)
            do throws(WindowControlError) {
                let bindings = try await configureHotKeys(state.settings)
                try WindowControlError.require(current(watch: watch), .cancelled)
                state.bindings = bindings ?? state.bindings
            } catch where !current(watch: watch) { throw .cancelled } catch {
                logger.warning("Desktop shortcuts unavailable", error: error)
                inputs.project(state)
            }
            inputs.isInstalled = true
        }
        await openEventTap()
        try WindowControlError.require(current(watch: watch), .cancelled)
        await refreshTrackpads()
    }

    // --- [EVENT_TAP] -------------------------------------------------------------------

    func configureEventTap() async -> WindowControlError? {
        inputs.recovery.yield(state.settings.input.eventTap.recoveryDelay)
        return await openEventTap()
    }

    @discardableResult private func openEventTap() async -> WindowControlError? {
        switch inputs.tap {
        case let router? where inputs.isInstalled && !stop.isResolved && !Task.isCancelled:
            inputs.revision &+= 1
            let opening = (router.id, inputs.revision)
            let secured = await inputs.console.secured
            switch inputs.tap {
            case let tap? where opening == (tap.id, inputs.revision) && !stop.isResolved && !Task.isCancelled:
                let previous = inputs.tapError
                let running = tap.isRunning
                let failure = WindowControlError.failure { () throws(WindowControlError) in try tap.start(policy: state.settings.input.eventTap, secureInputActive: secured) }
                switch failure {
                case let error?:
                    inputs.tapError = error
                    logger.warning("Desktop event tap could not adopt the requested settings", error: error)
                case nil where tap.isRunning:
                    switch previous {
                    case .eventTapCutOff? where running: ()
                    case .some, nil: inputs.tapError = nil
                    }
                case nil: ()
                }
                return failure
            default: return nil
            }
        default: return nil
        }
    }

    private func monitorInputs(refreshingOn changes: AsyncStream<Void>) async {
        let intervals = inputs.recovery.stream(initial: [state.settings.input.eventTap.recoveryDelay], bufferingPolicy: .bufferingNewest(1))
        let ticks = intervals.removeDuplicates().flatMapLatest { [clock] delay in AsyncTimerSequence(interval: delay, clock: clock) }
        let refreshes = merge(changes, ticks.map { _ in () })
        do throws(PrivacyError) {
            let readings = try Permission.observe([.accessibility], requiringAll: true, refreshingOn: refreshes).changes
            await readings.prefix { [stop] _ in !stop.isResolved && !Task.isCancelled }.forEach { statuses in await refreshInputs(statuses[.accessibility]) }
        } catch {
            logger.warning("Stopped observing Accessibility", error: error)
            await chain(CollectionOfOne(()).async, refreshes).prefix { [stop] _ in !stop.isResolved && !Task.isCancelled }.forEach { _ in await refreshInputs(Permission.accessibility.status()) }
        }
    }

    private func refreshInputs(_ accessibility: Permission.Status?) async {
        inputs.tap?.setCondition(.accessible, isMet: accessibility == .granted)
        switch (inputs.tap, inputs.registrar) {
        case (let router?, let hotkeys?) where inputs.isInstalled:
            let changed = await inputs.console.refresh(router, hotkeys: hotkeys, logger: logger, stop: stop)
            await openEventTap()
            switch inputs.devices {
            case .some where changed || inputs.needsBindings: await refreshKeyboards()
            case .some where inputs.needsRegistration && !stop.isResolved && !Task.isCancelled: await GlobalHotKey.retryUnavailable()
            default: ()
            }
            switch inputs.trackpadError {
            case .some: await refreshTrackpads()
            case nil: ()
            }
        default: ()
        }
    }

    private func receiveInputCondition(_ change: WindowServerEvent, watch: UUID, refreshing signal: AsyncStream<Void>.Continuation) async {
        let isCurrent = current(watch: watch)
        switch change {
        case .secureInputChanged(true) where isCurrent:
            inputs.revision &+= 1
            inputs.tap?.update { context in context.secureInputActive = true }
        case .secureInputChanged(false) where isCurrent: signal.yield()
        case .missionControlChanged(let active) where isCurrent: inputs.tap?.update { context in context.missionControlActive = active }
        case .window(let id, .moved) where isCurrent: await hud.followBorder(of: id)
        default: ()
        }
    }

    private func raise(_ request: EventTapRouter.Raise) async throws(WindowControlError) -> Bool {
        try await withDesktop { () async throws(WindowControlError) -> Bool in
            let tap = inputs.tap
            let isPending: @Sendable () -> Bool = { [stop] in !stop.isResolved && !Task.isCancelled && tap?.remaining(for: request) != nil }
            let window = isPending() ? state.current(request.window) : nil
            let pointed = try window.flatMap { window throws(WindowControlError) -> WindowRecord? in try WindowControlError.catching { try session?.pointed(window, at: request.location) } }
            switch (window, session, pointed, tap?.remaining(for: request)) {
            case (let window?, let session?, let pointed?, let remaining?):
                let (policy, isHandoff) = (state.policy, state.handsOffFocus(to: window))
                try await WindowControlError.catching { try await session.focus(pointed, raises: true, isHandoff: isHandoff, under: policy, within: remaining, whileCurrent: isPending) }
                return isPending() && acceptFocus(of: window)
            default: return false
            }
        }
    }

    private func acceptFocus(of window: WindowSnapshot) -> Bool {
        state.acceptFocus(of: window, by: application(owning: window))
        return true
    }

    func application(owning window: WindowSnapshot) -> RunningApplication? { window.pid == ownPID ? nil : window.process.flatMap { process in try? RunningApplication(process) } }

    // --- [KEYBOARDS] -------------------------------------------------------------------

    private func keyboardChanged(_ change: HIDDiscovery.Change, for hotkeys: HotkeyRegistrar) async {
        do throws(WindowControlError) {
            switch change {
            case .removed where !Task.isCancelled && !stop.isResolved: try await hotkeys.setKeyboardServicePresent(WindowControlError.catching { try UserKeyMappings.hasKeyboardService })
            case .matched, .removed: ()
            }
        } catch { logger.warning("Keyboard service loss remains unresolved", error: error) }
    }

    @discardableResult private func refreshKeyboards() async -> Bool {
        do throws(WindowControlError) {
            return try await withDesktop { () async throws(WindowControlError) in
                switch (inputs.devices, inputs.registrar) {
                case (let devices?, let hotkeys?) where inputs.isInstalled:
                    let evidence = devices.keyboards.evidence()
                    let isCurrent: @Sendable () -> Bool = { [stop] in !stop.isResolved && !Task.isCancelled && evidence() }
                    let bindings = inputs.needsBindings
                    let remap = { @MainActor [console = inputs.console, policy = state.settings.input.hyperKey] () throws(WindowControlError) in
                        try WindowControlError.require(isCurrent(), .cancelled)
                        try hotkeys.setKeyboardServicePresent(WindowControlError.catching { try UserKeyMappings.hasKeyboardService })
                        switch policy {
                        case _ where bindings && console.available: ()
                        default: try hotkeys.remap(policy, onConsole: console.available, whileCurrent: isCurrent)
                        }
                    }
                    try await remap()
                    try requireOpen()
                    let shortcuts = bindings ? try await configureHotKeys(state.settings) : nil
                    switch shortcuts {
                    case let shortcuts? where isCurrent(): state.bindings = shortcuts
                    default: ()
                    }
                    return isCurrent()
                default: return false
                }
            }
        } catch where Task.isCancelled || stop.isResolved { return true } catch {
            inputs.shortcutError = error
            logger.warning("Desktop shortcuts could not follow the keyboards or the login session", error: error)
            return false
        }
    }

    // --- [TRACKPADS] -------------------------------------------------------------------

    @discardableResult private func refreshTrackpads() async -> Bool {
        do throws(WindowControlError) {
            return try await withDesktop { () async throws(WindowControlError) in
                try inputs.refreshDevices(state.settings.input.multitouch)?.raise()
                return inputs.isInstalled
            }
        } catch where Task.isCancelled || stop.isResolved { return true } catch {
            logger.warning("Trackpads could not be opened", error: error)
            return false
        }
    }

    private func confirmsRegion(of origin: TrackpadGestureEvent.Origin) async -> Bool {
        do throws(WindowControlError) {
            switch origin.region {
            case _ where !inputs.isInstalled || stop.isResolved || Task.isCancelled: return false
            case .anywhere: return true
            case .titlebar(let height):
                let record = try WindowControlError.catching { try session?.connection.window(at: origin.location, reading: []) }
                return record.map { record in record.acceptsPointerInput && origin.target?.matches(record) == true && (0...max(0, height)).contains(origin.location.y - record.bounds.minY) } == true
            case .titleElement:
                let titled = try await hit(at: origin.location)?.titled
                return !stop.isResolved && !Task.isCancelled && titled.flatMap { window in origin.target.map(window.matches) } == true
            }
        } catch {
            logger.warning("Could not resolve the trackpad gesture region", error: error)
            return false
        }
    }

    // --- [DRAG_TARGETS] ----------------------------------------------------------------

    func refreshDragTargets() throws(WindowControlError) {
        let input = state.settings.input
        let selection: WindowSelection = inputs.tap != nil && input.eventTap.drag != nil ? .onscreen : .ids([])
        let records = try WindowControlError.catching { try session?.connection.windows(selection, excludingDesktopElements: true, matching: input.windows, reading: [.spaces]) }
        let targets = records?.filter(state.acceptsDragTarget).elements ?? []
        inputs.tap?.update { context in context.windows = targets }
    }
}

extension AsyncSequence where Self: Sendable, Failure == Never {
    func desktopEvents<Input: Sendable>(onDrop: @escaping @Sendable (Int) -> Void, mapping: @escaping @Sendable (Input) -> DesktopEvent) -> some AsyncSequence<DesktopEvent, Never> & Sendable
    where Element == (missed: Int, element: Input) {
        flatMap { missed, element -> AsyncSyncSequence<[DesktopEvent]> in
            switch missed {
            case 0: return [mapping(element)].async
            default:
                onDrop(missed)
                return [.interactionCancelled, mapping(element)].async
            }
        }
    }
}

extension DesktopState {
    func acceptsDragTarget(_ window: WindowRecord) -> Bool {
        let id = WindowSnapshot.ID(rawValue: window.id)
        return windows[id]?.matches(window) == true && !isParked(id) && window.ownerPID != ProcessInfo.processInfo.processIdentifier && window.acceptsPointerInput && !window.tags.contains(.fullscreen)
            && window.matches(visibleSpaces: activeSpaceByDisplay.values)
    }
}
