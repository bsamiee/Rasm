internal import Algorithms
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Clocks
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
        var effects: [DesktopEffect] = []
        var submitted: [WindowSnapshot.ID: SystemWindowCommand] = [:]
        var minimizationChanged: [UUID: Bool] = [:]
        var frames: [WindowFrameChange] = []
        var spaceSwitch: NativeSpaceSwitch?
        var movedToSpace: SpaceRecord.ID?

        mutating func record(_ receipt: Receipt, for window: WindowSnapshot) {
            submitted[window.id] = receipt.submitted ?? submitted[window.id]
            switch (window.instance, receipt.minimizationChanged) {
            case (let instance?, let isChanged?): minimizationChanged[instance] = isChanged
            case (_, _): ()
            }
        }
    }

    struct Receipt {
        var submitted: SystemWindowCommand?
        var minimizationChanged: Bool?
    }

    private struct Turn {
        let event: DesktopEvent
        let isCurrent: @Sendable () -> Bool
        var source: DesktopState
        var next: DesktopState
        var savedZones: ZoneStore
        var delivery = Delivery()
        var failures: [WindowControlError] = []
        var arrivals: [WindowSnapshot] = []
        var departures: [DesktopEvent] = []
        var unconfirmed: [CGWindowID] = []
        var restored: OrderedSet<LogicalWorkspaceKey> = []
        var isFocusAccepted = false

        init(_ event: DesktopEvent, from state: DesktopState, whileCurrent isCurrent: @escaping @Sendable () -> Bool) {
            (self.event, self.isCurrent, source, next, savedZones) = (event, isCurrent, state, state, event[case: \.settingsChanged]?.zones ?? state.zones)
        }

        var writing: (motion: WindowMotion, policy: FrameWritePolicy) {
            switch (event, next.interactionMode) {
            case (.stripMotionTick, _), (_, .dragging), (_, .swiping): (.instant, .tracking)
            default: (next.settings.motion, FrameWritePolicy())
            }
        }

        func requireCurrent() throws(WindowControlError) { try WindowControlError.require(isCurrent(), .cancelled) }

        mutating func withdrawFocus(awaiting effects: [DesktopEffect]) {
            let requested = effects.compactMap { effect in effect[case: \.focusWindow]?.window.id }
            (next.focusedWindowID, next.nextMRURank) = requested.isEmpty ? (next.focusedWindowID, next.nextMRURank) : (source.focusedWindowID, source.nextMRURank)
            requested.forEach { id in next.windows[id]?.mruRank = source.windows[id]?.mruRank ?? 0 }
        }

        mutating func observeSources(of writing: [CGWindowID: Int]) {
            let observed = event[case: \.windowsObserved] ?? [event[case: \.windowObserved]].compactMap(\.self)
            observed.filter { window in writing[window.id.rawValue] != nil }.forEach { observed in
                let window = next.windows[observed.id].flatMap { current in
                    let ranked = observed.with { window in window.creationRank = current.creationRank }
                    return current.matches(ranked) ? ranked : nil
                }
                let isReplaced = window != nil && source.windows[observed.id]?.creationRank != window?.creationRank
                source.windows[observed.id] = window ?? source.windows[observed.id]
                source.managed[observed.id] = isReplaced ? nil : source.managed[observed.id]
                source.stash[id: observed.id] = isReplaced ? nil : source.stash[id: observed.id]
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowController {
    func operations() async throws(WindowControlError) -> Operations {
        switch supplied {
        case let supplied?: supplied
        case nil: try await liveSession().operations
        }
    }

    // --- [TURNS]

    func withdraw(_ gesture: TrackpadGestureEvent?) async {
        let isHeld = gesture.map { gesture in state.activeGesture?.session.matches(gesture.session) == true } == true
        await apply(observations: isHeld ? [.interactionCancelled] : [])
    }

    func apply(_ event: DesktopEvent, reconciling workspaces: OrderedSet<LogicalWorkspaceKey> = []) async throws(WindowControlError) -> Delivery {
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
        default:
            var turn = Turn(event, from: state, whileCurrent: isCurrent)
            do throws(WindowControlError) { try await deliver(&turn, reconciling: workspaces) } catch where isCurrent() { throw error } catch {
                await withdraw(gesture)
                throw error
            }
            return turn.delivery
        }
    }

    private func deliver(_ turn: inout Turn, reconciling workspaces: OrderedSet<LogicalWorkspaceKey>) async throws(WindowControlError) {
        let reduced = try await reduce(&turn)
        let planned = reduced + workspaces.flatMap { key in turn.next.reconcile(key) }
        switch turn.next.activeGesture {
        case let gesture? where gesture.phase == .began && turn.event == .input(.trackpadGesture(gesture)): inputs.tap?.recordAppGesture(gesture)
        case .some, nil: ()
        }
        let actions = await changeSpaces(planned, in: &turn)
        turn.withdrawFocus(awaiting: actions)
        let (remaining, required) = actions.partitioned(by: \.isPrerequisite)
        do throws(WindowControlError) { try await prepare(required, in: &turn) } catch { throw await abandon(turn, after: error) }
        let (writing, selected) = Self.selectingFrameWrites(in: remaining)
        turn.observeSources(of: writing)
        let settled = turn.arrivals.filter { window in writing[window.id.rawValue] == nil }
        turn.failures += confirm(settled, observed: await observeTransfers(settled), in: &turn.next)
        let interim = await WindowControlError.failure { () async throws(WindowControlError) in
            try turn.requireCurrent()
            try await show(turn.next.interactionOverlays(retaining: shown), in: turn.next)
        }
        turn.failures += [interim].compactMap(\.self)
        await selected.async.forEach { effect in await deliver(effect, in: &turn) }
        let isWritten = turn.isCurrent() && supplied == nil && turn.failures.isEmpty && !writing.isEmpty
        switch turn.next.command(boundTo: turn.event) {
        case let command? where isWritten: await hud.announce(String(localized: command.title))
        case .some, nil: ()
        }
        try await turn.isCurrent() ? commit(&turn) : withdrawSubmitted(turn)
        turn.delivery.effects = actions
        try WindowControlError(turn.failures)?.raise()
    }

    private func reduce(_ turn: inout Turn) async throws(WindowControlError) -> [DesktopEffect] {
        var next = state
        let effects = next.reduce(turn.event)
        let started = next.workspacePlacementRevision == state.workspacePlacementRevision ? nil : next.pendingWorkspacePlacement?.layout
        let located: WorkspaceLayoutSnapshot? =
            switch (started, layoutPersistence) {
            case (let layout?, let persistence?): await persistence.located(layout)
            default: nil
            }
        try turn.requireCurrent()
        let planned: [DesktopEffect]
        switch located {
        case let layout? where layout != started:
            turn.next = state
            turn.next.workspaceLayouts[layout.id] = layout
            planned = turn.next.reduce(turn.event)
        case .some, nil:
            turn.next = next
            planned = effects
        }
        turn.next.radialExtents = turn.event.changesMenuExtent && supplied == nil ? await hud.menuExtents(in: turn.next) : turn.next.radialExtents
        return planned
    }

    private func commit(_ turn: inout Turn) async throws(WindowControlError) {
        let previous = exchange(&state, with: turn.next)
        defer { schedule() }
        previous.windows.keys.filter { id in turn.next.windows[id] == nil }.forEach { id in inputs.tap?.update { context in context.replace(id.rawValue, with: nil) } }
        followWindows()
        let unshown = await WindowControlError.failure { () async throws(WindowControlError) in try await show(state.overlays, in: state) }
        let unsaved = WindowControlError.failure { () throws(WindowControlError) in try saveZones(of: turn)?.raise() }
        let departures = turn.departures
        turn.failures += await [unshown, unsaved].compactMap(\.self) + withTaskCancellationShield { await apply(observations: departures) }
        do throws(WindowControlError) {
            switch session {
            case let session? where !turn.unconfirmed.isEmpty: try await reconcileFocus(turn.unconfirmed, restoring: turn.restored, in: session)
            case .some, nil: ()
            }
            try await turn.next.workspacePlacementFeedback(since: previous).async.forEach { effect async throws(WindowControlError) in try await perform(effect, in: turn.next) }
        } catch { logger.error("\(error)") }
        switch (previous.interactionMode, turn.event[case: \.input]?[case: \.switcher]?.choosesCandidate, turn.failures.first) {
        case (.switcher(let panel), true?, let failure?): await session?.presentSwitcherActivationFailure(failure, from: panel, in: turn.next)
        default: ()
        }
    }

    // --- [WITHDRAWAL]

    private func abandon(_ turn: Turn, after error: WindowControlError) async -> WindowControlError {
        let observed = await observeTransfers(turn.arrivals)
        let disagreements = confirm(turn.arrivals, observed: observed, in: &state)
        state.activeSpaceByDisplay = turn.delivery.spaceSwitch == nil ? state.activeSpaceByDisplay : turn.next.activeSpaceByDisplay
        return WindowControlError(turn.failures + [error] + disagreements) ?? error
    }

    private func withdrawSubmitted(_ turn: Turn) async throws(WindowControlError) {
        let failure = await abandon(turn, after: .cancelled)
        observer.reread()
        _ = await withTaskCancellationShield { await apply(observations: turn.departures) }
        try await show(state.overlays, in: state)
        throw failure
    }

    // --- [SPACES]

    private func changeSpaces(_ planned: [DesktopEffect], in turn: inout Turn) async -> [DesktopEffect] {
        var actions: [DesktopEffect] = []
        await planned.async.forEach { effect in
            do throws(WindowControlError) {
                switch effect {
                case _ where !turn.isCurrent(): return
                case .switchNativeSpace(let target): actions += try await switchSpace(to: target, effect, in: &turn)
                case .moveToSpace(let window, _, _):
                    switch try await move(effect, in: turn) {
                    case .success(let record):
                        turn.delivery.movedToSpace = record.spaceIDs?.first
                        turn.arrivals.append(window.with { window in window.spaceID = record.spaceIDs?.first ?? window.spaceID })
                    case .failure(let refusal):
                        turn.next.windows[window.id]?.nativeMembershipConfirmed = false
                        throw refuse(refusal)
                    }
                case .moveWindowToSpace(let window, _, let destination):
                    let moved = try await move(effect, in: turn)
                    actions += turn.next.moveWorkspaceWindow(window, to: destination, after: moved)
                    switch moved {
                    case .success:
                        turn.delivery.movedToSpace = destination.surface.spaceID
                        turn.arrivals.append(turn.next.windows[window.id] ?? window)
                    case .failure(.windowServer(let status)) where status.code == .notImplemented: ()
                    case .failure(let refusal):
                        turn.arrivals += refusal == .cancelled ? [] : [window]
                        throw refuse(refusal)
                    }
                default: actions.append(effect)
                }
            } catch { turn.failures.append(error) }
        }
        return actions
    }

    private func refuse(_ refusal: WindowServerError) -> WindowControlError {
        observer.reread(for: refusal == .cancelled ? [] : [refusal])
        return .windowServer(refusal)
    }

    private func switchSpace(to target: NativeSpaceTarget, _ effect: DesktopEffect, in turn: inout Turn) async throws(WindowControlError) -> [DesktopEffect] {
        do throws(WindowControlError) {
            let display = turn.next.pendingActivation?.destination.surface.displayUUID ?? turn.next.activeDisplay?.uuid
            let (operations, timeout) = (try await operations(), turn.next.policy.spaceSwitchTimeout)
            try await submitting(effect, whileCurrent: turn.isCurrent)
            let (switched, layout) = try await WindowControlError.catching { try await operations.activate(target, display, timeout) }
            turn.delivery.spaceSwitch = switched
            return turn.next.settle(switched, layout: layout)
        } catch {
            turn.next.pendingActivation = nil
            throw error
        }
    }

    private func move(_ effect: DesktopEffect, in turn: Turn) async throws(WindowControlError) -> Result<WindowRecord, WindowServerError> {
        let operations = try await operations()
        let isOneShot = ready == nil
        let isAttached = { (display: Display?) in display.map { display in operations.isCurrent(display.configuration) || isOneShot && !display.configuration.hasAttachment } ?? true }
        do throws(WindowServerError) {
            let window: WindowSnapshot
            let (source, display): (SpaceRecord.ID?, Display?)
            let destination: (SpaceRecord.ID) -> SpaceRecord.ID?
            switch effect {
            case .moveWindowToSpace(let selected, let origin, let workspace): (window, source, display, destination) = (selected, origin, nil, { _ in workspace.surface.spaceID })
            case .moveToSpace(let selected, let screen, let target):
                try WindowServerError.require(isAttached(screen), .refused)
                let (layout, displays) = try await operations.topology()
                let managed = try layout.display(for: target, on: screen.configuration.registeredUUID, in: displays)
                (window, source, display, destination) = (selected, nil, screen, { origin in managed.spaceID(for: target, from: origin) })
            default: throw .refused
            }
            func read() throws(WindowServerError) -> WindowRecord {
                try WindowServerError.require(isAttached(display), .refused)
                try WindowServerError.require(state.current(window) != nil, .noSuchProcess)
                let record = try operations.read(window, [.spaces])
                try WindowServerError.require(window.matches(record), .noSuchProcess)
                return record
            }
            let record = try read()
            let observed = try WindowServerSession.source(of: record)
            let origin = source ?? observed
            let target = try WindowServerError.require(destination(origin).flatMap { target in origin != 0 && target != 0 && [target, origin].contains(observed) ? target : nil }, or: .refused)
            do throws(WindowControlError) { try await submitting(effect, whileCurrent: turn.isCurrent) } catch { throw .cancelled }
            let membership = try await operations.move(record, origin, target, turn.next.policy.spaceSwitchTimeout)
            let current = try Result(catching: read).mapError { error in WindowServerError.unansweredMayHaveRun.adding([error]) }.get()
            try WindowServerError.require(membership[record.id] == [target] && current.spaceIDs == [target], .unansweredMayHaveRun)
            return .success(current)
        } catch { return .failure(error) }
    }

    // --- [PREPARATION]

    private func saveZones(of turn: Turn) throws(WindowControlError) -> WindowControlError? {
        let file = turn.savedZones == turn.next.zones ? nil : settingsFile
        return try file?.save(turn.next.settings, excludingDisplays: temporaryDisplays).diagnostic
    }

    private func prepare(_ required: [DesktopEffect], in turn: inout Turn) async throws(WindowControlError) {
        var undo: [DesktopEffect] = []
        do throws(WindowControlError) {
            try await required.async.forEach { effect async throws(WindowControlError) in
                try turn.requireCurrent()
                do throws(WindowControlError) { try await perform(effect, in: turn.next, whileCurrent: turn.isCurrent) } catch {
                    switch (effect, error) {
                    case (.unparkWindow(let window, _), .windowServer(.absent)): state.forgetParking([window.id])
                    case (.unparkWindow(let window, _), _), (.parkWindow(let window, _, _), _): state.windows[window.id]?.nativeMembershipConfirmed = false
                    default: ()
                    }
                    undo.removeAll { inverse in inverse.parkedWindow.map { window in window.id == effect.parkedWindow?.id } == true }
                    throw error
                }
                undo += [inverse(of: effect, in: turn)].compactMap(\.self)
                switch effect {
                case .parkWindow(let window, _, _): turn.next.managed[window.id, default: ManagedWindow()].isParked = true
                case .unparkWindow(let window, _): turn.next.managed[window.id, default: ManagedWindow()].isParked = false
                default: ()
                }
            }
            try turn.requireCurrent()
            turn.failures += try [saveZones(of: turn)].compactMap(\.self)
            turn.savedZones = turn.next.zones
        } catch {
            let inverses = undo
            throw error.adding(await withTaskCancellationShield { await unwind(inverses) })
        }
    }

    private func inverse(of effect: DesktopEffect, in turn: Turn) -> DesktopEffect? {
        switch effect {
        case .parkWindow(let window, _, _) where !turn.next.isParked(window.id): .unparkWindow(window: window, targetSpaceID: state.windows[window.id]?.spaceID)
        case .unparkWindow(let window, _) where turn.next.isParked(window.id): (state.windows[window.id] ?? turn.next.windows[window.id]).map(state.parking)
        case .persistWorkspaceLayout(let layout): state.workspaceLayouts[layout.id].map(DesktopEffect.persistWorkspaceLayout) ?? .deleteWorkspaceLayout(id: layout.id)
        case .deleteWorkspaceLayout(let id): state.workspaceLayouts[id].map(DesktopEffect.persistWorkspaceLayout)
        default: nil
        }
    }

    private func unwind(_ inverses: [DesktopEffect]) async -> [WindowControlError?] {
        var failures: [WindowControlError?] = []
        await inverses.reversed().async.forEach { effect in
            do throws(WindowControlError) { try await perform(effect, in: state) } catch {
                failures.append(error)
                switch effect.parkedWindow {
                case let window?: reread(window.id)
                case nil: ()
                }
            }
        }
        return failures
    }

    private func reread(_ id: WindowSnapshot.ID) {
        state.windows[id]?.nativeMembershipConfirmed = false
        let record = try? session?.connection.window(id: id.rawValue)
        switch record.flatMap({ record in session?.snapshot(of: record, in: state) }) {
        case let window?: feedback.yield(.windowObserved(window))
        case nil: ()
        }
    }

    // --- [EFFECTS]

    func show(_ overlays: DesktopOverlays, in desktop: DesktopState) async throws(WindowControlError) {
        let isNeeded = supplied == nil && (session != nil || overlays != DesktopOverlays())
        let live = isNeeded ? try await liveSession() : nil
        shown = overlays
        await live?.show(overlays, in: desktop)
    }

    private func submitting(_ effect: DesktopEffect, whileCurrent isCurrent: () -> Bool) async throws(WindowControlError) {
        await effects?(effect)
        try WindowControlError.checkCancellation()
        try WindowControlError.require(isCurrent(), .cancelled)
    }

    @discardableResult func perform(
        _ effect: DesktopEffect, in desktop: DesktopState, whileCurrent isCurrent: @escaping @Sendable () -> Bool = { true }
    ) async throws(WindowControlError) -> Receipt {
        switch effect {
        case .persistWorkspaceLayout(let layout):
            try await submitting(effect, whileCurrent: isCurrent)
            try await layoutPersistence?.save(layout)
            return Receipt()
        case .deleteWorkspaceLayout(let id):
            try await submitting(effect, whileCurrent: isCurrent)
            try await layoutPersistence?.delete(id)
            return Receipt()
        case .performSystemCommand(let window, let command) where [.minimize, .unminimize].contains(command):
            let operations = try await operations()
            func read() throws(WindowControlError) -> WindowRecord {
                try WindowControlError.require(desktop.current(window) != nil, .windowNotFound)
                let record = try WindowControlError.catching { try operations.read(window, []) }
                try WindowControlError.require(window.matches(record), .windowServer(.noSuchProcess))
                return record
            }
            let (original, isMinimizing) = (try read(), command == .minimize)
            switch original.isMinimized {
            case isMinimizing?: return Receipt(minimizationChanged: false)
            case let prior:
                try await submitting(effect, whileCurrent: isCurrent)
                try await WindowControlError.catching { try await operations.submit(command, original) }
                return Receipt(submitted: command, minimizationChanged: try read().isMinimized == isMinimizing && prior != nil ? true : nil)
            }
        default:
            let operations = try await operations()
            try await submitting(effect, whileCurrent: isCurrent)
            try await operations.perform(effect, desktop, isCurrent)
            return Receipt(submitted: effect[case: \.performSystemCommand]?.command)
        }
    }

    private func deliver(_ effect: DesktopEffect, in turn: inout Turn) async {
        do throws(WindowControlError) {
            switch effect {
            case _ where !turn.isCurrent(), .warpCursor where !turn.isFocusAccepted, .flashToast where !turn.failures.isEmpty: return
            case .writeFrames(let requests):
                let (motion, policy) = turn.writing
                var departures: [DesktopEvent] = []
                defer { turn.departures += departures }
                let writes = try await write(requests, motion: motion, policy: policy, from: turn.source, into: &turn.next, whileCurrent: turn.isCurrent) { id in
                    departures.append(.windowServer(.window(id, .destroyed)))
                }
                turn.delivery.frames += requests.compactMap { request in
                    let id = WindowSnapshot.ID(rawValue: request.windowID)
                    return switch (writes[request.windowID], turn.source.windows[id], turn.next.windows[id]) {
                    case (.applied, let window?, let settled?) where settled.matches(window):
                        WindowFrameChange(windowID: request.windowID, previous: window.frame, requested: request.targetFrame, achieved: settled.frame)
                    default: nil
                    }
                }
            case .reconcileHotKeys:
                inputs.tap?.cancelSwitcher()
                do throws(WindowControlError) { turn.next.bindings = try await configureHotKeys(turn.next.settings) ?? turn.next.bindings } catch {
                    turn.next.bindings = await inputs.registrar?.retainPhysicalBindings(turn.next.bindings, declared: turn.next.settings.bindings) ?? turn.next.bindings
                    inputs.registrations = await inputs.registrar?.registrationAvailability ?? [:]
                    throw error
                }
            case .launchTarget(let target, let bundleID):
                do throws(WindowControlError) {
                    let operations = try await operations()
                    try await submitting(effect, whileCurrent: turn.isCurrent)
                    let owner = try await WindowControlError.catching { try await operations.launch(target, bundleID) }
                    turn.next.acceptWorkspaceLaunch(target, bundleID: bundleID, owner: owner)
                } catch {
                    turn.next.refuseWorkspaceLaunch(target, bundleID: bundleID)
                    throw error
                }
            case .performSystemCommand(let window, _):
                try WindowControlError.require(turn.next.current(window) != nil, .windowNotFound)
                let receipt = try await perform(effect, in: turn.next, whileCurrent: turn.isCurrent)
                turn.delivery.record(receipt, for: window)
            case .focusWindow(let window, _, _):
                turn.isFocusAccepted = false
                do throws(WindowControlError) {
                    let isEligible = turn.next.current(window)?.nativeMembershipConfirmed == true && !turn.next.isParked(window.id)
                    try WindowControlError.require(isEligible, .windowNotFound)
                    try await perform(effect, in: turn.next, whileCurrent: turn.isCurrent)
                    turn.next.acceptFocus(of: window, by: application(owning: window))
                    turn.isFocusAccepted = true
                } catch {
                    turn.unconfirmed.append(window.id.rawValue)
                    turn.restored.formUnion([turn.next.rejectFocus(window.id, restoring: state)].compactMap(\.self))
                    throw error
                }
            default: try await perform(effect, in: turn.next, whileCurrent: turn.isCurrent)
            }
        } catch {
            turn.failures.append(error)
            logger.error("\(error)")
        }
    }

    // --- [FRAME_WRITES]

    static func selectingFrameWrites(in remaining: [DesktopEffect]) -> (writing: [CGWindowID: Int], effects: [DesktopEffect]) {
        let writing = Dictionary(
            remaining.enumerated().lazy.flatMap { index, effect in (effect[case: \.writeFrames] ?? []).lazy.map { request in (request.windowID, index) } }, uniquingKeysWith: max)
        let effects = remaining.enumerated().map { index, effect in
            effect[case: \.writeFrames].map { batch in
                let selected = OrderedDictionary(batch.lazy.filter { request in writing[request.windowID] == index }.map { request in (request.windowID, request) }) { _, last in last }
                return .writeFrames(selected.values.elements)
            } ?? effect
        }
        return (writing, effects)
    }

    private func observeTransfers(_ windows: [WindowSnapshot]) async -> [CGWindowID: Result<WindowRecord?, WindowServerError>] {
        let operations = try? await windows.isEmpty ? nil : operations()
        return Dictionary(
            windows.map { window in
                let reading = Result { () throws(WindowServerError) in try WindowServerError.require(operations, or: .notOpen).read(window, [.spaces]) }
                return (window.id.rawValue, reading.failure == .absent ? .success(nil) : reading.map(Optional.some))
            }) { _, last in last }
    }

    private func confirm(
        _ targets: [WindowSnapshot], observed: [CGWindowID: Result<WindowRecord?, WindowServerError>], in desktop: inout DesktopState
    ) -> [WindowControlError] {
        let failures = targets.compactMap { target in observed[target.id.rawValue].flatMap { record in desktop.confirmTransfer(of: target, observed: record) } }
        observer.reread(for: failures.filter(\.needsReading))
        return failures.map(WindowControlError.windowServer)
    }

    private func submit(
        _ requests: [FrameWriteRequest], in desktop: DesktopState, motion: WindowMotion, policy: FrameWritePolicy, whileCurrent isCurrent: () -> Bool
    ) async throws(WindowControlError) -> (report: FrameWriteReport, failures: [WindowServerError]) {
        switch requests.first {
        case .some:
            let operations = try await operations()
            try await submitting(.writeFrames(requests), whileCurrent: isCurrent)
            return await operations.write(requests, desktop, motion, policy)
        case nil: return (FrameWriteReport(), [])
        }
    }

    func write(
        _ requests: [FrameWriteRequest], motion: WindowMotion, policy: FrameWritePolicy, from previous: DesktopState, into next: inout DesktopState,
        whileCurrent isCurrent: () -> Bool = { true }, onDeparture: (CGWindowID) -> Void = { _ in }
    ) async throws(WindowControlError) -> [CGWindowID: FrameWriteOutcome] {
        let (active, parked) = requests.partitioned { request in next.isParked(.init(rawValue: request.windowID)) }
        parked.forEach { request in next.settleWorkspacePlacement(next.pendingWorkspacePlacement?.write(settledBy: request), accepted: false) }
        let submission = await Result { [next] () async throws(WindowControlError) in try await submit(active, in: next, motion: motion, policy: policy, whileCurrent: isCurrent) }
        switch submission {
        case .failure: active.forEach { request in _ = next.settle(request, with: nil, from: previous) }
        case .success: ()
        }
        let receipt = try submission.get()
        let transfers = active.compactMap { request in
            let id = WindowSnapshot.ID(rawValue: request.windowID)
            let source = previous.managed[id]?.home?.surface ?? previous.windows[id].flatMap(previous.workspaceSurface(for:))
            return next.windows[id].flatMap { target in next.stash[id: id] == nil && source != nil && next.workspaceSurface(for: target) != source ? target : nil }
        }
        let arrivals = await observeTransfers(transfers)
        let settlements = active.map { request -> (id: CGWindowID, failures: [WindowServerError], isUnread: Bool) in
            let (result, arrival) = (receipt.report.outcomes[request.windowID], arrivals[request.windowID])
            let refused = next.settle(request, with: result, from: previous, confirmingArrival: arrival)
            let writing: WindowServerError? =
                switch result {
                case .applied: nil
                case .failure(let error): error
                case .superseded, nil: .cancelled
                }
            let isMissing = arrival.map { arrival in arrival.success.flatMap(\.self) == nil } == true
            return (request.windowID, [writing, refused == writing ? nil : refused].compactMap(\.self), isMissing || writing == .absent || refused == .unansweredMayHaveRun)
        }
        settlements.filter { settlement in settlement.failures.contains(.noSuchProcess) }.map(\.id).forEach(onDeparture)
        observer.reread(for: settlements.filter(\.isUnread))
        let restorations = receipt.report.restorationFailures.sorted { lhs, rhs in lhs.key < rhs.key }.map(\.value)
        try WindowServerError(settlements.flatMap(\.failures) + receipt.failures + restorations).map(WindowControlError.windowServer)?.raise()
        return receipt.report.outcomes
    }
}

extension DesktopEffect {
    fileprivate var isPrerequisite: Bool {
        switch self {
        case .parkWindow, .unparkWindow, .persistWorkspaceLayout, .deleteWorkspaceLayout: true
        default: false
        }
    }

    fileprivate var parkedWindow: WindowSnapshot? { self[case: \.parkWindow]?.window ?? self[case: \.unparkWindow]?.window }
}

extension DesktopEvent {
    fileprivate var changesMenuExtent: Bool {
        switch self {
        case .displaysChanged, .settingsChanged: true
        default: false
        }
    }
}

extension FrameWritePolicy { static let tracking = Self(settlingDelays: []) }

extension WindowServerError {
    fileprivate var needsReading: Bool {
        switch self {
        case .noSuchProcess, .absent, .unanswered, .unansweredMayHaveRun: true
        default: false
        }
    }
}
