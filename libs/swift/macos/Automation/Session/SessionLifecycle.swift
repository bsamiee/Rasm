internal import AccessibilityControl
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreServices.AE
internal import Encoding
internal import Files
internal import Foundation
internal import IdentifiedCollections
internal import MacOSSPI
internal import OrderedCollections
internal import Processes
internal import Subprocess
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension ApplicationSession {
    public enum QuitMode: String, Decodable, Sendable {
        case asking
        case saving
        case discarding
        case forcing

        private var saveOption: OSType? {
            switch self {
            case .asking: OSType(kAEAsk)
            case .saving: OSType(kAEYes)
            case .discarding: OSType(kAENo)
            case .forcing: nil
            }
        }

        fileprivate func options(among commands: [ScriptingDictionary.Command]) throws(AutomationError) -> (quitting: OSType?, closing: OSType?) {
            func accepts(_ eventClass: AEEventClass, _ eventID: AEEventID, _ supplied: Set<AEKeyword>) -> Bool {
                commands.contains { command in command.eventClass == eventClass && command.eventID == eventID && command.accepts(supplied) }
            }
            return switch saveOption {
            case nil: (nil, nil)
            case let option? where accepts(AEEventClass(kCoreEventClass), AEEventID(kAEQuitApplication), [AEKeyword(keyAESaveOptions)]): (option, nil)
            case .some where self == .asking: (nil, nil)
            case let option? where accepts(AEEventClass(kAECoreSuite), AEEventID(kAEClose), [AEKeyword(keyAESaveOptions), AEKeyword(keyDirectObject)]): (nil, option)
            case .some: throw .event(.undeclared)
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
    func forEach(idlingFor ratio: Double, clock: some Clock<Duration>, until demands: () async -> AsyncStream<Void>, perform operation: (Element) async -> Void) async {
        await forEach { element in
            let started = clock.now
            await operation(element)
            let idle = started.duration(to: clock.now) * ratio
            let demand = await demands()
            _ = await Task.withDeadline(in: idle, clock: clock) { await demand.first { _ in true } }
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
        let (quitting, closing) = try await mode.options(among: declaredCommands(for: mode, by: expiry))
        let hold = try await foregroundPermit.holding(excluding: instance.matches, requiring: requireTime) { () async throws(AutomationError) -> InstanceState in
            try requireOpen()
            try requireTime()
            let stream = messages()
            let delivery = Deferred<Void, AutomationError>()
            quitSent = true
            channels.demanded.yield(())
            defer { quitSent = false }
            return try await mode != .forcing && isPrompting
                ? state
                : Task.race(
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
        return (try hold.value.mapError { $0.adding([hold.released]) }.get(), hold.released)
    }

    @concurrent private nonisolated func declaredCommands(for mode: QuitMode, by expiry: ContinuousClock.Instant) async throws(AutomationError) -> [ScriptingDictionary.Command] {
        switch (mode, instance.bundleURL) {
        case (.forcing, _), (_, nil): return []
        case (.asking, let url?), (.saving, let url?), (.discarding, let url?):
            do throws(ApplicationError) {
                let app = try await Installation.read(at: url)
                let isScriptable = try app.isScriptable
                do throws(ApplicationError) { return try await isScriptable ? policy.dictionaries.dictionary(of: instance, in: app, by: expiry).commands : [] } catch
                    where mode == .asking && (error.is(\.notPermitted) || error.is(\.undeclared))
                { return [] }
            } catch { throw AutomationError(error) }
        }
    }

    func requireOpen(at revision: Int? = nil, since asked: ContinuousClock.Instant? = nil) throws(AutomationError) {
        try AutomationError.checkCancellation()
        try AutomationError.require(!closed, .system(.noSuchProcess))
        try AutomationError.catching(instance.requireLive)
        try AutomationError.require(revision.map { $0 == sequence } != false && asked.map(hasCurrentElements(since:)) != false, .unanswered)
    }

    func observe(until stop: AsyncStream<Void>, receiving windows: Set<WindowServerNotification>, ready: Deferred<Void, AutomationError>) async {
        await Task.race {
            await self.follow(windows: windows, ready: ready)
        } against: {
            _ = await stop.first { _ in true }
            return await self.state.exited?.reportPending == true || self.instance.process.hasExited ? nil : .success(())
        }
        await withTaskCancellationShield { await close() }
    }

    private func follow(windows: Set<WindowServerNotification>, ready: Deferred<Void, AutomationError>) async {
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
                let observations = [\NSRunningApplication.isActive, \.isHidden, \.isFinishedLaunching].map { property in instance.application.observe(property) { _, _ in channels.wake([.update]) } }
                return { observations.forEach { $0.invalidate() } }
            }
            do throws(WindowServerError) { observation.windows = try connection.notifications(for: windows) } catch { send(.failure(AutomationError(error))) }
            defer {
                observation.windows.take()?.cancel()
                await invalidate()
            }
            refresh()
            group.addTask { [self] in
                await register()
                ready.resolve(with: Task.isCancelled || exit.isResolved ? .failure(.system(.noSuchProcess)) : .success(()))
                channels.wake([.update])
                await channels.updates.stream.forEach(idlingFor: policy.timing.observationIdleRatio, clock: clock, until: { await self.demands() }) { _ in _ = await self.update() }
            }
            group.addTask { [windowNotifications = observation.windows] in
                do throws(WindowServerError) { try await windowNotifications?.forEach { event in await self.receive(event) } } catch { await self.send(.failure(AutomationError(error))) }
            }
            group.addTask { await self.channels.windowUpdates.stream.forEach { _ in await self.refresh() } }
            var events = lifetime.makeAsyncIterator()
            let ending = await events.next(isolation: self)
            closed = true
            group.cancelAll()
            sampling?.task.cancel()
            observation.subscriptions?.success?.observer.invalidate()
            channels.finish().forEach { announcement in emit(announcement) }
            let terminal = Task.isCancelled ? nil : ending
            report(terminal?.failed)
            publish(terminal)
            while state.exited?.reportPending == true, let completed = await events.next(isolation: self), !Task.isCancelled { publish(completed) }
        }
    }

    private func demands() -> AsyncStream<Void> { channels.demanded.stream(initial: steps > 0 || quitSent ? [()] : [], bufferingPolicy: .bufferingNewest(1)) }

    private func close() async {
        _ = await channels.stepped.stream(initial: [()]).first { @Sendable _ in await self.steps == 0 }
        channels.stepped.finish()
        layouts = [:]
        await observation.subscriptions.take()?.success?.retirement().forEach { failure in send(.failure(failure)) }
        await sampling?.task.value
        defer { channels.live.finish() }
        switch (state.exited, instance.process.hasExited) {
        case (nil, false): await relinquish()
        case (.some, _), (nil, true): report(AutomationError.failure { () throws(AutomationError) in _ = try AutomationError.catching { try elementReferences.table.url.remove() } })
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
                try await readCapabilities(launched: launched)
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
                displaced?.observer.invalidate()
                await displaced?.retirement().forEach { failure in send(.failure(failure)) }
                try requireOpen()
                let unsupported: Set<NSAccessibility.Notification> = observation.supportsEventProcessedNotification == .success(true) ? [] : [.eventProcessed]
                let failures = await session.update(tracking.notifications.observed.subtracting(unsupported), retryUnsupported: launched, startingAt: held == nil ? asked : nil)
                let isCurrent = !closed && observation.subscriptions?.success?.observer === session.observer
                observation.subscriptions = isCurrent ? .success(session) : observation.subscriptions
                try requireOpen()
                observation.registrationReady = observation.registrationReady || (isCurrent && launched && session.observer.ending == nil)
                (isCurrent ? failures : []).forEach { failure in report(AutomationError(failure)) }
            }
        } catch where closed || Task.isCancelled || error == .system(.noSuchProcess) { return } catch {
            let previous = exchange(&observation.subscriptions, with: .failure(error))?.success
            previous?.observer.invalidate()
            report(error)
            await previous?.retirement().forEach { failure in send(.failure(failure)) }
        }
    }

    private func subscribe(startingAt asked: ContinuousClock.Instant) async throws(AutomationError) -> Subscriptions {
        try await AutomationError.catching {
            try await Subscriptions(accessibility, of: instance.process, on: applicationElement, startingAt: asked, ending: { [channels] in channels.wake([.update]) }) {
                [channels, accessibility] notification in channels.receive(notification, at: accessibility.currentInstant())
            }
        }
    }

    private func readCapabilities(launched: Bool) async throws(AutomationError) {
        let requested: [NSAccessibility.Attribute]
        switch (launched, tracking) {
        case (true, let tracking):
            accessibility.resetCircuit(for: instance.process)
            observation.supportsEventProcessedNotification = nil
            AccessibilitySwitch.Kind.allCases.forEach { switches[$0]?.launched() }
            requested = [.preferredLanguage] + (tracking == .active ? [.supportsEventProcessedNotification] : [])
        case (false, .active) where observation.supportsEventProcessedNotification?.success == nil: requested = [.supportsEventProcessedNotification]
        case (false, .active), (false, .passive): requested = []
        }
        let asked = accessibility.currentInstant()
        let answer =
            requested.isEmpty
            ? nil
            : await Result { () async throws(AccessibilityError) in try await applicationRoot.access(startingAt: asked) { raw throws(AccessibilityError) in try raw.attributes(requested).answered() } }
        do throws(AutomationError) { try requireOpen(since: asked) } catch .unanswered { return }
        language = answer?.success?.values.text(.preferredLanguage).map { Locale.Language(identifier: Locale.canonicalLanguageIdentifier(from: $0)) } ?? language
        let supported = answer?.flatMap { read in Result { () throws(AccessibilityError) in try read.value(.supportsEventProcessedNotification)?.flag.required() == true } }
        observation.supportsEventProcessedNotification = requested.contains(.supportsEventProcessedNotification) ? supported : observation.supportsEventProcessedNotification
        report(answer?.failure.flatMap { failure in failure.isAbsent ? nil : AutomationError(failure) })
    }

    private func receive(_ event: WindowServerEvent) async {
        let process = instance.process
        let wakes: [Channels.Wake]
        switch event {
        case .application(process.pid, isResponsive: true):
            accessibility.resetCircuit(for: process)
            wakes = await wakesAfterStatusUpdate()
        case .application(process.pid, isResponsive: false): wakes = await wakesAfterStatusUpdate()
        case .application: wakes = []
        case .window(let number, let change) where change == .created || change == .shown:
            let owner = Result { () throws(WindowServerError) in try connection.window(id: number, reading: [])?.ownerPID }
            report(owner.failure.map(AutomationError.init))
            wakes =
                switch owner.success.flatMap(\.self) {
                case process.pid?: windowChanged(number, change)
                case nil: [.windows]
                case .some: []
                }
        case .window(let number, let change): wakes = windowChanged(number, change)
        case .frontmostApplicationChanged, .activeSpaceChanged, .missionControlChanged, .secureInputChanged: wakes = [.windows]
        }
        channels.wake(wakes)
    }

    private func wakesAfterStatusUpdate() async -> [Channels.Wake] {
        _ = await updateActivity(reconciling: false)
        return [.update]
    }

    private func windowChanged(_ number: CGWindowID, _ change: WindowServerEvent.Change) -> [Channels.Wake] {
        reconciliation.windowChanged(change, isContained: open.values.contains { container in container.window == number })
    }

    // --- [WINDOWS]

    @discardableResult func refreshedWindows(showing numbers: Set<CGWindowID>) -> IdentifiedArrayOf<InstanceState.Window> {
        let rows = reconciliation.rows
        let isCurrent = state.running.map { running in running.windows == windows(rows, blocking: running.status.unresponsive != nil) && numbers.isSubset(of: rows.ids) } == true
        return isCurrent ? rows : refresh()
    }

    @discardableResult func refresh() -> IdentifiedArrayOf<InstanceState.Window> {
        do throws(AutomationError) {
            try requireOpen()
            let process = instance.process.pid
            let desktop = try InstanceState.Window.listed(in: connection, reading: [])
            let listed = try InstanceState.Window.listed(among: desktop, responsibleFor: process, in: connection)
            let ordered = exchange(&reconciliation.reordered, with: false)
            let blocking = state.running?.status.unresponsive != nil
            let before = IdentifiedArray(uniqueElements: windows(reconciliation.rows, blocking: blocking))
            reconciliation.rows = IdentifiedArray(listed) { first, _ in first }
            let after = IdentifiedArray(uniqueElements: windows(reconciliation.rows, blocking: blocking))
            let numbers = Set(after.ids)
            report(AutomationError.failure { () throws(AutomationError) in try AutomationError.catching { try observation.windows?.watch(numbers) } })
            let created = numbers.subtracting(before.ids)
            let destroyed = Set(before.ids).subtracting(numbers)
            let turned = after.filter { row in before[id: row.id].map { held in held.onScreen != row.onScreen && (row.spaces.isEmpty || held.hidden != row.hidden) } == true }
            let hidden = Set(turned.filter { row in !row.onScreen }.ids)
            let appeared = created.union(turned.filter(\.onScreen).ids)
            reconciliation.notifiedWindows.removeAll { number, _ in after[id: number] == nil }
            let hasUnread = appeared.contains { number in after[id: number]?.container == nil }
            reconciliation.windowsChanged = reconciliation.windowsChanged || hasUnread
            channels.wake(hasUnread ? [.interruption, .update] : [])
            after.filter { row in appeared.contains(row.id) && (row.container == nil || !created.contains(row.id)) }.forEach { row in send(.signal(.surfaced(window: row.id))) }
            destroyed.filter { number in before[id: number]?.container == nil }.sorted().forEach { number in send(.signal(.vanished(window: number))) }
            layouts = layouts.filter { number, _ in !destroyed.contains(number) }
            shut(open.values.filter { container in container.window.map { number in destroyed.contains(number) || (container.kind == .menu && hidden.contains(number)) } ?? false })
            publish(state.running.map { held in .running(activity(held.status, usage: held.usage)) })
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
        return reconciliation.rows
    }

    func windows(_ rows: some Sequence<InstanceState.Window>, blocking: Bool) -> [InstanceState.Window] {
        let placed = Dictionary(grouping: open.values, by: \.window)
        return rows.map { row in row.described(by: placed[row.number] ?? [], blocked: blocking || quitSent) }
    }

    // --- [STATUS]

    private var reportedInputStall: Bool { state.running?.status.unresponsive?.source == .windowServer }

    @discardableResult func recordAccessibilityReply(_ answered: Bool?, asked: ContinuousClock.Instant, until end: ContinuousClock.Instant? = nil) -> Bool {
        let checked = accessibility.currentInstant()
        let isOpen = AutomationError.failure { () throws(AutomationError) in try requireOpen(since: asked) } == nil && end.map { checked < $0 } != false
        let stalled = reconciliation.accessibilityStalled(after: policy.requests.messagingTimeout)
        let isAccepted = isOpen && answered.map { reconciliation.recordAccessibilityReply($0, asked: asked, checked: checked) } == true
        let isReady = readyForInteraction || (isAccepted && answered == true)
        let changed = isReady != readyForInteraction || stalled != reconciliation.accessibilityStalled(after: policy.requests.messagingTimeout)
        readyForInteraction = isReady
        channels.wake(isAccepted && (changed || (answered == true && reportedInputStall)) ? [.update] : [])
        return isAccepted
    }

    func update(reconciling requested: Bool = true) async -> InstanceState {
        do throws(AutomationError) { return try await requested ? reconcileActivity() : updateActivity(reconciling: false) } catch { return state }
    }

    private func reconcileActivity() async throws(AutomationError) -> InstanceState {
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
    }

    private func updateActivity(reconciling: Bool) async -> InstanceState {
        let read = await Result { () async throws(AutomationError) -> InstanceState.Activity in
            try requireOpen()
            let front = try AutomationError.catching { try ProcessSerial.frontProcess() }
            let now = (active: front.map { $0 == instance.process.pid } ?? instance.isActive, hidden: instance.isHidden)
            let prior = exchange(&activation, with: now)
            send(now.active == prior.active ? nil : .signal(.frontmost(active: now.active)))
            emit(now.hidden == prior.hidden ? nil : .hidden(hidden: now.hidden))
            let thread = Result { () throws(Errno) in try MainThread(of: instance.process).state }
            let pending = try pendingInputAge()
            let paused = thread.success.map { [.stopped, .traced].contains($0) } == true
            return try await paused || pending != nil ? activity(pending: pending, thread: thread) : reconciledActivity(reconciling: reconciling, thread: thread)
        }
        let next: InstanceState? =
            switch read {
            case _ where closed || Task.isCancelled: nil
            case .success(let activity): .running(activity)
            case .failure(.system(.noSuchProcess)), .failure(.cancelled): nil
            case .failure(let failure): .failed(failure: failure)
            }
        publish(next)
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

    private func publish(_ next: InstanceState?) {
        let previous = state
        state = next ?? previous
        let change: InstanceEvent.Change? =
            switch next {
            case .running(let read)? where previous.running?.status != read.status: .status(status: read.status)
            case .exited(let ended)? where previous.exited != ended: .exited(termination: ended)
            case .running?, .exited?, .failed?, nil: nil
            }
        emit(change)
        send(next.map(Message.state))
        let stalls = observation.mode == .active && sampling == nil && previous.running?.status.unresponsive == nil && next?.running?.status.unresponsive != nil
        sampling = stalls ? (accessibility.currentInstant(), Task { await sampleStall() }) : sampling
    }

    private func sampleStall() async {
        let sample = await Result { () async throws(ProcessError) -> URL in try await instance.process.sample(for: policy.requests.messagingTimeout) }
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
        let pendingInput = pending.map { age in reportedInputStall || asked.map { elapsed in elapsed < age } != false } == true
        let source: InstanceState.Activity.Status.StallSource? =
            switch (pendingInput, reconciliation.accessibilityStalled(after: policy.requests.messagingTimeout)) {
            case (true, _): .windowServer
            case (false, true): .accessibility
            case (false, false): nil
            }
        readyForInteraction = readyForInteraction || instance.isFinishedLaunching || reconciliation.rows.contains(where: \.presented) || open.values.contains(where: \.prompting)
        let stall = source.map { source in
            let start = state.running?.usage?.success?.start.map(Result.success) ?? Result { () throws(Errno) in try ResourceUsage(of: instance.process) }
            let usage = start.flatMap { start in Result { () throws(Errno) in try ResourceUsage.Interval(since: start) } }
            return (status: InstanceState.Activity.Status(stall: source, thread: thread), usage: usage)
        }
        return activity(stall?.status ?? .init(ready: readyForInteraction), usage: stall?.usage)
    }

    private func activity(_ status: InstanceState.Activity.Status, usage: Result<ResourceUsage.Interval, Errno>?) -> InstanceState.Activity {
        InstanceState.Activity(status: status, active: activation.active, windows: windows(reconciliation.rows, blocking: status.unresponsive != nil), usage: usage, statusItems: nil)
    }
}

private enum QuitEvent: Sendable {
    case closeDocuments(saving: OSType)
    case quit(saving: OSType?)

    func descriptor(for pid: pid_t) throws(ApplicationError) -> NSAppleEventDescriptor {
        let target = NSAppleEventDescriptor(processIdentifier: pid)
        func saving(_ option: OSType?) -> [(AEKeyword, NSAppleEventDescriptor)] { option.map { [(AEKeyword(keyAESaveOptions), NSAppleEventDescriptor(enumCode: $0))] } ?? [] }
        switch self {
        case .closeDocuments(let option):
            let every = try ApplicationError.require(AppleEventValue.Ordinal.every.specifier(DescType(cDocument)), or: .encodingFailed)
            return .event(class: AEEventClass(kAECoreSuite), id: AEEventID(kAEClose), target: target, parameters: [(AEKeyword(keyDirectObject), every)] + saving(option))
        case .quit(let option): return .event(class: AEEventClass(kCoreEventClass), id: AEEventID(kAEQuitApplication), target: target, parameters: saving(option))
        }
    }
}

extension RunningApplication {
    fileprivate func deliverQuit(
        _ mode: ApplicationSession.QuitMode, quitting: OSType?, closing: OSType?, by expiry: ContinuousClock.Instant, requiring requireTime: @escaping @Sendable () throws(AutomationError) -> Void
    ) async -> AutomationError? {
        @Sendable func refusal(of event: QuitEvent) async -> AutomationError? {
            let refusal = await AutomationError.failure { () async throws(AutomationError) in
                try requireTime()
                try await AutomationError.catching { try await NSAppleEventDescriptor.send(making: event.descriptor, to: self, by: expiry, reading: { _ in }) }
            }
            return switch (event, refusal) {
            case (.closeDocuments, .event(.replied(let status, _, _))?) where status.code == OSStatus(errAENoSuchObject): nil
            case (.quit, let refused?) where mode == .asking && refused.permitsTermination:
                await AutomationError.failure { () async throws(AutomationError) in
                    try requireTime()
                    try await AutomationError.catching { try await requestTermination(by: expiry) }
                }.map { _ in refused }
            case (.closeDocuments, _), (.quit, _): refusal
            }
        }
        let refusal: AutomationError? =
            switch mode {
            case .forcing:
                AutomationError.failure { () throws(AutomationError) in
                    try requireTime()
                    try AutomationError.catching { try process.signal(.kill) }
                }
            case .asking, .saving, .discarding: await ([closing.map(QuitEvent.closeDocuments)].compactMap(\.self) + [.quit(saving: quitting)]).async.compactMap(refusal).first { @Sendable _ in true }
            }
        return process.hasExited ? nil : refusal
    }
}

extension AutomationError { fileprivate var permitsTermination: Bool { self[case: \.event]?.is(\.notPermitted) == true || self == .event(.undelivered(AppleEventStatus(OSStatus(procNotFound)))) } }

extension ApplicationSession: AccessibilityAssistance {
    var assistanceClock: ContinuousClock { ContinuousClock() }
    var webContentDelay: Duration { policy.timing.webContentDelay }
    var webContentProbes: [SessionPolicy.WebContentProbe] { policy.webContentProbes }
    var launched: Bool { instance.isFinishedLaunching }

    func webAreaReadings(_ ids: [ElementID]) async -> [Result<AXUIElement.Attributes, AccessibilityError>] {
        let (asked, probed) = (accessibility.currentInstant(), webContentProbes.flatMap { probe in [probe.engine, probe.content] })
        let bindings = ids.map { id in elementReferences.bindings[id] }
        let readings = await bindings.concurrentMap(maxConcurrent: accessibility.policy.maxConcurrentRequests) { binding async -> Result<AXUIElement.Attributes, AccessibilityError> in
            await Result { () async throws(AccessibilityError) in
                try await binding.required(or: .notOpen).access(startingAt: asked) { raw throws(AccessibilityError) in try raw.attributes(probed).answered() }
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
