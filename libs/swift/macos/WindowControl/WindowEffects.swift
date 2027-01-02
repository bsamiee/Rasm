internal import Algorithms
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import Logging
internal import OrderedCollections
internal import Pointer
internal import Processes
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension WindowController {
    struct Operations: Sendable {
        var write: @Sendable ([FrameWriteRequest], DesktopState, WindowMotion, FrameWritePolicy) async -> (report: FrameWriteReport, failures: [WindowServerError]) = { _, _, _, _ in
            (FrameWriteReport(), [.refused])
        }
        var activate: @Sendable (NativeSpaceTarget, UUID?, Duration) async throws(WindowServerError) -> (NativeSpaceSwitch, SpaceLayout) = { _, _, _ throws(WindowServerError) in throw .refused }
        var launch: @Sendable (WorkspaceLaunchTarget, String) async throws(ApplicationError) -> ProcessInstance = { _, _ throws(ApplicationError) in throw .refused }
        var perform: @Sendable (DesktopEffect, DesktopState, @escaping @Sendable () -> Bool) async throws(WindowControlError) -> Void = { _, _, _ throws(WindowControlError) in
            throw .windowServer(.refused)
        }
        var hover: @Sendable (WindowSnapshot, pid_t?) async throws(WindowControlError) -> Bool = { _, _ in false }
        var hit: @Sendable (CGPoint, DesktopState) async throws(WindowControlError) -> Hit? = { _, _ in nil }
        var isCurrent: @Sendable (Display.Configuration) -> Bool = { _ in false }
        var read: @Sendable (WindowSnapshot, WindowRecord.Fields) throws(WindowServerError) -> WindowRecord = { _, _ throws(WindowServerError) in throw .refused }
        var move: @Sendable (WindowRecord, SpaceRecord.ID, SpaceRecord.ID, Duration) async throws(WindowServerError) -> [CGWindowID: [SpaceRecord.ID]] = { _, _, _, _ throws(WindowServerError) in
            throw .refused
        }
        var topology: @Sendable () async throws(WindowServerError) -> (SpaceLayout, [ManagedDisplayRecord]) = { () throws(WindowServerError) in throw .refused }
        var submit: @Sendable (SystemWindowCommand, WindowRecord) async throws(WindowServerError) -> Void = { _, _ throws(WindowServerError) in throw .refused }
    }

    struct Delivery {
        var submitted: [WindowSnapshot.ID: SystemWindowCommand] = [:]
        var minimizationChanged: [UUID: Bool] = [:]
        var frames: [WindowFrameChange] = []
        var placement: WorkspacePlacementProgress?
        var spaceSwitch: NativeSpaceSwitch?
        var movedToSpace: SpaceRecord.ID?
    }

    private struct Transaction {
        let event: DesktopEvent
        let isCurrent: @Sendable () -> Bool
        var source: DesktopState
        var next: DesktopState
        var saved: WindowSettings
        var delivery = Delivery()
        var failures: [WindowControlError] = []
        var arrivals: [WindowSnapshot] = []
        var departures: [DesktopEvent] = []
        var unconfirmed: [CGWindowID] = []
        var restored: OrderedSet<LogicalWorkspaceKey> = []
        var isFocusAccepted = false

        init(_ event: DesktopEvent, from state: DesktopState, whileCurrent isCurrent: @escaping @Sendable () -> Bool) {
            (self.event, self.isCurrent, source, next, saved) = (event, isCurrent, state, state, event[case: \.settingsChanged] ?? state.settings)
        }

        var writing: (motion: WindowMotion, policy: FrameWritePolicy) {
            let isTracking = event.is(\.stripMotionTick) || next.interactionMode.is(\.dragging) || next.interactionMode.is(\.swiping)
            return isTracking ? (.instant, next.policy.trackingFrameWrite) : (next.settings.motion, next.policy.frameWrite)
        }

        func requireCurrent() throws(WindowControlError) { try WindowControlError.require(isCurrent(), .cancelled) }

        mutating func withdrawFocus(awaiting effects: [DesktopEffect]) {
            let requested = effects.compactMap { effect in effect[case: \.focusWindow]?.window.id }
            (next.focusedWindowID, next.nextMRURank) = requested.isEmpty ? (next.focusedWindowID, next.nextMRURank) : (source.focusedWindowID, source.nextMRURank)
            requested.forEach { id in next.windows[id]?.mruRank = source.windows[id]?.mruRank ?? 0 }
        }

        mutating func observeSources(of writing: [CGWindowID: Int]) {
            let observed = writing.isEmpty ? [] : event[case: \.windowsObserved] ?? []
            let ranked = observed.lazy.filter { writing[$0.id.rawValue] != nil }.compactMap { [windows = next.windows] observed in
                windows[observed.id].flatMap { current in
                    let window = observed.with { $0.creationRank = current.creationRank }
                    return current.matches(window) ? window : nil
                }
            }
            ranked.forEach { window in
                let isHeld = source.windows.updateValue(window, forKey: window.id)?.creationRank == window.creationRank
                source.managed[window.id] = isHeld ? source.managed[window.id] : nil
                source.edgeHidden[id: window.id] = isHeld ? source.edgeHidden[id: window.id] : nil
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowController {
    // --- [TRANSACTIONS]

    @discardableResult func apply(_ event: DesktopEvent, reconciling workspaces: OrderedSet<LogicalWorkspaceKey> = []) async throws(WindowControlError) -> Delivery {
        let gesture = event[case: \.input]?[case: \.trackpadGesture]
        let isCancellation = gesture?.phase == .cancelled
        let isCurrent: @Sendable () -> Bool = { [multitouch = inputs.multitouch, stop] in
            gesture.map { gesture in isCancellation || !stop.isResolved && !Task.isCancelled && multitouch?.isCurrent(gesture) != false } ?? true
        }
        switch gesture {
        case let gesture? where isCancellation && state.activeGesture?.session.matches(gesture.session) != true: return Delivery()
        case let gesture? where !isCurrent():
            await withdraw(gesture)
            return Delivery()
        case .some, nil:
            var transaction = Transaction(event, from: state, whileCurrent: isCurrent)
            do throws(WindowControlError) { try await deliver(&transaction, reconciling: workspaces) } catch where isCurrent() { throw error } catch {
                await withdraw(gesture)
                throw error
            }
            return transaction.delivery
        }
    }

    func withdraw(_ gesture: TrackpadGestureEvent?) async {
        let isHeld = gesture.map { gesture in state.activeGesture?.session.matches(gesture.session) == true } == true
        await apply(observations: isHeld ? [.interactionCancelled] : [])
    }

    private func deliver(_ transaction: inout Transaction, reconciling workspaces: OrderedSet<LogicalWorkspaceKey>) async throws(WindowControlError) {
        let reduced = try await reduce(&transaction)
        inputs.tap?.resolveRadial(transaction.event[case: \.input]?[case: \.radial], in: transaction.next)
        let planned = reduced + workspaces.flatMap { key in transaction.next.reconcile(key) }
        inputs.tap?.recordAppGesture(transaction.next.activeGesture.flatMap { gesture in gesture.phase == .began && transaction.event == .input(.trackpadGesture(gesture)) ? gesture : nil })
        let actions = await changeSpaces(planned, in: &transaction)
        transaction.withdrawFocus(awaiting: actions)
        let (remaining, required) = actions.partitioned(by: \.isPrerequisite)
        do throws(WindowControlError) { try await prepare(required, in: &transaction) } catch { throw abandon(transaction, after: error) }
        let (writing, selected) = Self.selectingFrameWrites(in: remaining)
        transaction.observeSources(of: writing)
        let settled = transaction.arrivals.filter { window in writing[window.id.rawValue] == nil }
        transaction.failures += confirm(settled, in: &transaction.next)
        let interim = await WindowControlError.failure { () async throws(WindowControlError) in
            try transaction.requireCurrent()
            try await show(transaction.next.interactionOverlays(retaining: shown), in: transaction.next)
        }
        transaction.failures += [interim].compactMap(\.self)
        let placements = transaction.next.pendingWorkspacePlacement?.writes ?? [:]
        await selected.async.forEach { effect in await deliver(effect, in: &transaction, placing: placements) }
        let isWritten = transaction.isCurrent() && supplied == nil && transaction.failures.isEmpty && !transaction.delivery.frames.isEmpty
        await hud.announce(isWritten ? transaction.next.command(boundTo: transaction.event).map { command in String(localized: command.descriptor.title) } : nil)
        try await transaction.isCurrent() ? commit(&transaction) : withdrawSubmitted(transaction)
        try WindowControlError(transaction.failures)?.raise()
    }

    private func reduce(_ transaction: inout Transaction) async throws(WindowControlError) -> [DesktopEffect] {
        var started: WorkspacePlacementPlan?
        let effects = transaction.next.reduce(transaction.event) { plan in
            started = plan
            return nil
        }
        let located: WorkspaceLayoutSnapshot? =
            switch started {
            case let plan?: await layoutPersistence?.located(plan.layout) ?? plan.layout
            case nil: nil
            }
        try transaction.requireCurrent()
        let placement = try located.map { layout throws(WindowControlError) in
            try WindowControlError.checkCancellation()
            try WindowControlError.require(!stop.isResolved && transaction.next.pendingWorkspacePlacement?.revision == started?.revision && layout.id == started?.layout.id, .cancelled)
            return transaction.next.placeWorkspaceLayout(layout)
        }
        transaction.next.radialExtents = transaction.event.changesMenuExtent && supplied == nil ? await hud.menuExtents(in: transaction.next) : transaction.next.radialExtents
        return placement.map { placement in effects + placement } ?? effects
    }

    private func commit(_ transaction: inout Transaction) async throws(WindowControlError) {
        let previous = exchange(&state, with: transaction.next)
        transaction.delivery.placement = previous.workspacePlacementRevision == transaction.next.workspacePlacementRevision ? nil : transaction.next.pendingWorkspacePlacement?.progress
        defer { schedule() }
        let departed = previous.windows.keys.filter { id in transaction.next.windows[id] == nil }
        inputs.tap?.update { context in departed.forEach { id in context.replace(id.rawValue, with: nil) } }
        followWindows()
        let unshown = await WindowControlError.failure { () async throws(WindowControlError) in try await show(state.overlays, in: state) }
        let unsaved = WindowControlError.failure { () throws(WindowControlError) in try saveZones(of: transaction)?.raise() }
        let departures = transaction.departures
        transaction.failures += [unshown, unsaved].compactMap(\.self)
        transaction.failures += departures.isEmpty ? [] : await withTaskCancellationShield { await apply(observations: departures) }
        do throws(WindowControlError) {
            try await reconcileFocus(transaction.unconfirmed, restoring: transaction.restored)
            try await transaction.next.workspacePlacementFeedback(since: previous).async.forEach { effect async throws(WindowControlError) in try await perform(effect, in: transaction.next) }
        } catch { logger.error("\(error)") }
        let chose = transaction.event[case: \.input]?[case: \.switcher]?.choosesCandidate == true
        await session?.presentSwitcherActivationFailure(chose ? transaction.failures.first : nil, from: previous.interactionMode[case: \.switcher], in: transaction.next)
    }

    // --- [WITHDRAWAL]

    private func abandon(_ transaction: Transaction, after error: WindowControlError) -> WindowControlError {
        let disagreements = confirm(transaction.arrivals, in: &state)
        state.activeSpaceByDisplay = transaction.delivery.spaceSwitch == nil ? state.activeSpaceByDisplay : transaction.next.activeSpaceByDisplay
        return WindowControlError(transaction.failures + [error] + disagreements) ?? error
    }

    private func withdrawSubmitted(_ transaction: Transaction) async throws(WindowControlError) {
        let failure = abandon(transaction, after: .cancelled)
        observer.reread()
        _ = await withTaskCancellationShield { await apply(observations: transaction.departures) }
        try await show(state.overlays, in: state)
        throw failure
    }

    // --- [SPACES]

    private func changeSpaces(_ planned: [DesktopEffect], in transaction: inout Transaction) async -> [DesktopEffect] {
        var actions: [DesktopEffect] = []
        await planned.async.forEach { effect in
            do throws(WindowControlError) {
                switch effect {
                case _ where !transaction.isCurrent(): return
                case .switchNativeSpace(let target): actions += try await switchSpace(to: target, effect, in: &transaction)
                case .moveToSpace(let window, let display, let target):
                    let moved = try await move(window, as: effect, on: display, in: transaction) { operations, origin throws(WindowServerError) in
                        let (layout, displays) = try await operations.topology()
                        let uuid = display.configuration.registeredUUID ?? displays.first { managed in managed.displayUUID == display.uuid }?.displayUUID
                        return try layout.display(for: target, on: uuid, in: displays).spaceID(for: target, from: origin)
                    }
                    switch moved {
                    case .success(let record):
                        transaction.delivery.movedToSpace = record.spaceIDs?.first
                        transaction.arrivals.append(window.with { window in window.spaceID = record.spaceIDs?.first ?? window.spaceID })
                    case .failure(let refusal):
                        transaction.next.windows[window.id]?.nativeMembershipConfirmed = false
                        throw refuse(refusal)
                    }
                case .moveWindowToSpace(let window, let source, let destination):
                    let moved = try await move(window, as: effect, from: source, in: transaction) { _, _ throws(WindowServerError) in destination.surface.spaceID }
                    actions += transaction.next.moveWorkspaceWindow(window, to: destination, after: moved)
                    switch moved {
                    case .success:
                        transaction.delivery.movedToSpace = destination.surface.spaceID
                        transaction.arrivals.append(transaction.next.windows[window.id] ?? window)
                    case .failure(.windowServer(let status)) where status.code == .notImplemented: return
                    case .failure(let refusal):
                        transaction.arrivals += refusal == .cancelled ? [] : [window]
                        throw refuse(refusal)
                    }
                case .writeFrames, .focusWindow, .activateApplication, .hideApplication, .quitApplication, .warpCursor, .setWindowAlpha, .performSystemCommand, .hideWindow, .restoreWindow,
                    .showNotice, .launchTarget, .persistWorkspaceLayout, .deleteWorkspaceLayout, .reconcileHotKeys:
                    actions.append(effect)
                }
            } catch { transaction.failures.append(error) }
        }
        return actions
    }

    private func refuse(_ refusal: WindowServerError) -> WindowControlError {
        observer.reread()
        return .windowServer(refusal)
    }

    private func switchSpace(to target: NativeSpaceTarget, _ effect: DesktopEffect, in transaction: inout Transaction) async throws(WindowControlError) -> [DesktopEffect] {
        do throws(WindowControlError) {
            let display = transaction.next.pendingActivation?.destination.surface.displayUUID ?? transaction.next.activeDisplay?.uuid
            let (operations, timeout) = (try await operations(), transaction.next.policy.spaceSwitchTimeout)
            try await submitting(effect, whileCurrent: transaction.isCurrent)
            let (switched, layout) = try await WindowControlError.catching { try await operations.activate(target, display, timeout) }
            transaction.delivery.spaceSwitch = switched
            return transaction.next.settle(switched, layout: layout)
        } catch {
            transaction.next.pendingActivation = nil
            throw error
        }
    }

    private func move(
        _ window: WindowSnapshot, as effect: DesktopEffect, from source: SpaceRecord.ID? = nil, on display: Display? = nil, in transaction: Transaction,
        to destination: (Operations, SpaceRecord.ID) async throws(WindowServerError) -> SpaceRecord.ID?
    ) async throws(WindowControlError) -> Result<WindowRecord, WindowServerError> {
        let operations = try await operations()
        let isOneShot = ready == nil
        func isAttached() -> Bool { display.map { display in operations.isCurrent(display.configuration) || isOneShot && !display.configuration.hasAttachment } ?? true }
        do throws(WindowServerError) {
            func read() throws(WindowServerError) -> WindowRecord {
                try WindowServerError.require(isAttached(), .refused)
                try WindowServerError.require(state.current(window) != nil, .noSuchProcess)
                let record = try operations.read(window, [.spaces])
                try WindowServerError.require(window.matches(record), .noSuchProcess)
                return record
            }
            let record = try read()
            let observed = try WindowServerSession.source(of: record)
            let origin = source ?? observed
            let target = try await WindowServerError.require(
                destination(operations, origin).flatMap { target in origin != 0 && target != 0 && [target, origin].contains(observed) ? target : nil }, or: .refused)
            do throws(WindowControlError) { try await submitting(effect, whileCurrent: transaction.isCurrent) } catch { throw .cancelled }
            let membership = try await operations.move(record, origin, target, transaction.next.policy.spaceSwitchTimeout)
            let current = try Result(catching: read).mapError { error in WindowServerError.unansweredMayHaveRun.adding([error]) }.get()
            try WindowServerError.require(membership[record.id] == [target] && current.spaceIDs == [target], .unansweredMayHaveRun)
            return .success(current)
        } catch { return .failure(error) }
    }

    // --- [PREPARATION]

    private func saveZones(of transaction: Transaction) throws(WindowControlError) -> WindowControlError? {
        try settingsFile?.save(transaction.next.settings, over: transaction.saved, excludingDisplays: temporaryDisplays)
    }

    private func prepare(_ required: [DesktopEffect], in transaction: inout Transaction) async throws(WindowControlError) {
        var inverses: [DesktopEffect?] = []
        do throws(WindowControlError) {
            try await required.async.forEach { effect async throws(WindowControlError) in
                try transaction.requireCurrent()
                do throws(WindowControlError) { try await perform(effect, in: transaction.next, whileCurrent: transaction.isCurrent) } catch {
                    let refused = [effect.affectedWindow?.id].compactMap(\.self)
                    refused.forEach { id in state.windows[id]?.nativeMembershipConfirmed = false }
                    state.forgetHiddenWindows(effect.is(\.restoreWindow) && error == .windowServer(.absent) ? refused : [])
                    inverses.removeAll { inverse in (inverse?.affectedWindow?.id).map(refused.contains) == true }
                    throw error
                }
                inverses.append(inverse(of: effect, updating: &transaction.next))
            }
            try transaction.requireCurrent()
            transaction.failures += try [saveZones(of: transaction)].compactMap(\.self)
            transaction.saved = transaction.next.settings
        } catch {
            let undo = inverses.reversed().compactMap(\.self)
            let failures = await withTaskCancellationShield { await Array(undo.async.compactMap { effect in await self.undo(effect) }) }
            throw error.adding(failures)
        }
    }

    private func inverse(of effect: DesktopEffect, updating next: inout DesktopState) -> DesktopEffect? {
        switch effect {
        case .hideWindow(let window, _, _), .restoreWindow(let window, _):
            let requested = effect.is(\.hideWindow)
            let wasHidden = exchange(&next.managed[window.id, default: ManagedWindow()].isHiddenByWorkspace, with: requested)
            let restoring = DesktopEffect.restoreWindow(window: window, targetSpaceID: state.windows[window.id]?.spaceID)
            return wasHidden == requested ? nil : requested ? restoring : (state.windows[window.id] ?? next.windows[window.id]).map(state.hideForWorkspace)
        case .persistWorkspaceLayout(let layout): return state.workspaceLayouts[layout.id].map(DesktopEffect.persistWorkspaceLayout) ?? .deleteWorkspaceLayout(id: layout.id)
        case .deleteWorkspaceLayout(let id): return state.workspaceLayouts[id].map(DesktopEffect.persistWorkspaceLayout)
        case .writeFrames, .focusWindow, .activateApplication, .hideApplication, .quitApplication, .warpCursor, .setWindowAlpha, .performSystemCommand, .moveWindowToSpace, .moveToSpace,
            .switchNativeSpace, .showNotice, .launchTarget, .reconcileHotKeys:
            return nil
        }
    }

    private func undo(_ effect: DesktopEffect) async -> WindowControlError? {
        do throws(WindowControlError) {
            try await perform(effect, in: state)
            return nil
        } catch {
            let observed = effect.affectedWindow.flatMap { window -> WindowSnapshot? in
                state.windows[window.id]?.nativeMembershipConfirmed = false
                let record = try? session?.connection.window(id: window.id.rawValue)
                return record.flatMap { session?.snapshot(of: $0, in: state) }
            }
            feedback.enqueue(observed.map { window in [.windowsObserved([window])] } ?? [])?()
            return error
        }
    }

    // --- [EFFECTS]

    func show(_ overlays: DesktopOverlays, in desktop: DesktopState) async throws(WindowControlError) {
        let isNeeded = supplied == nil && (session != nil || overlays != DesktopOverlays())
        let live = isNeeded ? try await liveSession() : nil
        shown = overlays
        await live?.show(overlays, in: desktop)
    }

    func perform(_ effect: DesktopEffect, in desktop: DesktopState, whileCurrent isCurrent: @escaping @Sendable () -> Bool = { true }) async throws(WindowControlError) {
        switch effect {
        case .persistWorkspaceLayout(let layout):
            try await submitting(effect, whileCurrent: isCurrent)
            try await layoutPersistence?.save(layout)
        case .deleteWorkspaceLayout(let id):
            try await submitting(effect, whileCurrent: isCurrent)
            try await layoutPersistence?.delete(id)
        case .writeFrames, .focusWindow, .activateApplication, .hideApplication, .quitApplication, .warpCursor, .setWindowAlpha, .performSystemCommand, .hideWindow, .restoreWindow, .moveWindowToSpace,
            .moveToSpace, .switchNativeSpace, .showNotice, .launchTarget, .reconcileHotKeys:
            let operations = try await operations()
            try await submitting(effect, whileCurrent: isCurrent)
            try await operations.perform(effect, desktop, isCurrent)
        }
    }

    private func perform(_ command: SystemWindowCommand, on window: WindowSnapshot, in transaction: inout Transaction) async throws(WindowControlError) {
        let instance = try WindowControlError.require(transaction.next.current(window)?.instance, or: .windowNotFound)
        let effect = DesktopEffect.performSystemCommand(window: window, command: command)
        switch command {
        case .minimize, .unminimize:
            let operations = try await operations()
            func read() throws(WindowControlError) -> WindowRecord {
                let record = try WindowControlError.catching { try operations.read(window, []) }
                try WindowControlError.require(window.matches(record), .windowServer(.noSuchProcess))
                return record
            }
            let (original, requested) = (try read(), command == .minimize)
            switch original.isMinimized {
            case requested?: transaction.delivery.minimizationChanged[instance] = false
            case let prior:
                try await submitting(effect, whileCurrent: transaction.isCurrent)
                try await WindowControlError.catching { try await operations.submit(command, original) }
                let changed = try read().isMinimized == requested && prior != nil
                transaction.delivery.submitted[window.id] = command
                transaction.delivery.minimizationChanged[instance] = changed ? true : transaction.delivery.minimizationChanged[instance]
            }
        case .close, .minimizeOthers, .fullscreen, .hide, .quit, .tile:
            try await perform(effect, in: transaction.next, whileCurrent: transaction.isCurrent)
            transaction.delivery.submitted[window.id] = command
        }
    }

    private func submitting(_ effect: DesktopEffect, whileCurrent isCurrent: () -> Bool) async throws(WindowControlError) {
        await effects?(effect)
        try WindowControlError.checkCancellation()
        try WindowControlError.require(isCurrent(), .cancelled)
    }

    private func deliver(_ effect: DesktopEffect, in transaction: inout Transaction, placing placements: [CGWindowID: WorkspacePlacementPlan.Write]) async {
        do throws(WindowControlError) {
            switch effect {
            case _ where !transaction.isCurrent(), .warpCursor where !transaction.isFocusAccepted, .showNotice where !transaction.failures.isEmpty: return
            case .writeFrames(let requests):
                let (motion, policy) = transaction.writing
                var departures: [DesktopEvent] = []
                defer { transaction.departures += departures }
                let changes = try await write(requests, motion: motion, policy: policy, from: transaction.source, into: &transaction.next, placing: placements, whileCurrent: transaction.isCurrent) {
                    id in departures.append(.windowServer(.window(id, .destroyed)))
                }
                transaction.delivery.frames += changes
            case .reconcileHotKeys:
                inputs.tap?.cancelSwitcher()
                do throws(WindowControlError) { transaction.next.bindings = try await configureHotKeys(transaction.next.settings) ?? transaction.next.bindings } catch {
                    transaction.next.bindings = await inputs.registrar?.retainPhysicalBindings(transaction.next.bindings, declared: transaction.next.settings.bindings) ?? transaction.next.bindings
                    inputs.registrations = await inputs.registrar?.registrationAvailability ?? [:]
                    throw error
                }
            case .launchTarget(let target, let bundleID):
                do throws(WindowControlError) {
                    let operations = try await operations()
                    try await submitting(effect, whileCurrent: transaction.isCurrent)
                    let owner = try await WindowControlError.catching { try await operations.launch(target, bundleID) }
                    transaction.next.acceptWorkspaceLaunch(target, bundleID: bundleID, owner: owner)
                } catch {
                    transaction.next.refuseWorkspaceLaunch(target, bundleID: bundleID)
                    throw error
                }
            case .performSystemCommand(let window, let command): try await perform(command, on: window, in: &transaction)
            case .focusWindow(let window, _, _):
                transaction.isFocusAccepted = false
                do throws(WindowControlError) {
                    let isEligible = transaction.next.current(window)?.nativeMembershipConfirmed == true && !transaction.next.isHiddenByWorkspace(window.id)
                    try WindowControlError.require(isEligible, .windowNotFound)
                    try await perform(effect, in: transaction.next, whileCurrent: transaction.isCurrent)
                    transaction.next.acceptFocus(of: window, by: application(owning: window))
                    transaction.isFocusAccepted = true
                } catch {
                    transaction.unconfirmed.append(window.id.rawValue)
                    transaction.restored.formUnion([transaction.next.rejectFocus(window.id, restoring: state)].compactMap(\.self))
                    throw error
                }
            case .activateApplication, .hideApplication, .quitApplication, .warpCursor, .setWindowAlpha, .hideWindow, .restoreWindow, .moveWindowToSpace, .moveToSpace, .switchNativeSpace, .showNotice,
                .persistWorkspaceLayout, .deleteWorkspaceLayout:
                try await perform(effect, in: transaction.next, whileCurrent: transaction.isCurrent)
            }
        } catch {
            transaction.failures.append(error)
            logger.error("\(error)")
        }
    }

    // --- [FRAME_WRITES]

    static func selectingFrameWrites(in remaining: [DesktopEffect]) -> (writing: [CGWindowID: Int], effects: [DesktopEffect]) {
        let batches = remaining.enumerated().lazy.compactMap { index, effect in effect[case: \.writeFrames].map { (index, $0) } }
        let writing = Dictionary(batches.flatMap { index, batch in batch.lazy.map { ($0.windowID, index) } }, uniquingKeysWith: max)
        let effects =
            writing.isEmpty
            ? remaining
            : remaining.enumerated().map { index, effect in
                effect[case: \.writeFrames].map { batch in
                    let selected = batch.lazy.filter { request in writing[request.windowID] == index }.map { request in (request.windowID, request) }
                    return DesktopEffect.writeFrames(OrderedDictionary(selected) { _, last in last }.values.elements)
                } ?? effect
            }
        return (writing, effects)
    }

    func write(
        _ requests: [FrameWriteRequest], motion: WindowMotion, policy: FrameWritePolicy, from previous: DesktopState, into next: inout DesktopState,
        placing placements: [CGWindowID: WorkspacePlacementPlan.Write] = [:], whileCurrent isCurrent: () -> Bool = { true }, onDeparture: (CGWindowID) -> Void = { _ in }
    ) async throws(WindowControlError) -> [WindowFrameChange] {
        let (active, hidden) = requests.partitioned { request in next.isHiddenByWorkspace(.init(rawValue: request.windowID)) }
        hidden.forEach { request in next.settleWorkspacePlacement(placements[request.windowID], accepted: false) }
        let writeResult: (report: FrameWriteReport, failures: [WindowServerError])
        do throws(WindowControlError) {
            switch active.first {
            case nil: return []
            case .some:
                let operations = try await operations()
                try await submitting(.writeFrames(active), whileCurrent: isCurrent)
                writeResult = await operations.write(active, next, motion, policy)
            }
        } catch {
            active.forEach { request in _ = next.settle(request, with: nil, from: previous, placing: placements) }
            throw error
        }
        let transfers = active.compactMap { request in
            let id = WindowSnapshot.ID(rawValue: request.windowID)
            let source = previous.managed[id]?.home?.surface ?? previous.windows[id].flatMap(previous.workspaceSurface(for:))
            return next.windows[id].flatMap { target in next.edgeHidden[id: id] == nil && source != nil && next.workspaceSurface(for: target) != source ? target : nil }
        }
        let arrivals = observeTransfers(transfers)
        let settlements: [(change: WindowFrameChange?, failures: [WindowServerError], isUnread: Bool, departed: CGWindowID?)] = active.map { request in
            let id = WindowSnapshot.ID(rawValue: request.windowID)
            let (result, arrival) = (writeResult.report.outcomes[request.windowID], arrivals[request.windowID])
            let refused = next.settle(request, with: result, from: previous, confirmingArrival: arrival, placing: placements)
            let (change, writing): (WindowFrameChange?, WindowServerError?) =
                switch result {
                case .applied:
                    (
                        previous.windows[id].flatMap { window in
                            next.current(window).map { settled in WindowFrameChange(windowID: request.windowID, previous: window.frame, requested: request.targetFrame, achieved: settled.frame) }
                        }, nil
                    )
                case .failure(let error): (nil, error)
                case .superseded, nil: (nil, .cancelled)
                }
            let isMissing = arrival.map { arrival in arrival.success.flatMap(\.self) == nil } == true
            let failures = [writing, refused == writing ? nil : refused].compactMap(\.self)
            return (change, failures, isMissing || writing == .absent || refused == .unansweredMayHaveRun, failures.contains(.noSuchProcess) ? request.windowID : nil)
        }
        settlements.lazy.compactMap(\.departed).forEach(onDeparture)
        settlements.lazy.filter(\.isUnread).forEach { _ in observer.reread() }
        let restorations = writeResult.report.restorationFailures.sorted { lhs, rhs in lhs.key < rhs.key }.map(\.value)
        let failures = settlements.flatMap(\.failures) + writeResult.failures + restorations
        try WindowServerError(failures).map(WindowControlError.windowServer)?.raise()
        return settlements.compactMap(\.change)
    }

    private func observeTransfers(_ windows: [WindowSnapshot]) -> [CGWindowID: Result<WindowRecord?, WindowServerError>] {
        let operations = activeOperations
        return Dictionary(
            windows.map { window in
                let reading = Result { () throws(WindowServerError) in try WindowServerError.require(operations, or: .notOpen).read(window, [.spaces]) }
                return (window.id.rawValue, reading.failure == .absent ? .success(nil) : reading.map(Optional.some))
            }
        ) { _, last in last }
    }

    private func confirm(_ targets: [WindowSnapshot], in desktop: inout DesktopState) -> [WindowControlError] {
        let observed = observeTransfers(targets)
        let failures = targets.compactMap { target in observed[target.id.rawValue].flatMap { record in desktop.confirmTransfer(of: target, observed: record) } }
        failures.lazy.filter(\.needsReading).forEach { _ in observer.reread() }
        return failures.map(WindowControlError.windowServer)
    }
}

extension DesktopEffect {
    fileprivate var isPrerequisite: Bool {
        switch self {
        case .hideWindow, .restoreWindow, .persistWorkspaceLayout, .deleteWorkspaceLayout: true
        case .writeFrames, .focusWindow, .activateApplication, .hideApplication, .quitApplication, .warpCursor, .setWindowAlpha, .performSystemCommand, .moveWindowToSpace, .moveToSpace,
            .switchNativeSpace, .showNotice, .launchTarget, .reconcileHotKeys:
            false
        }
    }

    fileprivate var affectedWindow: WindowSnapshot? { self[case: \.hideWindow]?.window ?? self[case: \.restoreWindow]?.window }
}

extension DesktopEvent { fileprivate var changesMenuExtent: Bool { self.is(\.displaysChanged) || self.is(\.settingsChanged) } }

extension WindowServerError { fileprivate var needsReading: Bool { [.noSuchProcess, .absent, .unanswered, .unansweredMayHaveRun].contains(self) } }
