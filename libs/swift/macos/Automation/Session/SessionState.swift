internal import Errors
internal import AppKit
internal import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import Concurrency
internal import Foundation
internal import Processes
internal import Synchronization
internal import WindowServer
internal import Diagnostics
internal import OrderedCollections
internal import System

// --- [SERVICES] ------------------------------------------------------------------------

extension ApplicationSession {
    // --- [WINDOWS]

    func refresh() {
        guard !closed else { return }
        let process: pid_t = instance.process.pid
        let catalog = WindowCatalog(connection: connection)
        let listedResult = Result { () throws(DomainError<AutomationReason>) in
            try InstanceState.Window.all(.optionAll, catalog: catalog, of: process, remote: true)
        }
        guard case .success(let listed) = listedResult else {
            if case .failure(let error) = listedResult { send(.failure(error)) }
            return
        }
        let ordered: Bool = exchange(&reconciliation.reordered, with: false)
        let running: InstanceState.Activity? = state[case: \.running]
        let blocking: Bool = running?.status.is(\.unresponsive) == true
        let before: [CGWindowID: InstanceState.Window] = Dictionary(windows(blocking: blocking).map { row in (row.number, row) }) { first, _ in first }
        reconciliation.rows = listed
        let numbered: Set<CGWindowID> = Set(listed.map(\.number))
        reconciliation.notifiedWindows = reconciliation.notifiedWindows.filter { number, _ in numbered.contains(number) }
        let shown: [InstanceState.Window] = windows(blocking: blocking)
        let after: [CGWindowID: InstanceState.Window] = Dictionary(shown.map { row in (row.number, row) }) { first, _ in first }
        let numbers: OrderedSet<CGWindowID> = OrderedSet(shown.map(\.number) + before.keys.sorted())
        let events: [(change: WindowNotification, window: InstanceState.Window)] = numbers.flatMap { number -> [(WindowNotification, InstanceState.Window)] in
            guard let row = after[number] ?? before[number] else { return [] }
            let changes: [WindowNotification] =
                switch (before[number], after[number]) {
                    case (.none, .some): [.created]
                    case (.some, .none): [.destroyed]
                    case (.some(let held), .some(let read)):
                        [
                            held.onScreen != read.onScreen && (read.spaces.isEmpty || held.hidden != read.hidden) ? (read.onScreen ? .shown : .hidden) : nil,
                            held.layer != read.layer ? .levelChanged : nil,
                            held.frame.origin != read.frame.origin ? .moved : nil,
                            held.frame.size != read.frame.size ? .resized : nil,
                            Set(read.spaces.map(\.id)).isSubset(of: held.spaces.map(\.id)) ? nil : .addedToSpace,
                            Set(held.spaces.map(\.id)).isSubset(of: read.spaces.map(\.id)) ? nil : .removedFromSpace,
                        ].compactMap(\.self)
                    case (.none, .none): []
                }
            return changes.map { change in (change, row) }
        }
        for event in events where event.window.container == nil || ![WindowNotification.created, .destroyed, .moved, .resized].contains(event.change) {
            emit(.window(change: event.change, window: event.window))
        }
        let gone: [CGWindowID: Bool] = Dictionary(
            events.compactMap { event -> (CGWindowID, Bool)? in
                switch event.change {
                    case .destroyed: (event.window.number, true)
                    case .hidden: (event.window.number, false)
                    default: nil
                }
            }
        ) { first, second in first || second }
        for (number, destroyed) in gone where destroyed { forgetArrangement(of: number) }
        for container in open.values {
            switch (container.window.flatMap { number in gone[number] }, container.kind) {
                case (true?, _), (false?, .menu): shut(container)
                case (false?, _), (nil, _): continue
            }
        }
        if case .running(var activity) = state {
            activity.windows = windows(blocking: blocking)
            publish(.running(activity))
        }
        let appeared: [CGWindowID] = events.filter { event in [WindowNotification.shown, .created].contains(event.change) }.map(\.window.number)
        if steps.running > 0 { reconciliation.stepWindows.formUnion(appeared) }
        if mode == .active, ordered || !appeared.isEmpty { reorder() }
    }

    private func reorder() {
        let process: pid_t = instance.process.pid
        let frontResult = Result { () throws(DomainError<AutomationReason>) in try DomainError<AutomationReason>.mapping(ProcessSerial.frontProcess()) }
        guard case .success(let front) = frontResult else {
            if case .failure(let error) = frontResult { send(.failure(error)) }
            return
        }
        let catalog = WindowCatalog(connection: connection)
        let normalResult = Result { () throws(DomainError<AutomationReason>) in
            try InstanceState.Window.all([.optionOnScreenOnly, .excludeDesktopElements], catalog: catalog)
                .filter { row in row.layer == CGWindowLevelForKey(.normalWindow) }
        }
        guard case .success(let normal) = normalResult else {
            if case .failure(let error) = normalResult { send(.failure(error)) }
            return
        }
        let ahead: Int = front == process ? 0 : normal.firstIndex { row in row.owner == front } ?? 0
        let aheadNumbers: [CGWindowID] = normal[..<ahead].filter { row in row.owner == process }.map(\.number)
        let covering: Set<CGWindowID> = Set(aheadNumbers)
        let raised: Bool = !covering.isSubset(of: reconciliation.lowered) && covering.isDisjoint(with: reconciliation.stepWindows)
        reconciliation.lowered = raised ? covering : reconciliation.lowered.intersection(covering)
        if raised { _ = instance.unhide() }
    }

    func update() -> InstanceState {
        guard !closed else { return state }
        let subject: String = instance.displayName
        let noticedNow: [AXUIElement: Set<NSAccessibility.Notification>] = pendingNotifications.withLock { held in exchange(&held, with: [:]) }
        for (number, element) in arrangement.arrangementWindows where noticedNow[element]?.contains(.uiElementDestroyed) == true { forgetArrangement(of: number) }
        let marked: [AXUIElement: Set<NSAccessibility.Notification>] = exchange(&reconciliation.deferredNotifications, with: [:]).merging(noticedNow) { kept, read in
            (read.isDisjoint(with: menuVisibilityNotifications) ? kept : kept.subtracting(menuVisibilityNotifications)).union(read)
        }
        let receivedAnnouncements = announced.withLock { held in exchange(&held, with: []) }
        for (text, priority) in receivedAnnouncements { emit(.announced(text: text, priority: priority)) }
        let now: (active: Bool, hidden: Bool) = (instance.isActive, instance.isHidden)
        if now.active != activation.active { emit(.frontmost(active: now.active)) }
        if now.hidden != activation.hidden { emit(.hidden(hidden: now.hidden)) }
        if revealing, now.hidden { _ = instance.unhide() }
        revealing = revealing && !now.hidden && !now.active
        activation = now
        if marked.values.contains(where: { names in names.contains(.titleChanged) }) { windowUpdates.continuation.yield() }
        let read = Result { () throws(DomainError<AutomationReason>) -> InstanceState.Activity in
            let thread: MainThread =
                switch Result(catching: { () throws(Errno) in try MainThread(of: instance.process) }) {
                    case .success(let thread): thread
                    case .failure(let error): throw DomainError<AutomationReason>(subject: subject, reason: .system(error))
                }
            let pending: Duration? = try DomainError<AutomationReason>.mapping(serial?.pendingEventAge())
            let held: Bool = [.stopped, .traced].contains(thread.state) || pending != nil
            let running: InstanceState.Activity? = state[case: \.running]
            let standing: Bool = running?.status.is(\.unresponsive) == true
            let inFlight: Duration? = [reconciliation.unanswered, sampling?.began].compactMap(\.self).min().map { began in began.duration(to: .now) }
            let stalled: Bool =
                switch (pending, inFlight) {
                    case (.none, _): false
                    case (.some, .none): true
                    case (.some(let age), .some(let asked)): standing || asked < age
                }
            if held { reconciliation.deferredNotifications = marked }
            do throws(DomainError<AutomationReason>) {
                if !held, instance.activationPolicy != .prohibited || !marked.isEmpty { try reconcile(marked) }
                let writes: Bool = if case .undecided = assistance { !held && mode == .active } else { false }
                let accepts: Bool = try writes ? applicationElement.settable(.manualAccessibility) : false
                let refused: DomainError<AutomationReason>? = accepts ? manuallyAccessible(true) : nil
                if let refused, refused.reason.is(\.unanswered) || refused.reason.is(\.unansweredMayHaveRun) || refused.reason == .system(.noSuchProcess) { throw refused }
                if writes { assistance = accepts && refused == nil ? .manual : .unmanaged }
                if let refused { send(.failure(refused)) }
            } catch  where error.reason.is(\.unanswered) || error.reason.is(\.unansweredMayHaveRun) {
                reconciliation.deferredNotifications = marked
            }
            let ready: Bool = instance.isFinishedLaunching || open.values.contains(where: \.prompting)
            let status: InstanceState.Activity.Status =
                switch (stalled, ready) {
                    case (true, _): .unresponsive(thread: thread.state)
                    case (false, false): .launching
                    case (false, true): .responding
                }
            let began: ResourceUsage? = state[case: \.running]?.usage?[case: \.success]?.start
            let usage: Result<ResourceUsage.Interval, Errno>? =
                stalled
                ? Result { () throws(Errno) -> ResourceUsage.Interval in
                    let start: ResourceUsage = if let began { began } else { try ResourceUsage(of: instance.process) }
                    return try ResourceUsage.Interval(since: start)
                } : nil
            return InstanceState.Activity(status: status, active: activation.active, windows: windows(blocking: stalled), usage: usage, statusItems: nil)
        }
        switch read {
            case .success(let activity): publish(.running(activity))
            case .failure(let failure) where failure.reason == .system(.noSuchProcess): break
            case .failure(let failure): publish(.failed(failure: failure))
        }
        return state
    }

    func windows(blocking: Bool) -> [InstanceState.Window] {
        let placed: [CGWindowID: [Container]] = Dictionary(grouping: open.values.filter { container in container.window != nil }) { container in
            container.window ?? kCGNullWindowID
        }
        return reconciliation.rows.map { row in
            let held: [Container] = placed[row.number] ?? []
            var described: InstanceState.Window = row.described(
                by: held.first { container in container.parent == nil } ?? held.first,
                blocking: (blocking || quitSent) && row.onScreen && row.layer == CGWindowLevelForKey(.modalPanelWindow),
            )
            described.prompting = described.prompting || held.contains(where: \.prompting)
            return described
        }
    }

    func publish(_ next: InstanceState) {
        guard !state.is(\.exited) || next.is(\.exited) else { return }
        let before: InstanceState.Activity? = state[case: \.running]
        let after: InstanceState.Activity? = next[case: \.running]
        if let after, after.status != before?.status { emit(.status(status: after.status)) }
        if mode == .active, sampling == nil, after?.status.is(\.unresponsive) == true, before?.status.is(\.unresponsive) != true {
            let process: ProcessInstance = instance.process
            sampling = (
                ContinuousClock.now,
                Task {
                    let sampled: Result<URL, DomainError<DiagnosticReason>> = await Result { () async throws(DomainError<DiagnosticReason>) -> URL in
                        try await ProcessSampler.sample(process, for: policy.messagingTimeout)
                    }
                    let currentRunning: InstanceState.Activity? = self.state[case: \.running]
                    if currentRunning?.status.is(\.unresponsive) == true { self.emit(sampled.map(InstanceEvent.Change.sampled(report:))) }
                    self.sampling = nil
                    _ = self.update()
                },
            )
        }
        if let ending = next[case: \.exited], state[case: \.exited] != ending { emit(.exited(termination: ending)) }
        state = next
        send(.state(next))
    }
}
