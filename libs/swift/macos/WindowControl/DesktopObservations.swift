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

    func watch(_ windows: Set<CGWindowID>) throws(WindowServerError) {
        switch events.watchedWindows {
        case windows: ()
        default: try events.watch(windows)
        }
    }

    func cancel() {
        retry.finish()
        events.cancel()
    }
}

struct DesktopObserver {
    final class Focus: Sendable {
        let application: RunningApplication
        let id: UUID
        let task: Task<Void, Never>

        init(of application: RunningApplication, id: UUID, _ task: Task<Void, Never>) { (self.application, self.id, self.task) = (application, id, task) }

        deinit { task.cancel() }
    }

    var windows: WindowSubscription?
    var displays: Display.Observation?
    var dock: ProcessInstance?
    private(set) var focus: Focus?
    private var retiring: [Task<Void, Never>] = []

    mutating func end(_ watch: WindowSubscription) {
        let isCurrent = windows?.id == watch.id
        (windows, displays) = isCurrent ? (nil, nil) : (windows, displays)
        watch.cancel()
    }

    func reread() { windows?.retry.yield() }

    func reread(for unconfirmed: some Sequence) { unconfirmed.forEach { _ in reread() } }

    func focus(of application: RunningApplication?) -> Focus? { focus.flatMap { held in held.application.process == application?.process ? held : nil } }

    mutating func follow(_ next: Focus?) {
        let previous = next === focus ? nil : focus
        focus = next
        previous?.task.cancel()
        retiring += [previous?.task].compactMap(\.self)
    }

    mutating func retired() -> [Task<Void, Never>] { exchange(&retiring, with: []) }

    mutating func cancel() -> [Task<Void, Never>] {
        follow(nil)
        return retired()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowController {
    var managedWindowIDs: Set<CGWindowID> { Set(state.windows.keys.lazy.map(\.rawValue)) }

    // --- [WATCH]

    func current(watch: UUID?) -> Bool { !Task.isCancelled && !stop.isResolved && watch == observer.windows?.id }

    private func requireCurrent(_ watch: UUID?) throws(WindowControlError) {
        try WindowControlError.require(current(watch: watch) && (watch == nil || observer.displays?.isCurrent == true), .cancelled)
    }

    private func watchWindows() throws(WindowControlError) {
        let subscription = publication.isNested ? nil : observer.windows
        try WindowControlError.catching { try subscription?.watch(managedWindowIDs) }
    }

    func followWindows() { do throws(WindowControlError) { try watchWindows() } catch { retry(after: error, watch: observer.windows?.id) } }

    private func retry(after error: WindowControlError, watch: UUID?) {
        switch error {
        case _ where error == .cancelled || !current(watch: watch): return
        default:
            observer.reread()
            logger.error("Window observation failed", error: error)
        }
    }

    func retryWindowWatch(in session: WindowServerSession, watch: UUID) async {
        do { try await clock.sleep(for: state.settings.input.windowNotificationRetryInterval) } catch { return }
        await observe {
            await recovering(watch) { () async throws(WindowControlError) in
                try requireCurrent(watch)
                switch (state.focusFailure, observer.focus, state.frontmost) {
                case (_?, _, _), (nil, nil, _?): await observeFrontmost(RunningApplication.observedFrontmost(), in: session)
                case (nil, _, _): ()
                }
                try await refreshWindows(in: session)
            }
        }
    }

    private func recovering(_ watch: UUID?, _ work: () async throws(WindowControlError) -> Void) async {
        do throws(WindowControlError) { try await work() } catch { retry(after: error, watch: watch) }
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
        await observe {
            switch gesture {
            case let gesture? where isRefused: await withdraw(gesture)
            case _ where current(watch: watch): await recovering(watch) { () async throws(WindowControlError) in try await reconcile(event, in: session) }
            default: return
            }
        }
        await observer.retired().async.forEach { task in await task.value }
    }

    private func reconcile(_ event: DesktopEvent, in session: WindowServerSession) async throws(WindowControlError) {
        let watch = observer.windows?.id
        switch event {
        case .displaysChanged(let displays, _, _, _, let dock, let observation): try await reconcile(displays, dock: dock, observation: observation, event, in: session)
        case .keyboardLayoutChanged(let layouts):
            inputs.layouts = layouts
            let shortcuts = SystemWindowCommand.switcherShortcuts(on: layouts)
            inputs.tap?.update { context in context.switcherShortcuts = shortcuts }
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
        let watch = observer.windows?.id
        let observed =
            switch ids {
            case let ids?: try await windowObservations(ids, in: session)
            case nil: try await session.observations(registered(in: session), in: state, pending: nil)
            }
        try WindowControlError.require(current(watch: watch), .cancelled)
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
        let confirmed = inputs.drags.admit(hover, at: .now, askingEvery: state.settings.input.eventTap.drag?.confirmationInterval ?? .zero) {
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
        let isKnown = record.map { record in state.previousWindow(for: record) != nil && state.windows[.init(rawValue: id)]?.process?.hasExited != true }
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

    private func retire(_ windows: [CGWindowID], in session: WindowServerSession) async {
        windows.forEach(session.connection.forget(windowID:))
        await apply(observations: windows.map { id in .windowServer(.window(id, .destroyed)) })
    }

    private func registered(
        _ ids: [CGWindowID]? = nil, in session: WindowServerSession, reading fields: WindowRecord.Fields = .standard, pending: WorkspacePlacementPlan? = nil
    ) async throws(WindowControlError) -> IdentifiedArrayOf<WindowRecord> {
        let watch = observer.windows
        let reading = try WindowControlError.catching { try session.watched(ids, in: state, reading: fields, pending: pending, events: watch?.events) }
        publication.nest(1)
        defer { publication.nest(-1) }
        await retire(reading.gone, in: session)
        try WindowControlError.require(current(watch: watch?.id), .cancelled)
        observer.reread(for: reading.missing)
        return reading.records
    }

    func windowObservations(in session: WindowServerSession, pending: WorkspacePlacementPlan? = nil) async -> [DesktopEvent] {
        let watch = observer.windows?.id
        do throws(WindowControlError) { return try await session.observations(registered(in: session, pending: pending), in: state, pending: pending) } catch {
            retry(after: error, watch: watch)
            return []
        }
    }

    func windowObservations(_ ids: [CGWindowID], in session: WindowServerSession, reading fields: WindowRecord.Fields = .all) async throws(WindowControlError) -> [DesktopEvent] {
        ids.isEmpty ? [] : try await session.windowObservations(registered(ids, in: session, reading: fields), in: state)
    }

    private func refreshWindows(in session: WindowServerSession) async throws(WindowControlError) {
        let watch = observer.windows?.id
        let observed = try await session.observations(registered(in: session), in: state, pending: nil)
        try requireCurrent(watch)
        await apply(observations: observed)
        try requireCurrent(watch)
        try refreshDragTargets()
        try watchWindows()
        ready?.resolve()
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

    private func observeFrontmost(_ change: Result<RunningApplication?, ApplicationError>, in session: WindowServerSession) async {
        let watch = observer.windows?.id
        observer.follow(observer.focus(of: change.success.flatMap(\.self)))
        await apply(observations: [.frontmostChanged(change)])
        switch (change, watch) {
        case (.success(let application?), let watch?) where observer.focus == nil && current(watch: watch): observer.follow(followFocus(of: application, watch: watch, in: session))
        case (.success, _): ()
        case (.failure(let error), _): retry(after: .application(error), watch: watch)
        }
    }

    private func followFocus(of application: RunningApplication, watch: UUID, in session: WindowServerSession) -> DesktopObserver.Focus {
        let id = UUID()
        return DesktopObserver.Focus(
            of: application, id: id,
            Task { [weak self] in
                do throws(WindowServerError) {
                    try await session.connection.focusedWindowChanges(of: application.process.pid).forEach { change in await self?.observeFocus(change, observation: id, watch: watch, in: session) }
                } catch { await self?.observeFocus(.failure(error), observation: id, watch: watch, in: session) }
                await self?.finishFocus(id, watch: watch)
            })
    }

    private func finishFocus(_ id: UUID, watch: UUID) {
        switch observer.focus {
        case let focus? where focus.id == id && current(watch: watch):
            observer.follow(nil)
            observer.reread()
        case .some, nil: ()
        }
    }

    private func observeFocus(_ change: Result<CGWindowID?, WindowServerError>, observation: UUID, watch: UUID, in session: WindowServerSession) async {
        await observe {
            func requireCurrent() throws(WindowControlError) -> RunningApplication {
                let front = state.frontmost?.process
                let focus = observer.focus.flatMap { focus in focus.id == observation && front == focus.application.process ? focus : nil }
                return try WindowControlError.require(current(watch: watch) && !Task.isCancelled ? focus?.application : nil, or: .cancelled)
            }
            let result = await Result { () async throws(WindowControlError) -> WindowSnapshot.ID? in
                let application = try requireCurrent()
                let observed = change.failure == nil ? change.mapError(WindowControlError.windowServer) : await session.readFocus(of: application)
                let owned = { (id: WindowSnapshot.ID) in self.state.windows[id].flatMap { window in window.process == application.process ? window : nil } }
                _ = try requireCurrent()
                switch try observed.get().map(WindowSnapshot.ID.init(rawValue:)) {
                case let id?:
                    switch owned(id) {
                    case .some where state.pendingWorkspacePlacement?.expectsWindow(pid: application.process.pid) != true: ()
                    case .some, nil: try await refresh([id.rawValue], in: session)
                    }
                    _ = try requireCurrent()
                    let selected = try WindowControlError.require(owned(id), or: .windowServer(.unanswered))
                    _ = try WindowControlError.catching { try session.current(selected) }
                    return id
                case nil: return nil
                }
            }
            switch result {
            case .failure(let error) where error == .cancelled: return
            case .failure(let error): retry(after: error, watch: watch)
            case .success: ()
            }
            await apply(observations: [.focusObserved(result)])
        }
    }

    func reconcileFocus(_ unconfirmed: [CGWindowID], restoring restored: OrderedSet<LogicalWorkspaceKey>, in session: WindowServerSession) async throws(WindowControlError) {
        let front = await RunningApplication.observedFrontmost()
        let application = front.success.flatMap(\.self).flatMap { application in application.process.pid == ownPID ? nil : application }
        let reading: Result<CGWindowID?, WindowControlError> =
            switch (application, front.failure) {
            case (let application?, _): await session.readFocus(of: application)
            case (nil, let error?): .failure(.application(error))
            case (nil, nil): .success(nil)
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
}

extension RunningApplication {
    @MainActor static func observedFrontmost() -> Result<RunningApplication?, ApplicationError> { Result { () throws(ApplicationError) in try RunningApplication.frontmost } }
}
