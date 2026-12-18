internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import ConcurrencyExtras
internal import CoreServices.AE
internal import Encoding
internal import Files
internal import Foundation
internal import Hosting
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System
internal import WindowServer

// --- [SERVICES] ------------------------------------------------------------------------

extension ApplicationSession {
    // --- [NOTIFICATION_HANDLE]

    final class NoticeElement: Hashable, Sendable {
        private let address: UInt

        init(retaining element: AXUIElement) { address = unsafe UInt(bitPattern: Unmanaged.passRetained(element).toOpaque()) }

        deinit { unsafe reference.release() }

        private var reference: Unmanaged<AXUIElement> {
            switch unsafe UnsafeRawPointer(bitPattern: address) {
            case let pointer?: unsafe Unmanaged.fromOpaque(pointer)
            case nil: preconditionFailure("A retained accessibility element cannot have a null address")
            }
        }

        var element: AXUIElement { withExtendedLifetime(self) { unsafe reference.takeUnretainedValue() } }

        static func == (left: NoticeElement, right: NoticeElement) -> Bool { left.element == right.element }

        func hash(into hasher: inout Hasher) { hasher.combine(element) }
    }

    // --- [LIFECYCLE]

    func observe(
        until stop: AsyncStream<Void>, receiving windows: @escaping @Sendable (@escaping @Sendable (Result<SessionRegistry.Notice, AutomationError>) async -> Void) async -> Void,
        started: @escaping @Sendable () async -> Void
    ) async {
        await Task.race {
            await self.follow(windows: windows, started: started)
        } against: {
            _ = await stop.first { _ in true }
        }
        await withTaskCancellationShield { await close() }
    }

    private nonisolated func follow(
        windows: @escaping @Sendable (@escaping @Sendable (Result<SessionRegistry.Notice, AutomationError>) async -> Void) async -> Void, started: @escaping @Sendable () async -> Void
    ) async {
        let lifetime = instance.lifetime(clock: SuspendingClock(), reportBackoff: policy.crashReportBackoff)
        await prepareObservation()
        await withDiscardingTaskGroup { group in
            group.addTask { await self.updates.stream.forEach { _ in _ = await self.update() } }
            group.addTask { await windows { notice in await self.note(notice) } }
            group.addTask { await self.windowUpdates.stream.forEach { _ in await self.refresh() } }
            await (Task.isCancelled ? nil : started)?()
            await lifetime.forEach { next in
                group.cancelAll()
                await self.publish(next)
            }
            group.cancelAll()
        }
    }

    private func prepareObservation() {
        observations = [\NSRunningApplication.isActive, \.isHidden, \.isFinishedLaunching].map { property in instance.application.observe(property) { [updates] _, _ in updates.continuation.yield() } }
        refresh()
        updates.continuation.yield()
    }

    private func close() async {
        closed = true
        stopping.finish()
        _ = await stepped.stream(initial: [()]).first { @Sendable _ in await self.steps == 0 }
        arrangement = ArrangementState()
        stepped.finish()
        let retired: URL? =
            switch state {
            case .exited: handleStore.tableFile.url
            case .running where instance.process.hasExited, .failed where instance.process.hasExited: handleStore.tableFile.url
            case .running, .failed: nil
            }
        switch retired {
        case let table?:
            switch Result(catching: { () throws(AutomationError) in try AutomationError.foundation { try table.ifPresent { try FileManager.default.removeItem(at: table) } } }) {
            case .success: ()
            case .failure(let error): send(.failure(error))
            }
        case nil: await relinquish()
        }
        observer?[case: \.success]?.invalidate()
        axWorkers.shutdown()
        observer = nil
        observations = []
        _ = pendingNotifications.withLock { queued in exchange(&queued, with: [:]) }
        updates.continuation.finish()
        windowUpdates.continuation.finish()
        live.finish()
        notified.values.forEach { channel in channel.finish() }
        eventReceipts.finish()
        absorbing.finish()
        windowAppeared.finish()
        let sample = exchange(&sampling, with: nil)?.task
        sample?.cancel()
        await sample?.value
    }

    func requireOpen() throws(AutomationError) {
        switch (closed || instance.process.hasExited, Task.isCancelled) {
        case (_, true): throw .init(.cancelled)
        case (true, false): throw .init(.system(.noSuchProcess))
        case (false, false): ()
        }
    }

    private nonisolated func noticed(_ element: AXUIElement, _ name: NSAccessibility.Notification, _ fields: [NSAccessibility.NotificationUserInfoKey: Any]) {
        switch name {
        case .eventProcessed: _ = EventReceipt.decode(fields, from: getpid()).map(eventReceipts.yield)
        default:
            let named = [NSAccessibility.NotificationUserInfoKey.uiElements, .remoteApplicationElements].flatMap { key in (fields[key] as? [AnyObject])?.compactMap(AXUIElement.decode) ?? [] }
            let cleared: Set<NSAccessibility.Notification> = menuVisibilityNotifications.contains(name) ? menuVisibilityNotifications : []
            let arrived: ContinuousClock.Instant = .now
            let changed: [(NoticeElement, (names: Set<NSAccessibility.Notification>, since: ContinuousClock.Instant))] = (named.isEmpty ? [element] : named).map { changed in
                (NoticeElement(retaining: changed), (names: [name], since: arrived))
            }
            let announcement: String? = (name == .announcementRequested ? (fields[.announcement] as? NSAttributedString)?.string ?? (fields[.announcement] as? String) : nil).flatMap { text in
                text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
            }
            pendingNotifications.withLock { pending in pending.merge(changed) { held, arrived in (names: held.names.subtracting(cleared).union(arrived.names), since: arrived.since) } }
            absorbing.yield(false)
            switch announcement {
            case let text?: announced.withLock { held in held.append((text, (fields[.priority] as? Int).flatMap(InstanceEvent.Change.Priority.level))) }
            case nil: ()
            }
            notified[name]?.yield(())
            updates.continuation.yield()
        }
    }

    private func note(_ notice: Result<SessionRegistry.Notice, AutomationError>) async {
        switch notice.map(\.notification) {
        case .failure(let failure): send(.failure(failure))
        case .success(.appUnresponsive):
            updates.continuation.yield()
            _ = await update(reconciling: false)
        case .success(.appResponsive):
            axWorkers.resetCircuit(for: instance.process.pid)
            updates.continuation.yield()
            _ = await update(reconciling: false)
        case .success(.created), .success(.shown):
            reconciliation.windowsChanged = true
            absorbing.yield(false)
            let untracked = notice[case: \.success]?.window.map { number in !open.values.contains { container in container.window == number } } ?? true
            switch untracked {
            case true: windowAppeared.yield(())
            case false: ()
            }
            windowUpdates.continuation.yield()
            updates.continuation.yield()
        case .success(.destroyed), .success(.hidden):
            reconciliation.windowsChanged = true
            absorbing.yield(false)
            windowUpdates.continuation.yield()
            updates.continuation.yield()
        case .success(.reordered):
            reconciliation.reordered = true
            windowUpdates.continuation.yield()
        case .success(.moved), .success(.resized), .success(.levelChanged), .success(.addedToSpace), .success(.removedFromSpace), .success(.activeSpaceChanged), .success(.secureInputEnabled),
            .success(.secureInputDisabled):
            windowUpdates.continuation.yield()
        }
    }

    // --- [OBSERVATION]

    func watch(_ next: ObservationMode) async {
        mode = next
        switch (next, steps) {
        case (.passive, 0): await relinquish()
        case (.active, _), (.passive, _): ()
        }
        await register()
        switch next {
        case .active: updates.continuation.yield()
        case .passive: ()
        }
    }

    func register() async {
        let ready = instance.isFinishedLaunching
        let launched = !registrationReady && ready
        switch launched {
        case true:
            axWorkers.resetCircuit(for: instance.process.pid)
            rejected = rejected.filter { _, answer in answer == .cannotComplete }
            supportsEventReceipts = nil
            assistance = assistance == .unmanaged ? .undecided : assistance
        case false: ()
        }
        registrationReady = ready
        switch observer {
        case .success?: ()
        case .failure?, nil:
            observer = Result { () throws(WindowServerError) in try AXObserverSession(pid: instance.process.pid) { [weak self] element, name, fields in self?.noticed(element, name, fields) } }
                .mapError(AutomationError.init)
        }
        let session = observer?[case: \.success]
        let tracking: ObservationMode = steps > 0 ? .active : mode
        let target = applicationElement
        let needsReceiptCheck = tracking == .active && supportsEventReceipts == nil && session != nil
        let appAttributes: [NSAccessibility.Attribute] = (launched ? [.preferredLanguage] : []) + (needsReceiptCheck ? [.supportsEventProcessedNotification] : [])
        let appRead: Result<AXAttributeBatch, WindowServerError>? = appAttributes.isEmpty ? nil : await axWorkers.readAttributes(of: [target], attributes: appAttributes)[0]
        switch appRead {
        case .success(let read)?:
            language =
                launched
                ? read.values[.preferredLanguage]?.text.flatMap { spoken in spoken.isEmpty ? nil : Locale.Language(identifier: Locale.canonicalLanguageIdentifier(from: spoken)) } ?? language
                : language
            supportsEventReceipts = needsReceiptCheck ? (read.values[.supportsEventProcessedNotification]?.bool == true) : supportsEventReceipts
        case .failure(let failure)? where !failure.reason.isAbsent: send(.failure(AutomationError(failure)))
        case .failure?, nil: ()
        }
        let wanted: Set<NSAccessibility.Notification> =
            switch tracking {
            case .active: Set(sessionNotifications).subtracting(supportsEventReceipts == true ? [] : [.eventProcessed])
            case .passive: passiveSessionNotifications.union([.uiElementDestroyed])
            }
        let pending = rejected.filter { _, answer in answer == .cannotComplete }.keys
        let unsupported = rejected.filter { _, answer in answer == .notificationUnsupported }.keys
        let adding = wanted.subtracting(answered).subtracting(unsupported)
        let removing = answered.union(pending).subtracting(wanted)
        switch session {
        case nil: ()
        case let observer?:
            let added = sessionNotifications.filter(adding.contains)
            let removed = steps == 0 ? sessionNotifications.filter(removing.contains) : []
            let additions = await observer.changeNotifications(.add, added, for: target)
            let removals = await observer.changeNotifications(.remove, removed, for: target)
            additions.forEach { notification, answer in
                switch answer {
                case .success, .notificationAlreadyRegistered:
                    answered.insert(notification)
                    rejected[notification] = nil
                default: rejected[notification] = answer
                }
            }
            answered.subtract(removed)
            removals.forEach { notification, answer in rejected[notification] = answer == .cannotComplete ? answer : nil }
            let routine: Set<AXError> = [.success, .cannotComplete, .notificationUnsupported, .notificationAlreadyRegistered, .notificationNotRegistered]
            (Array(additions) + Array(removals)).filter { _, answer in !routine.contains(answer) }.forEach { _, answer in send(.failure(AutomationError(answer, process: instance.process))) }
        }
    }

    // --- [WINDOWS]

    func refresh() {
        let process = instance.process.pid
        switch Result(catching: { () throws(AutomationError) in
            let listed = try InstanceState.Window.listed(in: connection, responsibleFor: process)
            connection.addObservedWindows(listed.map(\.number))
            let ordered = exchange(&reconciliation.reordered, with: false)
            let blocking = state.running?.status.is(\.unresponsive) == true
            let before = windows(blocking: blocking).keyed(by: \.number)
            reconciliation.rows = listed
            let shown = windows(blocking: blocking)
            let after = shown.keyed(by: \.number)
            let events: [(change: WindowNotification, window: InstanceState.Window)] = chain(shown.map(\.number), before.keys.sorted()).uniqued().flatMap {
                (number: CGWindowID) -> [(change: WindowNotification, window: InstanceState.Window)] in
                let changes: [WindowNotification] =
                    switch (before[number], after[number]) {
                    case (nil, _?): [.created]
                    case (_?, nil): [.destroyed]
                    case (let held?, let read?):
                        ([
                            (held.onScreen != read.onScreen && (read.spaces.isEmpty || held.hidden != read.hidden), read.onScreen ? .shown : .hidden), (held.layer != read.layer, .levelChanged),
                            (held.frame.origin != read.frame.origin, .moved), (held.frame.size != read.frame.size, .resized),
                            (!Set(read.spaces.map(\.id)).isSubset(of: held.spaces.map(\.id)), .addedToSpace), (!Set(held.spaces.map(\.id)).isSubset(of: read.spaces.map(\.id)), .removedFromSpace)
                        ] as [(changed: Bool, change: WindowNotification)]).filter(\.changed).map(\.change)
                    case (nil, nil): []
                    }
                return (after[number] ?? before[number]).map { row in changes.map { change in (change, row) } } ?? []
            }
            let touched = Dictionary(grouping: events, by: \.change).mapValues { group in Set(group.map(\.window.number)) }
            let destroyed = touched[.destroyed, default: []]
            connection.removeObservedWindows(destroyed)
            let hidden = touched[.hidden, default: []]
            let appeared = touched[.created, default: []].union(touched[.shown, default: []])
            reconciliation.notifiedWindows.removeAll { number, _ in after[number] == nil }
            switch appeared.first(where: { number in after[number]?.container == nil }) {
            case .some:
                reconciliation.windowsChanged = true
                updates.continuation.yield()
            case nil: ()
            }
            events.filter { event in event.window.container == nil || ![.created, .destroyed, .moved, .resized].contains(event.change) }.forEach { event in
                emit(.window(change: event.change, window: event.window))
            }
            arrangement = arrangement.removing(destroyed)
            shut(open.values.filter { container in container.window.map { number in destroyed.contains(number) || (container.kind == .menu && hidden.contains(number)) } ?? false })
            switch state.running {
            case let held?: publish(.running(activity(held.status, usage: held.usage)))
            case nil: ()
            }
            reconciliation.stepWindows.formUnion(steps > 0 ? appeared : [])
            let covering: Set<CGWindowID> =
                switch mode {
                case .active where ordered || !appeared.isEmpty:
                    try AutomationError.catching(as: AutomationError.Reason.init, ProcessSerial.frontProcess).map { front in
                        let stack = InstanceState.Window.listed(in: connection) { row in row.onScreen && !row.desktop && row.layer == CGWindowLevelForKey(.normalWindow) }
                        return Set((stack.firstIndex { row in row.owner == front }.map { ahead in stack[..<ahead] } ?? []).filter { row in row.owner == process }.map(\.number))
                    } ?? []
                case .active, .passive: reconciliation.lowered
                }
            let raised = !covering.isSubset(of: reconciliation.lowered) && covering.isDisjoint(with: reconciliation.stepWindows) ? covering : nil
            reconciliation.lowered = raised ?? reconciliation.lowered.intersection(covering)
            switch raised {
            case .some: _ = instance.application.unhide()
            case nil: ()
            }
        }) {
        case .success: ()
        case .failure(let failure): send(.failure(failure))
        }
    }

    func windows(blocking: Bool) -> [InstanceState.Window] {
        let placed = Dictionary(grouping: open.values, by: \.window)
        return reconciliation.rows.map { row in row.described(by: placed[row.number] ?? [], blocked: blocking || quitSent) }
    }

    // --- [STATE]

    private var reportedInputStall: Bool { state.running?.status[case: \.unresponsive]?.source == .windowServer }

    func recordAccessibilityReply(_ answered: Bool, asked: ContinuousClock.Instant) {
        let stalled = reconciliation.accessibilityStalled(after: policy.messagingTimeout)
        reconciliation.recordAccessibilityReply(answered, asked: asked, checked: .now)
        let changed = stalled != reconciliation.accessibilityStalled(after: policy.messagingTimeout)
        _ = changed || (answered && reportedInputStall) ? updates.continuation.yield() : nil
    }

    func update(reconciling: Bool = true) async -> InstanceState {
        func run() async -> InstanceState {
            switch reconciling {
            case true:
                self.reconciling += 1
                absorbing.yield(false)
            case false: ()
            }
            defer {
                switch reconciling {
                case true:
                    self.reconciling -= 1
                    absorbing.yield(absorbed)
                case false: ()
                }
            }
            let read: Result<InstanceState.Activity, AutomationError>? =
                closed
                ? nil
                : await Result { () async throws(AutomationError) -> InstanceState.Activity in
                    let marked: [AXUIElement: (names: Set<NSAccessibility.Notification>, since: ContinuousClock.Instant)]
                    switch reconciling {
                    case true:
                        let queued = pendingNotifications.withLock { queued in exchange(&queued, with: [:]) }
                        let noticed = Dictionary(uniqueKeysWithValues: queued.map { entry in (entry.key.element, entry.value) })
                        arrangement = arrangement.removing(arrangement.arrangementWindows.filter { _, element in noticed[element]?.names.contains(.uiElementDestroyed) == true }.keys)
                        marked = exchange(&reconciliation.deferredNotifications, with: [:]).merging(noticed) { deferred, arrived in
                            (
                                names: (arrived.names.isDisjoint(with: menuVisibilityNotifications) ? deferred.names : deferred.names.subtracting(menuVisibilityNotifications)).union(arrived.names),
                                since: arrived.since
                            )
                        }
                    case false: marked = [:]
                    }
                    let front = try AutomationError.catching(as: AutomationError.Reason.init, ProcessSerial.frontProcess)
                    let now = (active: front.map { pid in pid == instance.process.pid } ?? instance.isActive, hidden: instance.isHidden)
                    let announcements: [InstanceEvent.Change] = announced.withLock { queued in exchange(&queued, with: []) }.map { text, priority in .announced(text: text, priority: priority) }
                    let toggled: [(changed: Bool, change: InstanceEvent.Change)] = [
                        (now.active != activation.active, .frontmost(active: now.active)), (now.hidden != activation.hidden, .hidden(hidden: now.hidden))
                    ]
                    chain(announcements, toggled.filter(\.changed).map(\.change)).forEach(emit)
                    switch revealing && now.hidden ? instance : nil {
                    case let app?: _ = app.application.unhide()
                    case nil: ()
                    }
                    revealing = revealing && !now.hidden && !now.active
                    activation = now
                    switch marked.values.first(where: { held in !held.names.isDisjoint(with: windowNamingNotifications.union(passiveSessionNotifications).union([.uiElementDestroyed])) }) {
                    case .some: windowUpdates.continuation.yield()
                    case nil: ()
                    }
                    let thread = try AutomationError.catching(as: AutomationError.Reason.system) { () throws(Errno) in try MainThread(of: instance.process) }
                    let pending = try pendingInputAge()
                    let paused = [.stopped, .traced].contains(thread.state)
                    let held = paused || pending != nil
                    switch held {
                    case true:
                        switch reconciling {
                        case true: reconciliation.deferredNotifications = marked
                        case false: ()
                        }
                        return try activity(pending: pending, thread: thread.state)
                    case false: await register()
                    }
                    let (deferred, again): ([AXUIElement: (names: Set<NSAccessibility.Notification>, since: ContinuousClock.Instant)], Bool) =
                        switch await Result(catching: { () async throws(AutomationError) -> ([AXUIElement: (names: Set<NSAccessibility.Notification>, since: ContinuousClock.Instant)], Bool) in
                            let left: [AXUIElement: (names: Set<NSAccessibility.Notification>, since: ContinuousClock.Instant)] =
                                switch !reconciling || (instance.activationPolicy == .prohibited && marked.isEmpty) ? nil : marked {
                                case let active?: try await reconcile(active)
                                case nil: [:]
                                }
                            let trial: Result<Assistance, AutomationError>? = assistance == .undecided && (mode == .active || steps > 0) ? await enableManualAccessibility() : nil
                            assistance =
                                switch trial {
                                case .success(let decided): decided
                                case .failure(let refused) where [.unanswered, .unansweredMayHaveRun, .system(.noSuchProcess)].contains(refused.reason): throw refused
                                case .failure: instance.isFinishedLaunching ? .unmanaged : .undecided
                                case nil: assistance
                                }
                            switch trial {
                            case .failure(let refused)?: send(.failure(refused))
                            case .success?, nil: ()
                            }
                            return (left, !left.isEmpty)
                        }) {
                        case .success(let next): next
                        case .failure(let error) where [.unanswered, .unansweredMayHaveRun].contains(error.reason): (marked, false)
                        case .failure(let error): throw error
                        }
                    switch reconciling {
                    case true:
                        reconciliation.deferredNotifications = deferred
                        _ = again ? updates.continuation.yield() : nil
                    case false: ()
                    }
                    return try activity(pending: pendingInputAge())
                }
            let next: InstanceState? =
                switch (state, read) {
                case (.exited, _), (_, nil): nil
                case (_, .success(let activity)): .running(activity)
                case (_, .failure(let failure)) where failure.reason == .system(.noSuchProcess): nil
                case (_, .failure(let failure)): .failed(failure: failure)
                }
            switch next {
            case let next?: publish(next)
            case nil: ()
            }
            return state
        }
        return switch reconciling {
        case false: await run()
        case true:
            switch await Result(catching: { () async throws(AutomationError) in
                try await reconcileTurns.perform(for: 0, cancelled: AutomationError(.cancelled)) { () async throws(AutomationError) in await run() }
            }) {
            case .success(let updated): updated
            case .failure: state
            }
        }
    }

    private func publish(_ next: InstanceState) {
        let change: InstanceEvent.Change? =
            switch (state, next) {
            case (.running(let held), .running(let read)) where held.status == read.status: nil
            case (_, .running(let read)): .status(status: read.status)
            case (.exited(let held), .exited(let ended)) where held == ended: nil
            case (_, .exited(let ended)): .exited(termination: ended)
            case (_, .failed): nil
            }
        switch change {
        case let change?: emit(change)
        case nil: ()
        }
        sampling =
            mode == .active && sampling == nil && next.running?.status.is(\.unresponsive) == true && state.running?.status.is(\.unresponsive) != true
            ? (
                began: ContinuousClock.now,
                task: Task {
                    let report = await Result { () async throws(HostingError) -> URL in try await ProcessSampler.sample(instance.process, for: policy.messagingTimeout) }
                    switch state.running?.status[case: \.unresponsive] {
                    case .some: emit(report.map(InstanceEvent.Change.sampled(report:)))
                    case nil: ()
                    }
                    sampling = nil
                    updates.continuation.yield()
                }
            ) : sampling
        state = next
        send(.state(next))
    }

    private func pendingInputAge() throws(AutomationError) -> Duration? {
        try AutomationError.catching(as: AutomationError.Reason.init) { () throws(WindowServerError) in
            try (serial ?? ProcessSerial.of(instance.process.pid))?.pendingEventAge()
        }
    }

    private func activity(pending: Duration?, thread: MainThread.Status? = nil) throws(AutomationError) -> InstanceState.Activity {
        let asked = [reconciliation.accessibility?.silence?.since, sampling?.began].compactMap(\.self).min().map { began in began.duration(to: .now) }
        let pendingInput = pending.map { age in reportedInputStall || (asked.map { elapsed in elapsed < age } ?? true) } ?? false
        let source: InstanceState.Activity.Status.StallSource? =
            switch (pendingInput, reconciliation.accessibilityStalled(after: policy.messagingTimeout)) {
            case (true, _): .windowServer
            case (false, true): .accessibility
            case (false, false): nil
            }
        let status: InstanceState.Activity.Status =
            switch (source, thread) {
            case (let source?, let sampled?): .unresponsive(thread: sampled, source: source)
            case (let source?, nil):
                .unresponsive(
                    thread: try AutomationError.catching(as: AutomationError.Reason.system) { () throws(Errno) in try MainThread(of: instance.process).state },
                    source: source)
            case (nil, _): .init(ready: instance.isFinishedLaunching || open.values.contains(where: \.prompting))
            }
        let usage =
            source != nil
            ? (state.running?.usage?[case: \.success]?.start.map(Result.success) ?? Result { () throws(Errno) in try ResourceUsage(of: instance.process) }).flatMap { start in
                Result { () throws(Errno) in try ResourceUsage.Interval(since: start) }
            } : nil
        return activity(status, usage: usage)
    }

    private func activity(_ status: InstanceState.Activity.Status, usage: Result<ResourceUsage.Interval, Errno>?) -> InstanceState.Activity {
        InstanceState.Activity(status: status, active: activation.active, windows: windows(blocking: status.is(\.unresponsive)), usage: usage, statusItems: nil)
    }

    // --- [ASSISTANCE]

    private func enableManualAccessibility() async -> Result<Assistance, AutomationError> {
        let pid = instance.process.pid
        let ready = instance.isFinishedLaunching
        return switch Result(catching: { () throws(AutomationError) in try worker(for: applicationElement) }) {
        case .success(let worker):
            switch await Result(catching: { () async throws(WindowServerError) -> (settable: Bool, written: AXError?) in
                try await worker.access(applicationElement) { target throws(WindowServerError) in
                    let status = target.isSettable(.manualAccessibility)
                    let settable = try status.answer.answered(status.settable, process: pid) ?? false
                    return (settable, settable ? target.writeAttribute(.manualAccessibility, value: true as CFBoolean) : nil)
                }
            }) {
            case .success((true, let answer?)) where answer == .success || answer.isAbsent: .success(.manual)
            case .success((true, let answer?)): .failure(AutomationError(answer, process: instance.process))
            case .success((false, _)), .success((true, nil)): .success(ready ? .unmanaged : .undecided)
            case .failure(let failure): .failure(AutomationError(failure))
            }
        case .failure(let failure): .failure(failure)
        }
    }

    private func relinquish() async {
        let released: Result<Assistance, AutomationError>? =
            switch assistance == .manual ? Result(catching: { () throws(AutomationError) in try worker(for: applicationElement) }) : nil {
            case .success(let worker)?:
                switch await Result(catching: { () async throws(WindowServerError) in
                    try await worker.access(applicationElement) { target in target.writeAttribute(.manualAccessibility, value: false as CFBoolean) }
                }) {
                case .success(let answer) where answer == .success || answer.isAbsent: .success(.undecided)
                case .success(let answer): .failure(AutomationError(answer, process: instance.process))
                case .failure(let failure) where failure.reason == .noSuchProcess: .success(.undecided)
                case .failure(let failure): .failure(AutomationError(failure))
                }
            case .failure(let failure)? where failure.reason == .system(.noSuchProcess): .success(.undecided)
            case .failure(let failure)?: .failure(failure)
            case nil: nil
            }
        assistance = released?[case: \.success] ?? assistance
        switch released {
        case .failure(let failure)?: send(.failure(failure))
        case .success?, nil: ()
        }
    }

    func shifted() async -> Bool {
        let read = await axWorkers.readAttributes(of: [applicationElement], attributes: [.enhancedUserInterface, .manualAccessibility])[0]
        switch read {
        case .failure(let failure) where !failure.reason.isAbsent: send(.failure(AutomationError(failure)))
        case .success, .failure: ()
        }
        let assisted: Bool? = read[case: \.success].map { read in read.values.values.contains { value in value.bool == true } }
        let changed: Bool = assisted.map { assisted in assisted != (assistance == .manual) } ?? false
        assistance = assisted == true ? .manual : assistance
        return changed
    }

    // --- [QUIT]

    public enum QuitMode: String, Decodable, Sendable {
        case asking
        case saving
        case discarding
        case forcing

        var saveOptions: (quitting: OSType, closing: OSType?)? {
            switch self {
            case .asking: (OSType(kAEAsk), nil)
            case .saving: (OSType(kAEYes), OSType(kAEYes))
            case .discarding: (OSType(kAENo), OSType(kAENo))
            case .forcing: nil
            }
        }
    }

    public func quit(_ mode: QuitMode) async throws(AutomationError) -> (state: InstanceState, released: AutomationError?) {
        try requireOpen()
        let options = mode.saveOptions
        let scripted: Installation? = try AutomationError.catching(as: AutomationError.Reason.init) { () throws(ApplicationError) in
            try options.flatMap { _ in instance.bundleURL }.map { url throws(ApplicationError) in try Installation(at: url) }.flatMap { installation throws(ApplicationError) in
                try installation.scriptable ? installation : nil
            }
        }
        let commands: [ScriptingDictionary.Command] =
            switch scripted {
            case let scripted?: try await dictionaries.dictionary(of: scripted).commands
            case nil: []
            }
        let accepts = { (eventClass: AEEventClass, eventID: AEEventID) in
            commands.contains { command in command.eventClass == eventClass && command.eventID == eventID && command.parameters.contains { parameter in parameter.code == AEKeyword(keyAESaveOptions) }
            }
        }
        let quitting: OSType? = accepts(AEEventClass(kCoreEventClass), AEEventID(kAEQuitApplication)) ? options?.quitting : nil
        let closing: OSType? = quitting == nil && accepts(AEEventClass(kAECoreSuite), AEEventID(kAEClose)) ? options?.closing : nil
        let pid = instance.process.pid
        let excluding: @Sendable (NSRunningApplication) -> Bool = { application in application.processIdentifier == pid }
        let hold = try await foregroundGrant.holding(excluding: excluding) { () async throws(AutomationError) -> InstanceState in
            let stream = messages()
            quitSent = true
            defer { quitSent = false }
            return switch (mode, open.values.first(where: \.prompting)) {
            case (.asking, _?), (.saving, _?), (.discarding, _?): state
            case (.forcing, _), (_, nil):
                try await Task.race(
                    { () async throws(AutomationError) -> InstanceState in
                        let settled = await stream.reductions((state: InstanceState?.none, prompted: false)) { watch, message in
                            (message.state, watch.prompted || message.event?.change.is(\.prompting) == true)
                        }.first { watch in
                            switch (watch.state, mode) {
                            case (.exited(let termination), _): !termination.reportPending
                            case (.failed, .forcing): false
                            case (.failed, _): true
                            case (.running, .asking), (.running, .saving), (.running, .discarding): watch.prompted
                            case (.running, .forcing), (nil, _): false
                            }
                        }
                        return switch settled?.state {
                        case .failed(let failure) where mode != .forcing: throw failure
                        case let state?: state
                        case nil: await self.state
                        }
                    },
                    until: { [instance, deadline = policy.messagingTimeout * 5] () async -> Result<InstanceState, AutomationError>? in
                        let deliver = { (eventClass: AEEventClass, eventID: AEEventID, parameters: sending [(AEKeyword, NSAppleEventDescriptor)]) async -> Result<Void, ApplicationError> in
                            let event = NSAppleEventDescriptor.event(class: eventClass, id: eventID, target: NSAppleEventDescriptor(processIdentifier: pid), parameters: parameters)
                            do throws(ApplicationError) { return .success(try await NSAppleEventDescriptor.send(event, within: deadline, reading: { _ in })) } catch { return .failure(error) }
                        }
                        let kill = { (signal: Int32) -> AutomationError? in
                            switch Result(catching: { () throws(ProcessError) in try instance.process.signal(signal) }) {
                            case .success: nil
                            case .failure(let error) where error.reason[case: \.system] == .noSuchProcess: nil
                            case .failure(let error): AutomationError(.process(error))
                            }
                        }
                        let closed: Result<Void, ApplicationError> =
                            switch (closing, AppleEventValue.Ordinal.every.specifier(DescType(cDocument))) {
                            case (let saving?, let every?):
                                await deliver(
                                    AEEventClass(kAECoreSuite), AEEventID(kAEClose), [(AEKeyword(keyDirectObject), every), (AEKeyword(keyAESaveOptions), NSAppleEventDescriptor(enumCode: saving))])
                            case (nil, _), (_, nil): .success(())
                            }
                        let asked: Result<Void, ApplicationError>? =
                            switch (mode, closed) {
                            case (.forcing, _): nil
                            case (_, .failure(let error)) where error.reason[case: \.replied]?.0.code != OSStatus(errAENoSuchObject): .failure(error)
                            case (_, .success), (_, .failure):
                                await deliver(
                                    AEEventClass(kCoreEventClass), AEEventID(kAEQuitApplication),
                                    quitting.map { saving in [(AEKeyword(keyAESaveOptions), NSAppleEventDescriptor(enumCode: saving))] } ?? [])
                            }
                        let refusal: AutomationError? =
                            switch asked {
                            case nil: kill(SIGKILL)
                            case .success: nil
                            case .failure where instance.process.hasExited: nil
                            case .failure(let error) where error.reason[case: \.undelivered] == AppleEventStatus(OSStatus(procNotFound)): kill(SIGTERM)
                            case .failure(let error) where mode == .asking && error.reason.is(\.notPermitted): instance.application.terminate() ? nil : AutomationError(.event(error))
                            case .failure(let error): AutomationError(.event(error))
                            }
                        return refusal.map(Result.failure)
                    })
            }
        }
        return (try hold.value.get(), hold.released)
    }
}
