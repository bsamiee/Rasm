internal import AccessibilityControl
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreServices.AE
internal import Darwin
internal import Encoding
internal import Files
internal import Foundation
internal import OrderedCollections
internal import Processes
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension ApplicationSession {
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

        func settled<C: Clock<Duration>>(
            in messages: some AsyncSequence<Message, Never> & Sendable, until settlement: C.Instant, expiry: ContinuousClock.Instant? = nil, clock: C
        ) async throws(AutomationError) -> InstanceState? {
            let end = expiry.map { limit in min(settlement, clock.now.advanced(by: ContinuousClock.now.duration(to: limit))) } ?? settlement
            let settled = await Task.withDeadline(at: end, clock: clock) {
                await messages.reductions((state: InstanceState?.none, prompted: false)) { watch, message in (message.state ?? watch.state, watch.prompted || message.event?.change.prompting != nil) }
                    .first { watch in
                        switch watch.state {
                        case .exited(let termination): !termination.reportPending
                        case .failed: self != .forcing
                        case .running(let activity): self != .forcing && (watch.prompted || activity.prompting)
                        case nil: false
                        }
                    }
            }
            return switch settled??.state {
            case .failed(let failure): throw failure
            case let state: state
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AsyncSequence where Failure == Never {
    func forEach(resting multiple: Double, clock: some Clock<Duration>, until demands: () async -> AsyncStream<Void>, perform operation: (Element) async -> Void) async {
        await forEach { element in
            let started = clock.now
            await operation(element)
            let rest = started.duration(to: clock.now) * multiple
            let demand = await demands()
            _ = await Task.withDeadline(in: rest, clock: clock) { await demand.first { _ in true } }
        }
    }
}

extension ApplicationSession {

    // --- [LIFECYCLE]

    public func quit(
        _ mode: QuitMode, within limit: Duration? = nil, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(AutomationError) -> (state: InstanceState, released: AutomationError?) {
        let limit = limit ?? policy.timing.foregroundHold
        let expiryForSettlement = clock.now.advanced(by: limit)
        let expiry = ContinuousClock.now.advanced(by: limit)
        let requireTime = { @Sendable () throws(AutomationError) in
            try AutomationError.checkCancellation()
            try AutomationError.require(clock.now < expiryForSettlement && ContinuousClock.now < expiry, .pastReplyDeadline(limit))
        }
        try requireOpen()
        try requireTime()
        return try await mode != .forcing && isPrompting ? (state, nil) : quit(mode, until: expiryForSettlement, expiry: expiry, clock: clock, requiring: requireTime)
    }

    private func quit<C: Clock<Duration>>(
        _ mode: QuitMode, until settlement: C.Instant, expiry: ContinuousClock.Instant, clock: C, requiring requireTime: @escaping @Sendable () throws(AutomationError) -> Void
    ) async throws(AutomationError) -> (state: InstanceState, released: AutomationError?) {
        let options = mode.saveOptions
        let (quitting, closing) = try await quitOptions(options, for: mode, among: declaredCommands(for: mode, by: expiry))
        let hold = try await foregroundGrant.holding(excluding: instance.matches, requiring: requireTime) { () async throws(AutomationError) -> InstanceState in
            try requireOpen()
            try requireTime()
            let stream = messages()
            let delivery = Deferred<Void, AutomationError>()
            quitSent = true
            channels.demanded.yield(())
            defer { quitSent = false }
            return if mode != .forcing, isPrompting { state } else {
                try await Task.race(
                    { () async throws(AutomationError) -> InstanceState in
                        switch try await mode.settled(in: stream, until: settlement, expiry: expiry, clock: clock) {
                        case let state?: return state
                        case nil:
                            try await delivery.value()
                            return await self.state
                        }
                    },
                    against: { [instance] () async -> Result<InstanceState, AutomationError>? in
                        let refusal = await instance.deliverQuit(mode, quitting: quitting, closing: closing, by: expiry, requiring: requireTime)
                        delivery.resolve(with: refusal.map(Result.failure) ?? .success(()))
                        return refusal.map(Result.failure)
                    })
            }
        }
        return (try hold.value.mapError { $0.adding([hold.released]) }.get(), hold.released)
    }

    @concurrent private nonisolated func declaredCommands(for mode: QuitMode, by expiry: ContinuousClock.Instant) async throws(AutomationError) -> [ScriptingDictionary.Command] {
        try await AutomationError.catching {
            let installed: Installation? =
                switch mode == .forcing ? nil : instance.bundleURL {
                case let url?: try await Installation.read(at: url)
                case nil: nil
                }
            switch installed {
            case let app? where try app.isScriptable:
                do throws(ApplicationError) { return try await policy.dictionaries.dictionary(of: instance, in: app, by: expiry).commands } catch
                    where mode == .asking && (error.is(\.notPermitted) || error.is(\.undeclared))
                { return [] }
            case .some, nil: return []
            }
        }
    }

    private func quitOptions(
        _ options: (quitting: OSType, closing: OSType?)?, for mode: QuitMode, among commands: [ScriptingDictionary.Command]
    ) throws(AutomationError) -> (quitting: OSType?, closing: OSType?) {
        let accepts = { (eventClass: AEEventClass, eventID: AEEventID, supplied: Set<AEKeyword>) in
            commands.contains { command in
                command.eventClass == eventClass && command.eventID == eventID && supplied.isSubset(of: command.parameters.map(\.code))
                    && command.parameters.allSatisfy { $0.isOptional || supplied.contains($0.code) }
            }
        }
        return switch options {
        case let options? where accepts(AEEventClass(kCoreEventClass), AEEventID(kAEQuitApplication), [AEKeyword(keyAESaveOptions)]): (options.quitting, nil)
        case let options? where options.closing != nil && accepts(AEEventClass(kAECoreSuite), AEEventID(kAEClose), [AEKeyword(keyAESaveOptions), AEKeyword(keyDirectObject)]): (nil, options.closing)
        case .some where mode != .asking: throw .event(.undeclared)
        case .some, nil: (nil, nil)
        }
    }

    func requireOpen(at revision: Int? = nil, since asked: ContinuousClock.Instant? = nil) throws(AutomationError) {
        try AutomationError.checkCancellation()
        try AutomationError.require(!closed, .system(.noSuchProcess))
        try AutomationError.catching(instance.requireLive)
        try AutomationError.require(revision.map { $0 == sequence } != false && asked.map(hasCurrentElements(since:)) != false, .unanswered)
    }

    func observe(until stop: AsyncStream<Void>, receiving windows: Set<WindowServerNotification>, started: @escaping @Sendable () async -> Void) async {
        await Task.race {
            await self.follow(windows: windows, started: started)
        } against: {
            _ = await stop.first { _ in true }
            return await self.stopUnlessReporting()
        }
        await withTaskCancellationShield { await close() }
    }

    private func follow(windows: Set<WindowServerNotification>, started: @escaping @Sendable () async -> Void) async {
        await withDiscardingTaskGroup { group in
            let clock = SuspendingClock()
            let process = instance.process
            let exit = Deferred<ProcessExit, Errno>()
            group.addImmediateTask { _ = exit.resolve(with: await Result(catching: process.waitForExit)) }
            let lifetime = InstanceState.lifetime(
                exits: [exit].async.compactMap { await $0.outcome() }, terminated: [instance].async.map { await $0.wait(for: \.isTerminated, equals: true) },
                reportLookup: { CrashReport.reports(since: process.startDate, limit: 1) { $0.kind == .crash && $0.isWritten(by: process) }.reports.first }, clock: clock,
                reportBackoff: policy.timing.crashReportBackoff)
            let invalidate = await MainActor.run { [instance, channels] () -> @MainActor @Sendable () -> Void in
                let observations = [\NSRunningApplication.isActive, \.isHidden, \.isFinishedLaunching].map { property in
                    instance.application.observe(property) { _, change in
                        switch change.kind {
                        case .setting where !change.isPrior: channels.wake([.update])
                        default: ()
                        }
                    }
                }
                return { observations.forEach { $0.invalidate() } }
            }
            do throws(WindowServerError) { observation.windows = try connection.notifications(for: windows) } catch { send(.failure(AutomationError(error))) }
            defer {
                observation.windows.take()?.cancel()
                await invalidate()
                group.cancelAll()
            }
            refresh()
            await register()
            channels.wake([.update])
            let readers: [@Sendable () async -> Void] = [
                { await self.channels.updates.stream.forEach(resting: self.policy.timing.observationRest, clock: clock, until: { await self.demands() }) { _ in _ = await self.update() } },
                { [windowNotifications = observation.windows] in
                    do throws(WindowServerError) { try await windowNotifications?.forEach { notice in await self.note(notice) } } catch { await self.send(.failure(AutomationError(error))) }
                }, { await self.channels.windowUpdates.stream.forEach { _ in await self.refresh() } }, started
            ]
            (closed || Task.isCancelled || exit.isResolved ? [] : readers).forEach { read in group.addTask { await read() } }
            await lifetime.prefix(while: { _ in !Task.isCancelled }).forEach { next in
                stopObserving()
                group.cancelAll()
                report(next.failed)
                publish(next)
            }
        }
    }

    private func demands() -> AsyncStream<Void> { channels.demanded.stream(initial: steps > 0 || quitSent ? [()] : [], bufferingPolicy: .bufferingNewest(1)) }

    private func stopUnlessReporting() -> Result<Void, Never>? { state.exited?.reportPending == true ? nil : .success(stopObserving()) }

    private func stopObserving() {
        closed = true
        sampling?.task.cancel()
        let announcements = channels.finish()
        let held = [observation.subscriptions.take()?.success].compactMap(\.self)
        held.forEach { $0.observer.invalidate() }
        observation.retired += held
        announcements.forEach(emit)
    }

    private func close() async {
        _ = await channels.stepped.stream(initial: [()]).first { @Sendable _ in await self.steps == 0 }
        channels.stepped.finish()
        arrangement = ArrangementState()
        await Subscriptions.retire(exchange(&observation.retired, with: [])).forEach { failure in send(.failure(failure)) }
        await sampling?.task.value
        defer { channels.live.finish() }
        switch state.exited {
        case nil where !instance.process.hasExited: await relinquish()
        default:
            let table = elementReferences.table.url
            do throws(AutomationError) { _ = try AutomationError.catching { try table.remove() } } catch { send(.failure(error)) }
        }
    }

    // --- [OBSERVATION]

    var tracking: ObservationMode { steps > 0 ? .active : observation.mode }

    func watch(_ next: ObservationMode) async {
        observation.mode = closed ? observation.mode : next
        await register()
        switch tracking {
        case .passive: await relinquish()
        case .active: channels.wake([.update])
        }
    }

    func register() async {
        do throws(AutomationError) {
            try await registering.withLock { () async throws(AutomationError) in
                try requireOpen()
                let launched = !observation.registrationReady && instance.isFinishedLaunching
                await readCapabilities(launchAttributes: launched ? restartCapabilities() : [])
                try requireOpen()
                let asked = accessibility.currentInstant()
                let previous = observation.subscriptions?.success
                let held = previous.flatMap { $0.observer.ending == nil ? $0 : nil }
                var session: Subscriptions =
                    switch held {
                    case let held?: held
                    case nil: try await subscribe(startingAt: asked)
                    }
                let displaced = held == nil ? (closed ? session : previous) : nil
                observation.subscriptions = closed ? observation.subscriptions : .success(session)
                await Subscriptions.retire([displaced].compactMap(\.self)).forEach { failure in send(.failure(failure)) }
                try requireOpen()
                let wanted =
                    switch tracking {
                    case .active where observation.receiptSupport == .success(true): sessionNotifications
                    case .active: sessionNotifications.filter { $0 != .eventProcessed }
                    case .passive: sessionNotifications.filter { passiveSessionNotifications.contains($0) || $0 == .uiElementDestroyed }
                    }
                let failures = await session.update(wanted, retryUnsupported: launched, startingAt: held == nil ? asked : nil)
                let isCurrent = !closed && observation.subscriptions?.success?.observer === session.observer
                observation.subscriptions = isCurrent ? .success(session) : observation.subscriptions
                try requireOpen()
                observation.registrationReady = observation.registrationReady || (isCurrent && launched && session.observer.ending == nil)
                (isCurrent ? failures : []).forEach { failure in report(AutomationError(failure)) }
            }
        } catch {
            let failure = closed || Task.isCancelled || error == .system(.noSuchProcess) ? nil : error
            let previous = failure.flatMap { _ in observation.subscriptions?.success }
            observation.subscriptions = failure.map(Result.failure) ?? observation.subscriptions
            report(failure)
            await Subscriptions.retire([previous].compactMap(\.self)).forEach { failure in send(.failure(failure)) }
        }
    }

    private func subscribe(startingAt asked: ContinuousClock.Instant) async throws(AutomationError) -> Subscriptions {
        try await AutomationError.catching {
            try await Subscriptions(accessibility, of: instance.process, on: applicationElement, startingAt: asked, ending: { [channels] in channels.wake([.update]) }) {
                [channels, accessibility] notice in channels.receive(notice, at: accessibility.currentInstant())
            }
        }
    }

    private func restartCapabilities() -> [NSAccessibility.Attribute] {
        accessibility.resetCircuit(for: instance.process)
        observation.receiptSupport = nil
        AccessibilitySwitch.Kind.allCases.forEach { switches[$0]?.launched() }
        return [.preferredLanguage]
    }

    private func readCapabilities(launchAttributes: [NSAccessibility.Attribute]) async {
        let wantsReceipts = tracking == .active && observation.receiptSupport?.success == nil
        let requested = launchAttributes + (wantsReceipts ? [.supportsEventProcessedNotification] : [])
        let asked = accessibility.currentInstant()
        let answer: Result<AXUIElement.Attributes, AccessibilityError>? =
            requested.isEmpty
            ? nil
            : await Result { () async throws(AccessibilityError) in try await applicationRoot.access(startingAt: asked) { raw throws(AccessibilityError) in try raw.attributes(requested).answered() } }
        let accepted = AutomationError.failure { () throws(AutomationError) in try requireOpen(since: asked) } == nil ? answer : nil
        language = accepted?.success?.values.text(.preferredLanguage).map { Locale.Language(identifier: Locale.canonicalLanguageIdentifier(from: $0)) } ?? language
        let support = accepted?.flatMap { read in Result { () throws(AccessibilityError) in try EventReceipt.supported(read[.supportsEventProcessedNotification]?.observation ?? .missing) } }
        observation.receiptSupport = wantsReceipts && tracking == .active ? support ?? observation.receiptSupport : observation.receiptSupport
        report(accepted?.failure.flatMap { failure in failure.isAbsent ? nil : AutomationError(failure) })
    }

    private func note(_ event: WindowServerEvent) async {
        switch event {
        case _ where closed || instance.process.hasExited: return
        case .application(let pid, _) where pid != instance.process.pid: return
        case .window(let id, let change) where change == .created || change == .shown:
            switch (try? connection.window(id: id, reading: []))?.ownerPID {
            case instance.process.pid: windowChanged(id, change)
            case nil: channels.wake([.windows])
            case .some: ()
            }
        case .application(_, isResponsive: true):
            accessibility.resetCircuit(for: instance.process)
            channels.wake([.update])
            _ = await update(reconciling: false)
        case .application:
            channels.wake([.update])
            _ = await update(reconciling: false)
        case .window(let number, let change): windowChanged(number, change)
        default: channels.wake([.windows])
        }
    }

    private func windowChanged(_ number: CGWindowID, _ change: WindowServerEvent.Change) {
        channels.wake(reconciliation.windowChanged(change, isContained: open.values.contains { container in container.window == number }))
    }

    // --- [WINDOWS]

    func refresh(showing numbers: Set<CGWindowID>) {
        let rows = reconciliation.rows
        switch state.running {
        case let running? where running.windows == windows(rows, blocking: running.status.unresponsive != nil) && numbers.isSubset(of: rows.map(\.number)): ()
        case .some, nil: refresh()
        }
    }

    func refresh() {
        do throws(AutomationError) {
            try requireOpen()
            let process = instance.process.pid
            let desktop = try InstanceState.Window.listed(in: connection, reading: [])
            let listed = try InstanceState.Window.listed(among: desktop, responsibleFor: process, in: connection)
            let ordered = exchange(&reconciliation.reordered, with: false)
            let blocking = state.running?.status.unresponsive != nil
            let before = windows(reconciliation.rows, blocking: blocking).keyed(by: \.number)
            reconciliation.rows = listed
            let shown = windows(listed, blocking: blocking)
            let after = shown.keyed(by: \.number)
            let numbers = Set(after.keys)
            do throws(WindowServerError) { try observation.windows?.watch(numbers) } catch { send(.failure(AutomationError(error))) }
            let created = numbers.subtracting(before.keys)
            let destroyed = Set(before.keys).subtracting(numbers)
            let turned: [InstanceState.Window] = shown.filter { row in before[row.number].map { held in held.onScreen != row.onScreen && (row.spaces.isEmpty || held.hidden != row.hidden) } == true }
            let hidden = Set(turned.filter { row in !row.onScreen }.map(\.number))
            let appeared = created.union(turned.filter(\.onScreen).map(\.number))
            reconciliation.notifiedWindows.removeAll { number, _ in after[number] == nil }
            let hasUnread = appeared.contains { number in after[number]?.container == nil }
            reconciliation.windowsChanged = reconciliation.windowsChanged || hasUnread
            channels.wake(hasUnread ? [.interruption, .update] : [])
            shown.filter { row in appeared.contains(row.number) && (row.container == nil || !created.contains(row.number)) }.forEach { row in send(.signal(.surfaced(window: row.number))) }
            destroyed.filter { number in before[number]?.container == nil }.sorted().forEach { number in send(.signal(.vanished(window: number))) }
            destroyed.forEach { number in arrangement.remove(number) }
            shut(open.values.filter { container in container.window.map { number in destroyed.contains(number) || (container.kind == .menu && hidden.contains(number)) } ?? false })
            switch state.running {
            case let held?: publish(.running(activity(held.status, usage: held.usage)))
            case nil: ()
            }
            reconciliation.stepWindows.formUnion(steps > 0 ? appeared : [])
            let covering: Set<CGWindowID> =
                switch observation.mode {
                case .active where ordered || !appeared.isEmpty:
                    try AutomationError.catching { try ProcessSerial.frontProcess() }.map { front in
                        let stack = desktop.filter { row in row.onScreen && !row.desktop && row.layer == CGWindowLevelForKey(.normalWindow) }
                        return Set((stack.firstIndex { row in row.owner == front }.map { ahead in stack[..<ahead] } ?? []).filter { row in row.owner == process }.map(\.number))
                    } ?? []
                case .active, .passive: reconciliation.lowered
                }
            let isCovering = !covering.isSubset(of: reconciliation.lowered) && covering.isDisjoint(with: reconciliation.stepWindows)
            reconciliation.lowered = isCovering ? covering : reconciliation.lowered.intersection(covering)
            _ = isCovering && instance.isAlive && instance.application.unhide()
        } catch { report(closed || Task.isCancelled ? nil : error) }
    }

    func windows(_ rows: [InstanceState.Window], blocking: Bool) -> [InstanceState.Window] {
        let placed = Dictionary(grouping: open.values, by: \.window)
        return rows.map { row in row.described(by: placed[row.number] ?? [], blocked: blocking || quitSent) }
    }

    // --- [STATUS]

    private var reportedInputStall: Bool { state.running?.status.unresponsive?.source == .windowServer }

    @discardableResult func recordAccessibilityReply(_ answered: Bool?, asked: ContinuousClock.Instant, until end: ContinuousClock.Instant? = nil) -> Bool {
        let checked = accessibility.currentInstant()
        let isOpen = AutomationError.failure { () throws(AutomationError) in try requireOpen(since: asked) } == nil && end.map { checked < $0 } != false
        let stalled = reconciliation.accessibilityStalled(after: policy.timing.messaging)
        let isAccepted = isOpen && answered.map { reconciliation.recordAccessibilityReply($0, asked: asked, checked: checked) } == true
        let isReady = readyForInteraction || (isAccepted && answered == true)
        let changed = isReady != readyForInteraction || stalled != reconciliation.accessibilityStalled(after: policy.timing.messaging)
        readyForInteraction = isReady
        channels.wake(isAccepted && (changed || (answered == true && reportedInputStall)) ? [.update] : [])
        return isAccepted
    }

    func update(reconciling requested: Bool = true) async -> InstanceState {
        do throws(AutomationError) {
            return if requested {
                try await updating.withLock { () async throws(AutomationError) in
                    try requireOpen()
                    reconciling += 1
                    channels.wake([.interruption])
                    defer {
                        reconciling -= 1
                        channels.absorbing.yield(absorbed)
                    }
                    collectNotifications()
                    return await updateActivity(reconciling: true)
                }
            } else { await updateActivity(reconciling: false) }
        } catch { return state }
    }

    private func updateActivity(reconciling: Bool) async -> InstanceState {
        let read = await Result { () async throws(AutomationError) -> InstanceState.Activity in
            try requireOpen()
            let front = try AutomationError.catching { try ProcessSerial.frontProcess() }
            let now = (active: front.map { $0 == instance.process.pid } ?? instance.isActive, hidden: instance.isHidden)
            let prior = exchange(&activation, with: now)
            [now.active].filter { $0 != prior.active }.forEach { send(.signal(.frontmost(active: $0))) }
            emit(now.hidden == prior.hidden ? nil : .hidden(hidden: now.hidden))
            let thread = Result { () throws(Errno) in try MainThread(of: instance.process).state }
            let pending = try pendingInputAge()
            let paused = thread.success.map { [.stopped, .traced].contains($0) } == true
            return try await paused || pending != nil ? activity(pending: pending, thread: thread) : reconciledActivity(reconciling: reconciling, thread: thread)
        }
        switch read {
        case _ where closed || Task.isCancelled: ()
        case .success(let activity): publish(.running(activity))
        case .failure(.system(.noSuchProcess)), .failure(.cancelled): ()
        case .failure(let failure): publish(.failed(failure: failure))
        }
        return state
    }

    private func reconciledActivity(reconciling: Bool, thread: Result<MainThread.Status, Errno>) async throws(AutomationError) -> InstanceState.Activity {
        await register()
        try requireOpen()
        let pending = reconciliation.deferredNotifications
        let isIdle = instance.activationPolicy == .prohibited && pending.isEmpty
        reconciliation.windowsChanged = reconciliation.windowsChanged && !(reconciling && isIdle)
        do throws(AutomationError) { reconciliation.deferredNotifications = reconciling && !isIdle ? try await reconcile(pending) : pending } catch where error.isUnanswered { try requireOpen() }
        channels.wake(reconciling && !reconciliation.deferredNotifications.isEmpty ? [.update] : [])
        await demandAssistance()
        try requireOpen()
        return try activity(pending: pendingInputAge(), thread: thread)
    }

    private func demandAssistance() async { report(await enable(.manualAccessibility).flatMap { failure in failure.isUnanswered || failure == .system(.noSuchProcess) ? nil : failure }) }

    private func publish(_ next: InstanceState) {
        let previous = exchange(&state, with: next)
        let change: InstanceEvent.Change? =
            switch next {
            case .running(let read) where previous.running?.status != read.status: .status(status: read.status)
            case .exited(let ended) where previous.exited != ended: .exited(termination: ended)
            case .running, .exited, .failed: nil
            }
        emit(change)
        send(.state(next))
        let stalls = observation.mode == .active && sampling == nil && previous.running?.status.unresponsive == nil && next.running?.status.unresponsive != nil
        sampling = stalls ? (accessibility.currentInstant(), Task { await sampleStall() }) : sampling
    }

    private func sampleStall() async {
        let sample = await Result { () async throws(ProcessError) -> URL in try await instance.process.sample(for: policy.timing.messaging) }
        sampling = nil
        channels.wake([.update])
        let isStalled = !closed && state.running?.status.unresponsive != nil
        emit(isStalled ? sample.success.map(InstanceEvent.Change.sampled(report:)) : nil)
        report(isStalled ? sample.failure.map(AutomationError.process) : nil)
    }

    private func pendingInputAge() throws(AutomationError) -> Duration? { try AutomationError.catching { try (serial ?? ProcessSerial.of(instance.process.pid))?.pendingEventAge() } }

    private func activity(pending: Duration?, thread: Result<MainThread.Status, Errno>) -> InstanceState.Activity {
        let now = accessibility.currentInstant()
        let asked = [reconciliation.accessibility?.silence?.since, sampling?.began].compactMap(\.self).min().map { began in began.duration(to: now) }
        let pendingInput = pending.map { age in reportedInputStall || (asked.map { elapsed in elapsed < age } ?? true) } ?? false
        let source: InstanceState.Activity.Status.StallSource? =
            switch (pendingInput, reconciliation.accessibilityStalled(after: policy.timing.messaging)) {
            case (true, _): .windowServer
            case (false, true): .accessibility
            case (false, false): nil
            }
        readyForInteraction = readyForInteraction || instance.isFinishedLaunching || reconciliation.rows.contains(where: \.presented) || open.values.contains(where: \.prompting)
        let status = source.map { InstanceState.Activity.Status(stall: $0, thread: thread) } ?? .init(ready: readyForInteraction)
        let usage = source.map { _ in
            (state.running?.usage?.success?.start.map(Result.success) ?? Result { () throws(Errno) in try ResourceUsage(of: instance.process) }).flatMap { start in
                Result { () throws(Errno) in try ResourceUsage.Interval(since: start) }
            }
        }
        return activity(status, usage: usage)
    }

    private func activity(_ status: InstanceState.Activity.Status, usage: Result<ResourceUsage.Interval, Errno>?) -> InstanceState.Activity {
        InstanceState.Activity(status: status, active: activation.active, windows: windows(reconciliation.rows, blocking: status.unresponsive != nil), usage: usage, statusItems: nil)
    }
}

extension RunningApplication {
    fileprivate func deliverQuit(
        _ mode: ApplicationSession.QuitMode, quitting: OSType?, closing: OSType?, by expiry: ContinuousClock.Instant, requiring requireTime: @escaping @Sendable () throws(AutomationError) -> Void
    ) async -> AutomationError? {
        let deliver = { (eventClass: AEEventClass, eventID: AEEventID, parameters: sending [(AEKeyword, NSAppleEventDescriptor)]) async -> Result<Void, AutomationError> in
            do throws(AutomationError) { try requireTime() } catch { return .failure(error) }
            do throws(ApplicationError) {
                try await NSAppleEventDescriptor.send(
                    making: { pid in .event(class: eventClass, id: eventID, target: NSAppleEventDescriptor(processIdentifier: pid), parameters: parameters) }, to: self, by: expiry, reading: { _ in })
                return .success(())
            } catch { return .failure(AutomationError(error)) }
        }
        let saving = { (option: OSType) in (AEKeyword(keyAESaveOptions), NSAppleEventDescriptor(enumCode: option)) }
        let closed: Result<Void, AutomationError> =
            switch (closing, AppleEventValue.Ordinal.every.specifier(DescType(cDocument))) {
            case (let option?, let every?): await deliver(AEEventClass(kAECoreSuite), AEEventID(kAEClose), [(AEKeyword(keyDirectObject), every), saving(option)])
            case (.some, nil): .failure(.event(.encodingFailed))
            case (nil, _): .success(())
            }
        let asked: Result<Void, AutomationError>? =
            switch (mode, closed) {
            case (.forcing, _): nil
            case (_, .failure(let error)) where error[case: \.event]?[case: \.replied]?.0.code != OSStatus(errAENoSuchObject): .failure(error)
            case (_, .success), (_, .failure): await deliver(AEEventClass(kCoreEventClass), AEEventID(kAEQuitApplication), quitting.map { [saving($0)] } ?? [])
            }
        let refusal: AutomationError? =
            switch asked {
            case nil:
                AutomationError.failure { () throws(AutomationError) in
                    try requireTime()
                    try AutomationError.catching { try process.signal(SIGKILL) }
                }
            case .success?: nil
            case .failure(let error)? where mode == .asking && error.permitsTermination:
                await MainActor.run {
                    AutomationError.failure { () throws(AutomationError) in
                        try requireTime()
                        try AutomationError.require(isAlive && application.terminate(), error)
                    }
                }
            case .failure(let error)?: error
            }
        return process.hasExited ? nil : refusal
    }
}

extension AutomationError {
    fileprivate var permitsTermination: Bool {
        switch self {
        case .event(.notPermitted): true
        case .event(.undelivered(let status)): status == AppleEventStatus(OSStatus(procNotFound))
        default: false
        }
    }
}

extension ApplicationSession: AccessibilityAssistance {
    var assistanceClock: ContinuousClock { ContinuousClock() }
    var webContentDelay: Duration { policy.timing.webContentDelay }
    var launched: Bool { instance.isFinishedLaunching }

    func webAreaReadings(_ ids: [ElementID]) async -> [Result<AXUIElement.Attributes, AccessibilityError>] {
        let asked = accessibility.currentInstant()
        let bindings = ids.map { id in elementReferences.bindings[id] }
        let readings = await bindings.concurrentMap(maxConcurrent: accessibility.policy.maxConcurrentRequests) { binding async -> Result<AXUIElement.Attributes, AccessibilityError> in
            await Result { () async throws(AccessibilityError) in
                try await binding.required(or: .notOpen).access(startingAt: asked) { raw throws(AccessibilityError) in try raw.attributes([.chromeAXNodeId, .languageAttribute]).answered() }
            }
        }
        return zip(zip(ids, bindings), readings).map { held, reading in elementReferences.bindings[held.0] == held.1 ? reading : .failure(.notOpen) }
    }

    func readAssistance(_ kinds: [AccessibilitySwitch.Kind]) async throws(AutomationError) -> [Result<Bool, AccessibilityError>] {
        try requireOpen()
        return try await AutomationError.catching { try await applicationRoot.observations(of: kinds.map { $0.key.name }) }.map { reading in
            reading.observation.flatMap { value in Result { () throws(AccessibilityError) in try value.flag.required() } }
        }
    }

    func readAssistance(_ kind: AccessibilitySwitch.Kind, ignoringCircuit: Bool) async throws(AccessibilityError) -> Bool {
        try await ignoringCircuit
            ? applicationRoot.access(ignoringCircuit: true) { raw throws(AccessibilityError) in try raw.observation(of: kind.key.name).requiredValue().flag.required() }
            : applicationRoot.attribute(kind.key)()
    }

    func setAssistance(_ kind: AccessibilitySwitch.Kind, enabled: Bool, ignoringCircuit: Bool) async throws(AccessibilityError) {
        try await applicationRoot.access(priority: .high, ignoringCircuit: ignoringCircuit, call: .action) { raw throws(AccessibilityError) in try raw.set(kind.key.name, to: .bool(value: enabled)) }
    }
}
