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

struct WindowSubscription: Sendable {
    let id = UUID()
    let events: ServerConnection.Notifications
    let retries: AsyncStream<Void>
    let retry: AsyncStream<Void>.Continuation

    init(_ events: ServerConnection.Notifications) {
        self.events = events
        (retries, retry) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func cancel() {
        retry.finish()
        events.cancel()
    }
}

final class DesktopObserver {
    var windows: WindowSubscription?
    var displays: Display.Observation?
    var dock: ProcessInstance?
    var focus: (application: RunningApplication, id: UUID, task: Task<Void, Never>)? {
        didSet {
            let replaced: [Task<Void, Never>] =
                switch oldValue {
                case let previous? where previous.id != focus?.id: [previous.task]
                case .some, nil: []
                }
            replaced.forEach { task in task.cancel() }
            retiring += replaced
        }
    }
    private var retiring: [Task<Void, Never>] = []

    deinit { focus?.task.cancel() }

    func end(_ watch: WindowSubscription) {
        (windows, displays) = windows?.id == watch.id ? (nil, nil) : (windows, displays)
        watch.cancel()
    }

    func reread() { windows?.retry.yield() }
    func retired() -> [Task<Void, Never>] { exchange(&retiring, with: []) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowController {
    var managedWindowIDs: Set<CGWindowID> { Set(state.windows.keys.lazy.map(\.rawValue)) }

    // --- [WATCH]

    func current(watch: UUID?) -> Bool { !Task.isCancelled && !stop.isResolved && watch == observer.windows?.id }

    private func requireCurrent(_ watch: UUID?) throws(WindowControlError) {
        try WindowControlError.require(current(watch: watch) && (watch == nil || observer.displays?.isCurrent == true), .cancelled)
    }

    func followWindows() { do throws(WindowControlError) { try watchWindows() } catch { retry(after: error, watch: observer.windows?.id) } }

    private func watchWindows() throws(WindowControlError) {
        let subscription = publication.isNested ? nil : observer.windows
        try WindowControlError.catching { try subscription?.events.watch(managedWindowIDs) }
    }

    private enum Recovery {
        case retireFocus, reread
        case report(WindowControlError)
    }

    private func recover(_ actions: [Recovery]) {
        actions.forEach { action in
            switch action {
            case .retireFocus: observer.focus = nil
            case .reread: observer.reread()
            case .report(let error): logger.error("Window observation failed", error: error)
            }
        }
    }

    private func retry(after error: WindowControlError?, watch: UUID?) {
        let actions: [Recovery] =
            switch error {
            case let error? where error != .cancelled && current(watch: watch): [.reread, .report(error)]
            case .some, nil: []
            }
        recover(actions)
    }

    func retryWindowWatch(in session: WindowServerSession, watch: UUID) async {
        do { try await clock.sleep(for: state.settings.input.windowNotificationRetryInterval) } catch { return }
        await observe(watch: watch) { () async throws(WindowControlError) in
            try requireCurrent(watch)
            await observeFrontmost(RunningApplication.observedFrontmost(), in: session)
            try await refreshWindows(in: session)
        }
    }

    func observe(watch: UUID? = nil, _ work: () async throws(WindowControlError) -> Void) async {
        do throws(WindowControlError) {
            try await withDesktop { () async throws(WindowControlError) in
                try WindowControlError.require(watch == nil || observer.windows?.id == watch, .cancelled)
                try await work()
            }
        } catch {
            logger.log(level: watch == nil && error != .cancelled ? .error : .debug, "\(error)")
            retry(after: watch == nil ? nil : error, watch: watch)
        }
    }

    // --- [EVENTS]

    func receive(_ event: DesktopEvent, from session: WindowServerSession, watch: UUID) async {
        let reported = event[case: \.input]?[case: \.trackpadGesture]
        let gesture = reported?.phase == .cancelled ? nil : reported
        let isRefused =
            switch (gesture, inputs.multitouch) {
            case (let gesture?, let coordinator?): await !coordinator.admits(gesture)
            case (_, _): false
            }
        await observe(watch: watch) { () async throws(WindowControlError) in try await isRefused ? withdraw(gesture) : reconcile(event, in: session) }
        await observer.retired().async.forEach { task in await task.value }
    }

    private func reconcile(_ event: DesktopEvent, in session: WindowServerSession) async throws(WindowControlError) {
        let watch = observer.windows?.id
        switch event {
        case .displaysChanged(let displays, _, _, _, let dock, let observation): try await reconcile(displays, dock: dock, observation: observation, event, in: session)
        case .keyboardLayoutChanged(let layouts):
            inputs.layouts = layouts
            await apply(observations: [event])
        case .frontmostChanged(let change):
            await observeFrontmost(change, in: session)
            try await refresh(nil, in: session)
        case .input(.hotKeyAvailabilityChanged): inputs.registrations = await inputs.registrar?.registrationAvailability ?? [:]
        case .input(.eventTapCutOff(let until)):
            inputs.tapError = .eventTapCutOff(until: until)
            logger.error("\(WindowControlError.eventTapCutOff(until: until))")
            await apply(observations: [.interactionCancelled])
        case .input(.eventTapRestored): inputs.tapError = nil
        case .interactionCancelled:
            inputs.drags = DragConfirmation()
            await apply(observations: [event])
        case .input(.dragHover(let hover)) where !hover.source.isModifierDrag: await confirm(released(hover, in: session), in: session)
        case .input(.dragHover(let hover)) where hover.phase == .ended: await apply(observations: [.input(.dragHover(released(hover, in: session)))])
        case .windowServer(.missionControlChanged):
            await apply(observations: [event])
            try refreshDragTargets()
        case .windowServer(.window(let id, .destroyed)), .windowServer(.window(let id, .hidden)): try await reconcileLoss(of: id, in: session)
        case .windowServer(.frontmostApplicationChanged(let pid)) where pid != ownPID, .windowServer(.application(let pid, isResponsive: true)) where pid == state.frontmostPID:
            let front = await RunningApplication.observedFrontmost()
            switch front {
            case .success(let application) where application?.process.pid != pid: return
            case .success, .failure:
                try await reconcile(.frontmostChanged(front), in: session)
                await apply(observations: current(watch: watch) && state.frontmostPID == pid && front.failure == nil ? [event] : [])
            }
        case .windowServer(.window(_, .reordered)):
            let ids = try WindowControlError.catching { try ServerConnection.windowIDs(.onscreen) }
            await apply(observations: [.windowsReordered(ids.map(WindowSnapshot.ID.init(rawValue:)))])
            try refreshDragTargets()
        case .windowServer(.window(let id, .moved)), .windowServer(.window(let id, .resized)): try await reconcileGeometry(of: id, after: event, in: session)
        case .windowServer(.window(let id, .addedToSpace)), .windowServer(.window(let id, .removedFromSpace)):
            let observed = try await windowObservations([id], in: session)
            let unconfirmed = observed.isEmpty ? state.windows[.init(rawValue: id)].map { window in window.with { window in window.nativeMembershipConfirmed = false } } : nil
            await apply(observations: observed + [unconfirmed.map { window in .windowsObserved([window]) }, event].compactMap(\.self))
            try refreshDragTargets()
        case .windowServer(.window(let id, .shown)), .windowServer(.window(let id, .created)), .windowServer(.window(let id, .titleChanged)): try await refresh([id], after: event, in: session)
        case .execute, .input, .windowServer, .windowsObserved, .windowsReordered, .applicationsObserved, .settingsChanged, .focusObserved, .stripMotionTick, .stripCentered, .tabSelected,
            .zonesEdited, .captureEnded, .workspacePlacementExpired, .edgeRevealDue, .hoverFocusDue, .shutdown:
            await apply(observations: [event])
        }
    }

    private func refresh(_ ids: [CGWindowID]?, after event: DesktopEvent? = nil, in session: WindowServerSession) async throws(WindowControlError) {
        let observed = try await windowObservations(ids, in: session)
        await apply(observations: observed + [event].compactMap(\.self))
        try refreshDragTargets()
    }

    private func released(_ hover: DragHoverEvent, in session: WindowServerSession) -> DragHoverEvent {
        let guide = hover.phase == .ended ? hover.dropTarget : nil
        let isHeld = guide.map { guide -> Bool in
            do throws(WindowServerError) {
                let beneath = try session.connection.window(at: hover.cursor, below: hover.source.window.id, reading: [])
                return beneath.map { window in guide.window.sameOwner(as: window) && window.bounds == guide.bounds } == true
            } catch {
                logger.warning("Could not confirm the window below the drop", error: error)
                return false
            }
        }
        return isHeld == false ? hover.withoutTargets : hover
    }

    private func confirm(_ hover: DragHoverEvent, in session: WindowServerSession) async {
        let isHeld = state.windows[hover.source.windowID].map(hover.source.matches) == true
        let confirmed = inputs.drags.accept(hover, at: clock.now, askingEvery: state.settings.input.eventTap.drag?.confirmationInterval ?? .zero) {
            do throws(WindowServerError) { return isHeld ? try session.connection.window(id: hover.source.window.id, reading: []) : nil } catch {
                logger.warning("Could not confirm native window movement", error: error)
                return nil
            }
        }
        inputs.drags = isHeld ? inputs.drags : DragConfirmation()
        await apply(observations: isHeld ? confirmed.map { hover in .input(.dragHover(hover)) } : [.interactionCancelled])
    }

    private func reconcileGeometry(of id: CGWindowID, after event: DesktopEvent, in session: WindowServerSession) async throws(WindowControlError) {
        let record = try await registered([id], in: session, reading: [.spaces])[id: id]
        let isKnown = try WindowControlError.catching { try record.flatMap { record in state.previousWindow(for: record)?.process }.map(WindowServerSession.isLiving) }
        switch (record, isKnown) {
        case (let record?, true?):
            let snapshot = session.snapshot(of: record, in: state)
            let target = snapshot != nil && state.acceptsDragTarget(record) ? record : nil
            inputs.tap?.update { context in context.replace(id, with: target) }
            await apply(observations: [snapshot.map { window in .windowsObserved([window]) } ?? event])
        case (_?, _): try await refresh([id], after: event, in: session)
        case (nil, _): inputs.tap?.update { context in context.replace(id, with: nil) }
        }
    }

    private func reconcileLoss(of id: CGWindowID, in session: WindowServerSession) async throws(WindowControlError) {
        let original = state.windows[.init(rawValue: id)]
        let record = try WindowControlError.catching { try session.connection.window(id: id, reading: .standard) }
        let isLost =
            switch (original, record) {
            case (nil, _): false
            case (let original?, let record?) where original.matches(record): try WindowControlError.catching { try !WindowServerSession.isLiving(original.process) }
            case (let original?, let record?) where original.pid == record.ownerPID && (record.ownerConnectionID == nil || original.ownerConnection == nil): throw .windowServer(.unanswered)
            case (_?, _): true
            }
        await retire(isLost ? [id] : [], in: session)
        let peers = state.windows.values.filter { window in window.pid == original?.pid && window.id.rawValue != id }.map(\.id.rawValue).sorted()
        try await refresh(peers + (record == nil ? [] : [id]), in: session)
    }

    // --- [WINDOWS]

    func windowObservations(in session: WindowServerSession, pending: WorkspacePlacementPlan? = nil) async -> [DesktopEvent] {
        let watch = observer.windows?.id
        do throws(WindowControlError) { return try await windowObservations(nil, in: session, pending: pending) } catch {
            retry(after: error, watch: watch)
            return []
        }
    }

    private func windowObservations(
        _ ids: [CGWindowID]?, in session: WindowServerSession, reading fields: WindowRecord.Fields = .all, pending: WorkspacePlacementPlan? = nil
    ) async throws(WindowControlError) -> [DesktopEvent] {
        let watch = observer.windows?.id
        let records = try await registered(ids, in: session, reading: ids == nil ? .standard : fields, pending: pending)
        let observed: [DesktopEvent] =
            switch (ids, pending) {
            case (nil, nil): await session.observations(records, in: state)
            case (_, _): await session.snapshots(records, in: state).events
            }
        try requireCurrent(watch)
        return observed
    }

    private func refreshWindows(in session: WindowServerSession) async throws(WindowControlError) {
        let watch = observer.windows?.id
        try await refresh(nil, in: session)
        try requireCurrent(watch)
        try watchWindows()
        ready?.resolve()
    }

    private func registered(
        _ ids: [CGWindowID]? = nil, in session: WindowServerSession, reading fields: WindowRecord.Fields = .standard, pending: WorkspacePlacementPlan? = nil
    ) async throws(WindowControlError) -> IdentifiedArrayOf<WindowRecord> {
        let watch = observer.windows
        let reading = try WindowControlError.catching { try session.watched(ids, in: state, reading: fields, pending: pending, events: watch?.events) }
        publication.nest(1)
        defer { publication.nest(-1) }
        await retire(reading.gone, in: session)
        try requireCurrent(watch?.id)
        reading.unread.forEach { _ in observer.reread() }
        return reading.records
    }

    private func retire(_ windows: [CGWindowID], in session: WindowServerSession) async {
        windows.forEach(session.connection.forget(windowID:))
        await apply(observations: windows.map { id in .windowServer(.window(id, .destroyed)) })
    }

    // --- [DISPLAYS]

    func observeTopology(in session: WindowServerSession) async throws(WindowControlError) { try await reconcile(DesktopEvent(DisplayTopology.current(on: session.connection)), in: session) }

    private func reconcile(_ displays: [Display], dock: ProcessInstance?, observation: Display.Observation?, _ event: DesktopEvent, in session: WindowServerSession) async throws(WindowControlError) {
        let watch = observer.windows?.id
        func requireCurrent() throws(WindowControlError) {
            let isObserved = watch == nil || observation?.isCurrent == true && displays.allSatisfy(\.configuration.isCurrentAttachment)
            try WindowControlError.require(current(watch: watch) && isObserved, .cancelled)
        }
        try requireCurrent()
        session.wallpaper.invalidate()
        await reconcileHiddenWindows(after: dock == observer.dock ? nil : dock, in: session, whileCurrent: { (try? requireCurrent()) != nil })
        let front = await RunningApplication.observedFrontmost()
        try requireCurrent()
        observer.displays = observation
        await observeFrontmost(front, in: session)
        try requireCurrent()
        await apply(observations: [event])
        try requireCurrent()
        try await refreshWindows(in: session)
    }

    private func reconcileHiddenWindows(after dock: ProcessInstance?, in session: WindowServerSession, whileCurrent isCurrent: () -> Bool) async {
        let opening = state.windows
        do throws(WindowServerError) {
            let reconciliation = try await dock == nil ? nil : session.unmanagedSpaces.reconcile()
            let released = reconciliation?.released ?? []
            let ids = released.compactMap { entry -> WindowSnapshot.ID? in
                let window = opening[WindowSnapshot.ID(rawValue: entry.id)]
                switch (window?.process, window?.ownerConnection) {
                case (let process?, let connection?) where entry.matches(process, connection: connection): return window.flatMap(state.current)?.id
                default: return nil
                }
            }
            state.forgetHiddenWindows(ids)
            try reconciliation?.cleanup?.raise()
            let reconciled = dock ?? observer.dock
            observer.dock = isCurrent() ? reconciled : observer.dock
        } catch { logger.error("Could not reconcile hidden windows after the Dock changed", error: error) }
    }

    // --- [FOCUS]

    func reconcileFocus(_ unconfirmed: [CGWindowID], restoring restored: OrderedSet<LogicalWorkspaceKey>) async throws(WindowControlError) {
        switch session {
        case let session? where !unconfirmed.isEmpty: try await reconcileFocus(unconfirmed, restoring: restored, in: session)
        case .some, nil: return
        }
    }

    private func reconcileFocus(_ unconfirmed: [CGWindowID], restoring restored: OrderedSet<LogicalWorkspaceKey>, in session: WindowServerSession) async throws(WindowControlError) {
        let front = await RunningApplication.observedFrontmost()
        let application = front.success.flatMap(\.self).flatMap { application in application.process.pid == ownPID ? nil : application }
        let reading: Result<CGWindowID?, WindowControlError> =
            switch front {
            case .success: await session.readFocus(of: application)
            case .failure(let error): .failure(.application(error))
            }
        let observed = try await windowObservations(Array((unconfirmed + [reading.success.flatMap(\.self)].compactMap(\.self)).uniqued()), in: session, reading: .standard)
        await apply(observations: [.frontmostChanged(front)] + observed)
        let focused = reading.flatMap { number in
            Result { () throws(WindowControlError) in
                try number.map { number throws(WindowControlError) in
                    let selected = state.windows[.init(rawValue: number)].flatMap { window in window.process == state.frontmost?.process ? window : nil }
                    return try WindowControlError.catching { try session.current(WindowServerError.require(selected, or: .noSuchProcess)) }
                }.map { record in WindowSnapshot.ID(rawValue: record.id) }
            }
        }
        try await apply(.focusObserved(focused), reconciling: restored)
    }

    private func observeFrontmost(_ reading: Result<RunningApplication?, ApplicationError>, in session: WindowServerSession) async {
        let watch = observer.windows?.id
        let isOwn = reading.success?.map { application in application.process.pid == ownPID } == true
        let change = isOwn ? .success(state.frontmost) : reading
        let front = change.success.flatMap(\.self)
        observer.focus = observer.focus?.application.process == front?.process ? observer.focus : nil
        await apply(observations: [.frontmostChanged(change)])
        switch (change, watch) {
        case (.success(let application?), let watch?) where observer.focus == nil && current(watch: watch):
            let id = UUID()
            let task = Task<Void, Never> { [weak self] in
                do throws(WindowServerError) {
                    try await session.connection.focusedWindowChanges(of: application.process.pid).forEach { change in await self?.observeFocus(change, observation: id, watch: watch, in: session) }
                } catch { await self?.observeFocus(.failure(error), observation: id, watch: watch, in: session) }
                await self?.finishFocus(id, watch: watch)
            }
            observer.focus = (application, id, task)
        case (_, _): retry(after: change.failure.map(WindowControlError.application), watch: watch)
        }
    }

    private func finishFocus(_ id: UUID, watch: UUID) { recover(observer.focus?.id == id && current(watch: watch) ? [.retireFocus, .reread] : []) }

    private func observeFocus(_ change: Result<CGWindowID?, WindowServerError>, observation: UUID, watch: UUID, in session: WindowServerSession) async {
        await observe(watch: watch) {
            func requireCurrent() throws(WindowControlError) -> RunningApplication {
                let front = state.frontmost?.process
                let focus = observer.focus.flatMap { focus in focus.id == observation && front == focus.application.process ? focus : nil }
                return try WindowControlError.require(current(watch: watch) ? focus?.application : nil, or: .cancelled)
            }
            let result = await Result { () async throws(WindowControlError) -> WindowSnapshot.ID? in
                let application = try requireCurrent()
                let observed = change.failure == nil ? change.mapError(WindowControlError.windowServer) : await session.readFocus(of: application)
                func owned(_ id: WindowSnapshot.ID) -> WindowSnapshot? { state.windows[id].flatMap { window in window.process == application.process ? window : nil } }
                _ = try requireCurrent()
                let focused = try observed.get().map(WindowSnapshot.ID.init(rawValue:))
                let isAwaited = state.pendingWorkspacePlacement?.expected.pids.contains(application.process.pid) == true
                let unread = focused.flatMap { id in owned(id) == nil || isAwaited ? id.rawValue : nil }
                try await refresh([unread].compactMap(\.self), in: session)
                _ = try requireCurrent()
                return try focused.map { id throws(WindowControlError) in
                    let selected = try WindowControlError.require(owned(id), or: .windowServer(.unanswered))
                    _ = try WindowControlError.catching { try session.current(selected) }
                    return id
                }
            }
            retry(after: result.failure, watch: watch)
            await apply(observations: result.failure == .cancelled ? [] : [.focusObserved(result)])
        }
    }
}

extension RunningApplication {
    @MainActor static func observedFrontmost() -> Result<RunningApplication?, ApplicationError> { Result { () throws(ApplicationError) in try RunningApplication.frontmost } }
}
