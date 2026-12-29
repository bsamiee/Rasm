internal import AccessibilityControl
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
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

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

        func settled(in messages: some AsyncSequence<Message, Never> & Sendable, within limit: Duration, clock: some Clock<Duration>) async throws(AutomationError) -> InstanceState? {
            let settled = await Task.withDeadline(in: limit, clock: clock) {
                await messages.reductions((state: InstanceState?.none, prompted: false)) { watch, message in (message.state, watch.prompted || message.event?.change.prompting != nil) }.first {
                    watch in
                    switch (watch.state, self) {
                    case (.exited(let termination), _): !termination.reportPending
                    case (.failed, .forcing): false
                    case (.failed, _): true
                    case (.running(let activity), .asking), (.running(let activity), .saving), (.running(let activity), .discarding): watch.prompted || activity.prompting
                    case (.running, .forcing), (nil, _): false
                    }
                }
            }
            return switch settled??.state {
            case .failed(let failure) where self != .forcing: throw failure
            case let state: state
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {

    // --- [LIFECYCLE]

    func observe(until stop: AsyncStream<Void>, receiving windows: Set<WindowServerNotification>, started: @escaping @Sendable () async -> Void) async {
        await Task.race {
            await self.follow(windows: windows, started: started)
        } against: {
            _ = await stop.first { _ in true }
            await self.stopObserving()
            return .success(())
        }
        await withTaskCancellationShield { await close() }
    }

    private func follow(windows: Set<WindowServerNotification>, started: @escaping @Sendable () async -> Void) async {
        await withDiscardingTaskGroup { group in
            let clock = SuspendingClock()
            let process = instance.process
            let exit = Deferred<ProcessExit, Errno>()
            group.addImmediateTask {
                switch await Result(catching: process.waitForExit) {
                case .failure(let error) where !Task.isCancelled && !process.hasExited: self.send(.failure(.system(error)))
                case let ended: _ = exit.resolve(with: ended)
                }
            }
            let lifetime = InstanceState.lifetime(
                exits: [exit].async.compactMap { await $0.outcome() }, terminated: [instance].async.map { await $0.wait(for: \.isTerminated, equals: true) },
                reportLookup: { CrashReport.reports(since: process.startDate, limit: 1) { $0.kind == .crash && $0.isWritten(by: process) }.reports.first }, clock: clock,
                reportBackoff: policy.crashReportBackoff)
            let observations = [\NSRunningApplication.isActive, \.isHidden, \.isFinishedLaunching].map { property in
                instance.application.observe(property) { [updates] _, _ in updates.continuation.yield() }
            }
            do throws(WindowServerError) { windowNotifications = try connection.notifications(for: windows) } catch { send(.failure(AutomationError(error))) }
            defer {
                windowNotifications.take()?.cancel()
                observations.forEach { $0.invalidate() }
                group.cancelAll()
            }
            refresh()
            await register()
            switch closed || Task.isCancelled || exit.isResolved {
            case false:
                updates.continuation.yield()
                group.addTask { await self.updates.stream.forEach(resting: self.policy.observationRest, clock: clock, until: { await self.demands() }) { _ in _ = await self.update() } }
                group.addTask { [windowNotifications] in
                    do throws(WindowServerError) { try await windowNotifications?.forEach { notice in await self.note(notice) } } catch { await self.send(.failure(AutomationError(error))) }
                }
                group.addTask { await self.windowUpdates.stream.forEach { _ in await self.refresh() } }
                await started()
            case true: ()
            }
            await lifetime.prefix(while: { _ in !Task.isCancelled }).forEach { next in
                stopObserving()
                group.cancelAll()
                publish(next)
            }
        }
    }

    private func demands() -> AsyncStream<Void> { demanded.stream(initial: steps > 0 || quitSent ? [()] : []) }

    private func stopObserving() {
        closed = true
        stopping.finish()
        sampling?.task.cancel()
        updates.continuation.finish()
        windowUpdates.continuation.finish()
        demanded.finish()
        notified.values.forEach { $0.finish() }
        eventReceipts.finish()
        dragNotices.finish()
        absorbing.finish()
        windowAppeared.finish()
        observer.take()?[case: \.success]?.observer.invalidate()
        pendingNotifications.withLock { $0.take() }?.announcements.forEach(emit)
    }

    private func close() async {
        _ = await stepped.stream(initial: [()]).first { @Sendable _ in await self.steps == 0 }
        stepped.finish()
        arrangement = ArrangementState()
        await sampling?.task.value
        defer { live.finish() }
        switch state.exited {
        case nil where !instance.process.hasExited: await relinquish()
        default:
            let table = elementReferences.table.url
            do throws(AutomationError) { try AutomationError.catching { try table.ifPresent { try FileManager.default.removeItem(at: table) } } } catch { send(.failure(error)) }
        }
    }

    public func quit(
        _ mode: QuitMode, within limit: Duration? = nil, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(AutomationError) -> (state: InstanceState, released: AutomationError?) {
        let limit = limit ?? policy.foregroundHoldLimit
        let expiryForSettlement = clock.now.advanced(by: limit)
        let expiry = ContinuousClock.now.advanced(by: limit)
        let remaining = { @Sendable () throws(AutomationError) -> Duration in
            try AutomationError.checkCancellation()
            let left = min(clock.now.duration(to: expiryForSettlement), ContinuousClock.now.duration(to: expiry))
            return switch left {
            case ...Duration.zero: throw .pastReplyDeadline(limit)
            default: left
            }
        }
        try requireOpen()
        _ = try remaining()
        switch mode {
        case .forcing: ()
        case _ where isPrompting: return (state, nil)
        default: ()
        }
        let options = mode.saveOptions
        let commands: [ScriptingDictionary.Command] = try await AutomationError.catching {
            let installed = try (options == nil ? nil : instance.bundleURL).map { try Installation(at: $0) }
            switch installed {
            case let app? where try app.isScriptable:
                do throws(ApplicationError) { return try await policy.dictionaries.dictionary(of: instance, in: app, by: expiry).commands } catch
                    where mode == .asking && (error.is(\.notPermitted) || error.is(\.undeclared))
                { return [] }
            default: return []
            }
        }
        let accepts = { (eventClass: AEEventClass, eventID: AEEventID) in
            let supplied: Set<AEKeyword> = eventID == AEEventID(kAEClose) ? [AEKeyword(keyAESaveOptions), AEKeyword(keyDirectObject)] : [AEKeyword(keyAESaveOptions)]
            return commands.contains { command in
                command.eventClass == eventClass && command.eventID == eventID && supplied.isSubset(of: command.parameters.map(\.code))
                    && command.parameters.allSatisfy { $0.isOptional || supplied.contains($0.code) }
            }
        }
        let (quitting, closing): (OSType?, OSType?) =
            switch options {
            case let options? where accepts(AEEventClass(kCoreEventClass), AEEventID(kAEQuitApplication)): (options.quitting, nil)
            case let options? where options.closing != nil && accepts(AEEventClass(kAECoreSuite), AEEventID(kAEClose)): (nil, options.closing)
            case .some where mode != .asking: throw .event(.undeclared)
            default: (nil, nil)
            }
        let pid = instance.process.pid
        let excluding: @Sendable (NSRunningApplication) -> Bool = { [instance] application in instance.application.isEqual(application) && instance.isAlive }
        let hold = try await foregroundGrant.holding(excluding: excluding) { () async throws(AutomationError) -> InstanceState in
            try requireOpen()
            _ = try remaining()
            let stream = messages()
            let delivery = Deferred<Void, AutomationError>()
            quitSent = true
            demanded.yield(())
            defer { quitSent = false }
            return switch mode != .forcing && isPrompting {
            case true: state
            case false:
                try await Task.race(
                    { () async throws(AutomationError) -> InstanceState in
                        let wait = min(clock.now.duration(to: expiryForSettlement), ContinuousClock.now.duration(to: expiry))
                        switch try await mode.settled(in: stream, within: wait, clock: clock) {
                        case let state?: return state
                        case nil:
                            try await delivery.value()
                            return await self.state
                        }
                    },
                    against: { [instance] () async -> Result<InstanceState, AutomationError>? in
                        let deliver = { (eventClass: AEEventClass, eventID: AEEventID, parameters: sending [(AEKeyword, NSAppleEventDescriptor)]) async -> Result<Void, ApplicationError> in
                            let event = NSAppleEventDescriptor.event(class: eventClass, id: eventID, target: NSAppleEventDescriptor(processIdentifier: pid), parameters: parameters)
                            do throws(ApplicationError) { return .success(try await NSAppleEventDescriptor.send(event, to: instance, by: expiry, reading: { _ in })) } catch { return .failure(error) }
                        }
                        let kill = { (signal: Int32) -> AutomationError? in
                            switch Result(catching: { () throws(AutomationError) in
                                _ = try remaining()
                                try AutomationError.catching { try instance.process.signal(signal) }
                            }) {
                            case .success: nil
                            case .failure where instance.process.hasExited: nil
                            case .failure(let error): error
                            }
                        }
                        let closed: Result<Void, ApplicationError> =
                            switch (closing, closing.flatMap { _ in AppleEventValue.Ordinal.every.specifier(DescType(cDocument)) }) {
                            case (let saving?, let every?):
                                await deliver(
                                    AEEventClass(kAECoreSuite), AEEventID(kAEClose), [(AEKeyword(keyDirectObject), every), (AEKeyword(keyAESaveOptions), NSAppleEventDescriptor(enumCode: saving))])
                            case (.some, nil): .failure(.encodingFailed)
                            case (nil, _): .success(())
                            }
                        let asked: Result<Void, ApplicationError>? =
                            switch (mode, closed) {
                            case (.forcing, _): nil
                            case (_, .failure(let error)) where error[case: \.replied]?.0.code != OSStatus(errAENoSuchObject): .failure(error)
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
                            case .failure(let error) where mode == .asking && (error.is(\.notPermitted) || error[case: \.undelivered] == AppleEventStatus(OSStatus(procNotFound))):
                                switch Result(catching: remaining) {
                                case .success where instance.isAlive && instance.application.terminate(): nil
                                case .success where instance.process.hasExited: nil
                                case .success: AutomationError.event(error)
                                case .failure(let expired): expired
                                }
                            case .failure(let error): AutomationError.event(error)
                            }
                        delivery.resolve(with: refusal.map(Result.failure) ?? .success(()))
                        return refusal.map(Result.failure)
                    })
            }
        }
        return (try hold.value.mapError { $0.adding([hold.released]) }.get(), hold.released)
    }

    func requireOpen(at revision: Int? = nil, since asked: ContinuousClock.Instant? = nil) throws(AutomationError) {
        try AutomationError.checkCancellation()
        switch closed {
        case true: throw .system(.noSuchProcess)
        case false: ()
        }
        try AutomationError.catching { try instance.requireLive() }
        switch revision.map({ $0 != sequence }) == true || asked.map(hasCurrentElements(since:)) == false {
        case true: throw .unanswered
        case false: ()
        }
    }

    // --- [OBSERVATION]

    func watch(_ next: ObservationMode) async {
        switch closed {
        case true: ()
        case false:
            mode = next
            await register()
            switch tracking {
            case .passive: await relinquish()
            case .active: updates.continuation.yield()
            }
        }
    }

    var tracking: ObservationMode {
        switch steps {
        case 1...: .active
        default: mode
        }
    }

    func register() async {
        do throws(AutomationError) {
            try await registering.withLock { () async throws(AutomationError) in
                try requireOpen()
                let launched = !registrationReady && instance.isFinishedLaunching
                await readCapabilities(launched: launched)
                try requireOpen()
                var session: Subscriptions =
                    switch observer {
                    case .success(let held)? where !held.ended.isResolved: held
                    default:
                        try await AutomationError.catching {
                            try await Subscriptions(accessibility.worker(for: instance.process), on: applicationElement, ending: { [updates] in updates.continuation.yield() }) { [weak self] notice in
                                self?.noticed(notice)
                            }
                        }
                    }
                try requireOpen()
                observer = .success(session)
                let wanted = sessionNotifications.filter { name in
                    switch tracking {
                    case .active: name != .eventProcessed || supportsEventReceipts == true
                    case .passive: passiveSessionNotifications.contains(name) || name == .uiElementDestroyed
                    }
                }
                let failures = await session.update(wanted, retryUnsupported: launched)
                switch observer {
                case .success(let current)? where !closed && current.observer === session.observer: observer = .success(session)
                default: return
                }
                try requireOpen()
                registrationReady = registrationReady || (launched && !session.ended.isResolved)
                failures.forEach { failure in send(.failure(AutomationError(failure, process: instance.process))) }
            }
        } catch where closed || Task.isCancelled || error == .system(.noSuchProcess) {} catch {
            observer = .failure(error)
            send(.failure(error))
        }
    }

    private func readCapabilities(launched: Bool) async {
        switch launched {
        case true:
            accessibility.resetCircuit(for: instance.process)
            supportsEventReceipts = nil
            switches.keys.forEach { switches[$0]?.launched() }
        case false: ()
        }
        let needed: [NSAccessibility.Attribute: Bool] = [.preferredLanguage: launched, .supportsEventProcessedNotification: tracking == .active && supportsEventReceipts == nil]
        let requested = needed.filter(\.value).map(\.key)
        let answer: Result<AXUIElement.Attributes, AccessibilityError>? =
            switch requested.isEmpty {
            case true: nil
            case false: await accessibility.attributes(requested, of: [applicationElement]).first
            }
        switch answer {
        case _ where closed || Task.isCancelled: ()
        case .success(let read)?:
            language = read.values.text(.preferredLanguage).map { Locale.Language(identifier: Locale.canonicalLanguageIdentifier(from: $0)) } ?? language
            switch read.observations[.supportsEventProcessedNotification] {
            case .value(let supported): supportsEventReceipts = supported.flag
            case .refused(.attributeUnsupported), .refused(.noValue): supportsEventReceipts = false
            default: ()
            }
        case .failure(let failure)? where !failure.isAbsent: send(.failure(AutomationError(failure)))
        default: ()
        }
    }

    private nonisolated func noticed(_ notification: ElementNotification<AXElementHandle>) {
        let (name, fields) = (notification.name, notification.fields)
        switch (name, DragNotice.notifications[name]) {
        case (.eventProcessed, _): _ = EventReceipt.decode(fields, from: getpid()).map(eventReceipts.yield)
        case (_, let notice?): dragNotices.yield(notice)
        case (_, nil):
            let named: [AXElementHandle] = [NSAccessibility.NotificationUserInfoKey.uiElements, .remoteApplicationElements].flatMap(notification.elements)
            let targets =
                switch (name, named.first) {
                case (.uiElementDestroyed, _), (_, nil): [notification.element] + named
                default: named
                }
            let mark = NotificationSummary(names: [name], since: .now)
            pendingNotifications.withLock { pending in
                pending?.marks.merge(targets.map { ($0, mark) }) { held, later in held.followed(by: later) }
                switch (name, fields[.announcement]?.string) {
                case (.announcementRequested, let message?) where !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                    pending?.announcements.append(.announced(text: message, priority: fields[.priority]?.integer.flatMap(InstanceEvent.Change.Priority.level)))
                default: ()
                }
            }
            absorbing.yield(false)
            notified[name]?.yield(())
            updates.continuation.yield()
        }
    }

    private func note(_ event: WindowServerEvent) async {
        switch event {
        case _ where closed || instance.process.hasExited: return
        case .application(let pid, _) where pid != instance.process.pid: return
        case .window(let id, let change) where change == .created || change == .shown:
            switch (try? connection.window(id: id, reading: []))?.ownerPID {
            case instance.process.pid: windowChanged(id, change)
            case nil: windowUpdates.continuation.yield()
            default: ()
            }
        case .application(_, let isResponsive):
            switch isResponsive {
            case true: accessibility.resetCircuit(for: instance.process)
            case false: ()
            }
            updates.continuation.yield()
            _ = await update(reconciling: false)
        case .window(let number, let change): windowChanged(number, change)
        default: windowUpdates.continuation.yield()
        }
    }

    private func windowChanged(_ number: CGWindowID, _ change: WindowServerEvent.Change) {
        switch change {
        case .created, .shown, .destroyed, .hidden:
            reconciliation.windowsChanged = true
            absorbing.yield(false)
            switch (change, open.values.first { $0.window == number }) {
            case (.created, nil), (.shown, nil): windowAppeared.yield(())
            default: ()
            }
            updates.continuation.yield()
        case .reordered: reconciliation.reordered = true
        default: ()
        }
        windowUpdates.continuation.yield()
    }

    // --- [WINDOWS]

    func refresh() {
        do throws(AutomationError) {
            try requireOpen()
            let process = instance.process.pid
            let desktop = try InstanceState.Window.listed(in: connection, reading: [])
            let listed = try InstanceState.Window.listed(among: desktop, responsibleFor: process, in: connection)
            let ordered = exchange(&reconciliation.reordered, with: false)
            let blocking = state.running?.status.unresponsive != nil
            let before = windows(blocking: blocking).keyed(by: \.number)
            reconciliation.rows = listed
            let shown = windows(blocking: blocking)
            let after = shown.keyed(by: \.number)
            let numbers = Set(after.keys)
            do throws(WindowServerError) { try windowNotifications?.watch(numbers) } catch { send(.failure(AutomationError(error))) }
            let created = numbers.subtracting(before.keys)
            let destroyed = Set(before.keys).subtracting(numbers)
            let turned: [InstanceState.Window] = shown.filter { row in before[row.number].map { held in held.onScreen != row.onScreen && (row.spaces.isEmpty || held.hidden != row.hidden) } == true }
            let hidden = Set(turned.filter { row in !row.onScreen }.map(\.number))
            let appeared = created.union(turned.filter(\.onScreen).map(\.number))
            reconciliation.notifiedWindows.removeAll { number, _ in after[number] == nil }
            switch appeared.first(where: { number in after[number]?.container == nil }) {
            case .some:
                reconciliation.windowsChanged = true
                absorbing.yield(false)
                updates.continuation.yield()
            case nil: ()
            }
            shown.filter { row in appeared.contains(row.number) && (row.container == nil || !created.contains(row.number)) }.forEach { row in send(.signal(.surfaced(window: row.number))) }
            destroyed.filter { number in before[number]?.container == nil }.sorted().forEach { number in send(.signal(.vanished(window: number))) }
            destroyed.forEach { number in arrangement.remove(number) }
            shut(open.values.filter { container in container.window.map { number in destroyed.contains(number) || (container.kind == .menu && hidden.contains(number)) } ?? false })
            switch state.running {
            case let held?: publish(.running(activity(held.status, usage: held.usage)))
            case nil: ()
            }
            switch steps {
            case 1...: reconciliation.stepWindows.formUnion(appeared)
            default: ()
            }
            let covering: Set<CGWindowID> =
                switch mode {
                case .active where ordered || !appeared.isEmpty:
                    try AutomationError.catching { try ProcessSerial.frontProcess() }.map { front in
                        let stack = desktop.filter { row in row.onScreen && !row.desktop && row.layer == CGWindowLevelForKey(.normalWindow) }
                        return Set((stack.firstIndex { row in row.owner == front }.map { ahead in stack[..<ahead] } ?? []).filter { row in row.owner == process }.map(\.number))
                    } ?? []
                case .active, .passive: reconciliation.lowered
                }
            switch covering.first(where: { !reconciliation.lowered.contains($0) }) {
            case .some where covering.isDisjoint(with: reconciliation.stepWindows):
                reconciliation.lowered = covering
                _ = instance.application.unhide()
            default: reconciliation.lowered.formIntersection(covering)
            }
        } catch where closed || Task.isCancelled {} catch { send(.failure(error)) }
    }

    func windows(blocking: Bool) -> [InstanceState.Window] {
        let placed = Dictionary(grouping: open.values, by: \.window)
        return reconciliation.rows.map { row in row.described(by: placed[row.number] ?? [], blocked: blocking || quitSent) }
    }

    // --- [STATUS]

    private var reportedInputStall: Bool { state.running?.status.unresponsive?.source == .windowServer }

    func recordAccessibilityReply(_ answered: Bool, asked: ContinuousClock.Instant) {
        let stalled = reconciliation.accessibilityStalled(after: policy.messagingTimeout)
        reconciliation.recordAccessibilityReply(answered, asked: asked, checked: .now)
        let changed = stalled != reconciliation.accessibilityStalled(after: policy.messagingTimeout)
        let becameReady = answered && !readyForInteraction
        readyForInteraction = readyForInteraction || answered
        switch changed || becameReady || (answered && reportedInputStall) {
        case true: updates.continuation.yield()
        case false: ()
        }
    }

    func update(reconciling: Bool = true) async -> InstanceState {
        do throws(AutomationError) {
            return switch reconciling {
            case false: await updateActivity(reconciling: false)
            case true:
                try await updating.withLock { () async throws(AutomationError) in
                    try requireOpen()
                    self.reconciling += 1
                    absorbing.yield(false)
                    defer {
                        self.reconciling -= 1
                        absorbing.yield(absorbed)
                    }
                    collectNotifications()
                    return await updateActivity(reconciling: true)
                }
            }
        } catch { return state }
    }

    private func updateActivity(reconciling: Bool) async -> InstanceState {
        let read = await Result { () async throws(AutomationError) -> InstanceState.Activity in
            try requireOpen()
            let front = try AutomationError.catching { try ProcessSerial.frontProcess() }
            let now = (active: front.map { $0 == instance.process.pid } ?? instance.isActive, hidden: instance.isHidden)
            let prior = exchange(&activation, with: now)
            switch now.active == prior.active {
            case false: send(.signal(.frontmost(active: now.active)))
            case true: ()
            }
            switch now.hidden == prior.hidden {
            case false: emit(.hidden(hidden: now.hidden))
            case true: ()
            }
            let thread = Result { () throws(Errno) in try MainThread(of: instance.process).state }
            let pending = try pendingInputAge()
            let paused = thread[case: \.success].map { [.stopped, .traced].contains($0) } == true
            switch (paused, pending) {
            case (true, _), (_, .some): return activity(pending: pending, thread: thread)
            case (false, nil): break
            }
            await register()
            try requireOpen()
            switch (reconciling, instance.activationPolicy, reconciliation.deferredNotifications.isEmpty) {
            case (false, _, _): ()
            case (true, .prohibited, true): reconciliation.windowsChanged = false
            case (true, _, _):
                do throws(AutomationError) {
                    let left = try await reconcile(reconciliation.deferredNotifications)
                    reconciliation.deferredNotifications = left
                    switch left.isEmpty {
                    case false: updates.continuation.yield()
                    case true: ()
                    }
                } catch where error.isUnanswered {}
            }
            switch await enable(.manualAccessibility) {
            case let failure? where failure == .system(.noSuchProcess): throw failure
            case let failure? where !failure.isUnanswered: send(.failure(failure))
            default: ()
            }
            return try activity(pending: pendingInputAge(), thread: thread)
        }
        switch (closed || Task.isCancelled, read) {
        case (true, _), (false, .failure(.system(.noSuchProcess))), (false, .failure(.cancelled)): ()
        case (false, .success(let activity)): publish(.running(activity))
        case (false, .failure(let failure)): publish(.failed(failure: failure))
        }
        return state
    }

    private func publish(_ next: InstanceState) {
        let previous = exchange(&state, with: next)
        switch next {
        case .running(let read) where previous.running?.status != read.status: emit(.status(status: read.status))
        case .exited(let ended) where previous.exited != ended: emit(.exited(termination: ended))
        default: ()
        }
        send(.state(next))
        switch (mode, sampling, previous.running?.status.unresponsive, next.running?.status.unresponsive) {
        case (.active, nil, nil, .some): sampling = (.now, Task { await sampleStall() })
        default: ()
        }
    }

    private func sampleStall() async {
        let report = await Result { () async throws(ProcessError) -> URL in try await instance.process.sample(for: policy.messagingTimeout) }
        sampling = nil
        updates.continuation.yield()
        switch (closed, state.running?.status.unresponsive) {
        case (false, .some): emit(report.map(InstanceEvent.Change.sampled(report:)))
        default: ()
        }
    }

    private func pendingInputAge() throws(AutomationError) -> Duration? { try AutomationError.catching { try (serial ?? ProcessSerial.of(instance.process.pid))?.pendingEventAge() } }

    private func activity(pending: Duration?, thread: Result<MainThread.Status, Errno>) -> InstanceState.Activity {
        let asked = [reconciliation.accessibility?.silence?.since, sampling?.began].compactMap(\.self).min().map { began in began.duration(to: .now) }
        let pendingInput = pending.map { age in reportedInputStall || (asked.map { elapsed in elapsed < age } ?? true) } ?? false
        let source: InstanceState.Activity.Status.StallSource? =
            switch (pendingInput, reconciliation.accessibilityStalled(after: policy.messagingTimeout)) {
            case (true, _): .windowServer
            case (false, true): .accessibility
            case (false, false): nil
            }
        readyForInteraction = readyForInteraction || instance.isFinishedLaunching || reconciliation.rows.contains(where: \.presented) || open.values.contains(where: \.prompting)
        let status: InstanceState.Activity.Status =
            switch source {
            case let source?: .init(stall: source, thread: thread)
            case nil: .init(ready: readyForInteraction)
            }
        let usage = source.map { _ in
            (state.running?.usage?[case: \.success]?.start.map(Result.success) ?? Result { () throws(Errno) in try ResourceUsage(of: instance.process) }).flatMap { start in
                Result { () throws(Errno) in try ResourceUsage.Interval(since: start) }
            }
        }
        return activity(status, usage: usage)
    }

    private func activity(_ status: InstanceState.Activity.Status, usage: Result<ResourceUsage.Interval, Errno>?) -> InstanceState.Activity {
        InstanceState.Activity(status: status, active: activation.active, windows: windows(blocking: status.unresponsive != nil), usage: usage, statusItems: nil)
    }

    // --- [ASSISTANCE]

    private var needsAssistance: Bool { !closed && tracking == .active }

    private func enable(_ attribute: AccessibilitySwitch.Kind) async -> AutomationError? {
        do throws(AutomationError) {
            return try await assisting.withLock { () async throws(AutomationError) in
                switch switches[attribute] {
                case .available? where needsAssistance:
                    let prior: Result<Bool, AccessibilityError> =
                        switch attribute {
                        case .enhancedUserInterface where assisting.isSuspended: .success(true)
                        default: await Result { () async throws(AccessibilityError) in try await applicationRoot.attribute(attribute.key)() }
                        }
                    switch prior {
                    case .success(true):
                        switches[attribute] = .alreadyEnabled
                        return nil
                    case .failure(let failure) where !failure.isAbsent || failure.cause == .null || failure.cause == .missing: throw AutomationError(failure)
                    default: return await writeAssistance(attribute, enabled: true)
                    }
                default: return nil
                }
            }
        } catch { return error }
    }

    private func writeAssistance(_ attribute: AccessibilitySwitch.Kind, enabled: Bool) async -> AutomationError? {
        switch attribute {
        case _ where needsAssistance != enabled: return nil
        case .enhancedUserInterface where !enabled: assisting.relinquish()
        default: break
        }
        let acknowledged = await Result { () async throws(AccessibilityError) -> Bool in
            do throws(AccessibilityError) {
                let worker = try accessibility.worker(for: instance.process)
                try await worker.perform(priority: .high, ignoringCircuit: !enabled, call: .action, object: ObjectIdentifier(applicationElement), mapping: { $0 }, observing: { $0 }) {
                    [applicationRoot] () throws(AccessibilityError) in try applicationRoot.element.set(attribute.key.name, to: .bool(value: enabled))
                }
                return true
            } catch where enabled && error.isAbsent { return false }
        }.mapError(AutomationError.init)
        switches[attribute]?.wrote(enabled, acknowledged: acknowledged, launched: instance.isFinishedLaunching)
        switch acknowledged {
        case .success(true) where enabled && attribute == .enhancedUserInterface && needsAssistance:
            webContentCompletes = .now.advanced(by: policy.webContentDelay)
            return nil
        case .success: return nil
        case .failure(.system(.noSuchProcess)) where !enabled: return nil
        case .failure(let failure): return failure
        }
    }

    private func relinquish() async {
        webContentCompletes = nil
        await withTaskCancellationShield {
            _ = try? await assisting.withLock { () async throws(CancellationError) in
                let owed = AccessibilitySwitch.Kind.allCases.filter { switches[$0]?.isOwed == true }
                await owed.async.forEach(isolation: self) { attribute in
                    let failure = await writeAssistance(attribute, enabled: false)
                    failure.map { send(.failure($0)) }
                }
            }
        }
    }

    func completeWebContent(of elements: some Sequence<ElementSnapshot<ElementID>>) async {
        let requested = needsAssistance && switches[.manualAccessibility]?.isServed != true && switches[.enhancedUserInterface] == .available
        let areas = elements.filter { requested && $0.role == .webAreaRole }.compactMap { elementReferences.handles[$0.id] }
        let answers = await accessibility.attributes([.chromeAXNodeId, .languageAttribute], of: areas)
        let incomplete = answers.contains { answer in
            let values = answer[case: \.success]?.values
            return values?[.chromeAXNodeId] != nil && values?.text(.languageAttribute) == nil
        }
        let failure: AutomationError? =
            switch incomplete {
            case true: await enable(.enhancedUserInterface)
            case false: nil
            }
        switch failure {
        case let failure?: send(.failure(failure))
        case nil: ()
        }
    }

    func webContentCompleted() async -> Bool {
        switch webContentCompletes {
        case nil: return false
        case let instant?:
            do { try await ContinuousClock().sleep(until: instant) } catch { return false }
            let completed = !closed && webContentCompletes == instant
            switch completed {
            case true: webContentCompletes = nil
            case false: ()
            }
            return completed
        }
    }

    func shifted() async -> Bool {
        do throws(AutomationError) {
            return try await assisting.withLock { () async throws(AutomationError) in
                try requireOpen()
                let attributes = AccessibilitySwitch.Kind.allCases.filter { $0 != .enhancedUserInterface || !assisting.isSuspended }
                let readings = try await AutomationError.catching { try await applicationRoot.observations(of: attributes.map { $0.key.name }) }
                return zip(attributes, readings).compactMap { attribute, reading in reading.observation[case: \.success]?.flag.flatMap { switches[attribute]?.read(served: $0) } }.contains(true)
            }
        } catch where closed || Task.isCancelled { return false } catch {
            send(.failure(error))
            return false
        }
    }
}
