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
        willSet {
            switch focus {
            case let previous? where previous.id != newValue?.id:
                previous.task.cancel()
                retiring.append(previous.task)
            case .some, nil: ()
            }
        }
    }
    private var retiring: [Task<Void, Never>] = []

    deinit { focus?.task.cancel() }

    func end(_ watch: WindowSubscription) {
        switch windows?.id {
        case watch.id:
            (windows, displays) = (nil, nil)
            watch.cancel()
        default: ()
        }
    }

    func reread(when needed: Bool = true) { (needed ? windows : nil)?.retry.yield() }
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

    private func retry(after error: WindowControlError?, watch: UUID?) {
        switch error {
        case nil, .cancelled?: ()
        case let error? where current(watch: watch):
            observer.reread()
            logger.error("Window observation failed", error: error)
        case .some: ()
        }
    }

    func retryWindowWatch(in session: WindowServerSession, watch: UUID) async {
        do { try await clock.sleep(for: state.settings.input.windowNotificationRetryInterval) } catch { return }
        await observe(watch: watch) { () async throws(WindowControlError) in
            try requireCurrent(watch)
            switch (state.focusFailure, observer.focus, state.frontmost) {
            case (_?, _, _), (nil, nil, _?): await observeFrontmost(RunningApplication.observedFrontmost(), in: session)
            case (nil, _, _): ()
            }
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
            switch (watch, error) {
            case (let watch?, _): retry(after: error, watch: watch)
            case (nil, .cancelled): ()
            case (nil, _): logger.error("\(error)")
            }
        }
    }

    // --- [EVENTS]

    func receive(_ event: DesktopEvent, from session: WindowServerSession, watch: UUID) async {
        let reported = event[case: \.input]?[case: \.trackpadGesture]
        let gesture = reported?.phase == .cancelled ? nil : reported
        let isRefused =
            switch (gesture, inputs.multitouch) {
            case (let gesture?, let coordinator?): await !coordinator.admits(gesture)
            default: false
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
        case .input(.dragHover(let hover)) where !hover.grip.isModifierDrag: await confirm(released(hover, in: session), in: session)
        case .input(.dragHover(let hover)) where hover.phase == .ended: await apply(observations: [.input(.dragHover(released(hover, in: session)))])
        case .windowServer(.missionControlChanged):
            await apply(observations: [event])
            try refreshDragTargets()
        case .windowServer(.window(let id, .destroyed)), .windowServer(.window(let id, .hidden)): try await reconcileLoss(of: id, in: session)
        case .windowServer(.frontmostApplicationChanged(let pid)) where pid != ownPID, .windowServer(.application(let pid, isResponsive: true)) where pid == state.frontmostPID:
            let front = await RunningApplication.observedFrontmost()
            switch front {
            case .success(let application?) where application.process.pid == pid:
                try await reconcile(.frontmostChanged(front), in: session)
                await apply(observations: current(watch: watch) && state.frontmostPID == pid ? [event] : [])
            case .success: ()
            case .failure: try await reconcile(.frontmostChanged(front), in: session)
            }
        case .windowServer(.window(_, .reordered)):
            let ids = try WindowControlError.catching { try ServerConnection.windowIDs(.onscreen) }
            await apply(observations: [.windowsReordered(ids.map(WindowSnapshot.ID.init(rawValue:)))])
            try refreshDragTargets()
        case .windowServer(.window(let id, .moved)), .windowServer(.window(let id, .resized)): try await reconcileGeometry(of: id, after: event, in: session)
        case .windowServer(.window(let id, .addedToSpace)), .windowServer(.window(let id, .removedFromSpace)):
            let observed = try await windowObservations([id], in: session)
            let unconfirmed = observed.isEmpty ? state.windows[.init(rawValue: id)].map { window in window.with { window in window.nativeMembershipConfirmed = false } } : nil
            await apply(observations: observed + [unconfirmed.map(DesktopEvent.windowObserved), event].compactMap(\.self))
            try refreshDragTargets()
        case .windowServer(.window(let id, .shown)), .windowServer(.window(let id, .created)), .windowServer(.window(let id, .titleChanged)): try await refresh([id], after: event, in: session)
        default: await apply(observations: [event])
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
                let beneath = try session.connection.window(at: hover.cursor, below: hover.grip.window.id, reading: [])
                return beneath.map { window in guide.window.sameOwner(as: window) && window.bounds == guide.bounds } == true
            } catch {
                logger.warning("Could not confirm the window below the drop", error: error)
                return false
            }
        }
        return isHeld == false ? hover.withoutTargets : hover
    }

    private func confirm(_ hover: DragHoverEvent, in session: WindowServerSession) async {
        let isHeld = state.windows[hover.grip.windowID].map(hover.grip.matches) == true
        let confirmed = inputs.drags.admit(hover, at: clock.now, askingEvery: state.settings.input.eventTap.drag?.confirmationInterval ?? .zero) {
            do throws(WindowServerError) { return isHeld ? try session.connection.window(id: hover.grip.window.id, reading: []) : nil } catch {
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
            await apply(observations: [snapshot.map(DesktopEvent.windowObserved) ?? event])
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
            default: await session.snapshots(records, in: state).events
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
        observer.reread(when: reading.isIncomplete)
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
        switch dock {
        case observer.dock, nil: ()
        case let dock?: await reconcileParking(after: dock, in: session, whileCurrent: { (try? requireCurrent()) != nil })
        }
        let front = await RunningApplication.observedFrontmost()
        try requireCurrent()
        observer.displays = observation
        switch front {
        case .success(let application?) where application.process.pid == ownPID: ()
        case .success, .failure: await observeFrontmost(front, in: session)
        }
        try requireCurrent()
        await apply(observations: [event])
        try requireCurrent()
        try await refreshWindows(in: session)
    }

    private func reconcileParking(after dock: ProcessInstance, in session: WindowServerSession, whileCurrent isCurrent: () -> Bool) async {
        let opening = state.windows
        do throws(WindowServerError) {
            let (released, cleanup) = try await session.parkRegistry.reconcileParking()
            state.forgetParking(
                released.compactMap { entry in
                    let original = opening[.init(rawValue: entry.id)]
                    let isOwned =
                        original.flatMap { window in window.process.flatMap { process in window.ownerConnection.map { connection in entry.matches(process, connection: connection) } } } == true
                    return isOwned ? original.flatMap(state.current)?.id : nil
                })
            switch cleanup {
            case let failure?: logger.error("Could not release the retired parking Space", error: failure)
            case nil: observer.dock = isCurrent() ? dock : observer.dock
            }
        } catch { logger.error("Could not reconcile parked windows after the Dock changed", error: error) }
    }

    // --- [FOCUS]

    func reconcileFocus(_ unconfirmed: [CGWindowID], restoring restored: OrderedSet<LogicalWorkspaceKey>, in session: WindowServerSession) async throws(WindowControlError) {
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
        _ = try await apply(.focusObserved(focused), reconciling: restored)
    }

    private func observeFrontmost(_ change: Result<RunningApplication?, ApplicationError>, in session: WindowServerSession) async {
        let watch = observer.windows?.id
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
        case (.success, _): ()
        case (.failure(let error), _): retry(after: .application(error), watch: watch)
        }
    }

    private func finishFocus(_ id: UUID, watch: UUID) {
        switch observer.focus {
        case let focus? where focus.id == id && current(watch: watch):
            observer.focus = nil
            observer.reread()
        case .some, nil: ()
        }
    }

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
                switch try observed.get().map(WindowSnapshot.ID.init(rawValue:)) {
                case let id?:
                    switch owned(id) {
                    case .some where state.pendingWorkspacePlacement?.expected.pids.contains(application.process.pid) != true: ()
                    case .some, nil: try await refresh([id.rawValue], in: session)
                    }
                    _ = try requireCurrent()
                    let selected = try WindowControlError.require(owned(id), or: .windowServer(.unanswered))
                    _ = try WindowControlError.catching { try session.current(selected) }
                    return id
                case nil: return nil
                }
            }
            switch result.failure {
            case .cancelled?: ()
            case let error:
                retry(after: error, watch: watch)
                await apply(observations: [.focusObserved(result)])
            }
        }
    }
}

extension RunningApplication {
    @MainActor static func observedFrontmost() -> Result<RunningApplication?, ApplicationError> { Result { () throws(ApplicationError) in try RunningApplication.frontmost } }
}
