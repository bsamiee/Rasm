internal import Algorithms
internal import AppKit
internal import AppleEvents
internal import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreServices.AE
internal import Diagnostics
internal import Errors
internal import Files
internal import Foundation
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

extension InstanceState.Activity.Status {
    init(unresponsive thread: MainThread.Status?, ready: Bool) {
        self =
            switch (thread, ready) {
            case (let thread?, _): .unresponsive(thread: thread)
            case (nil, true): .responding
            case (nil, false): .launching
            }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

extension ApplicationSession {
    // --- [LIFECYCLE]

    func start(windows notices: AsyncStream<Result<WindowNotification, DomainError<AutomationReason>>>, ending: @escaping @Sendable () async -> Void) {
        let own = getpid()
        observer = Result { () throws(DomainError<WindowServerReason>) in
            try AXObserverSession(pid: instance.process.pid) { [weak self] element, name, fields in self?.noticed(element, name, fields, from: own) }
        }.mapError(DomainError<AutomationReason>.init)
        language =
            (applicationElement.rawAttribute(.preferredLanguage).value as? String).flatMap { spoken in
                spoken.isEmpty ? nil : Locale.Language(identifier: Locale.canonicalLanguageIdentifier(from: spoken))
            } ?? language
        observations = [\NSRunningApplication.isActive, \.isHidden, \.isFinishedLaunching].map { property in instance.application.observe(property) { [updates] _, _ in updates.continuation.yield() } }
        register()
        refresh()
        updates.continuation.yield()
        living = Task {
            let watching = Task {
                await withDiscardingTaskGroup { group in
                    group.addTask { await self.updates.stream.reduce(into: ()) { _, _ in _ = await self.update() } }
                    group.addTask { await notices.reduce(into: ()) { _, notice in await self.note(notice) } }
                    group.addTask { await self.windowUpdates.stream.reduce(into: ()) { _, _ in await self.refresh() } }
                }
            }
            await instance.lifetime(clock: SuspendingClock()).reduce(into: ()) { @Sendable _, next in
                watching.cancel()
                await self.publish(next)
            }
            watching.cancel()
            await watching.value
            await withTaskCancellationShield {
                closed = true
                exchange(&steps.waiting, with: []).forEach { waiter in waiter.resume() }
                switch state {
                case .exited:
                    let table = handleStore.tableFile.url
                    do { _ = try table.ifPresent { () throws in try FileManager.default.removeItem(at: table) } } catch { send(.failure(DomainError<AutomationReason>(file: table, error))) }
                case .running, .failed: relinquish()
                }
                observer = nil
                observations = []
                live.finish()
                notified.values.forEach { channel in channel.finish() }
                processing.finish()
                let sample = exchange(&sampling, with: nil)?.task
                sample?.cancel()
                await sample?.value
                await ending()
            }
        }
    }

    func finish() async {
        living?.cancel()
        await living?.value
    }

    private nonisolated func noticed(_ element: AXUIElement, _ name: NSAccessibility.Notification, _ fields: [NSAccessibility.NotificationUserInfoKey: Any], from own: pid_t) {
        switch name {
        case .eventProcessed, .mainThreadIdle: _ = Processed.decoded(name, fields: fields, from: own).map(processing.yield)
        default:
            let named = [NSAccessibility.NotificationUserInfoKey.uiElements, .remoteApplicationElements].flatMap { key in (fields[key] as? [AnyObject])?.compactMap(AXUIElement.decode) ?? [] }
            let cleared: Set<NSAccessibility.Notification> = menuVisibilityNotifications.contains(name) ? menuVisibilityNotifications : []
            let announcement: String? = name == .announcementRequested ? (fields[.announcement] as? NSAttributedString)?.string ?? (fields[.announcement] as? String) : nil
            (named.isEmpty ? [element] : named).forEach { changed in
                pendingNotifications.withLock { pending in
                    pending[changed, default: []].subtract(cleared)
                    pending[changed, default: []].insert(name)
                }
            }
            _ = announcement.map { text in announced.withLock { held in held.append((text, (fields[.priority] as? Int).flatMap(InstanceEvent.Change.Priority.level))) } }
            notified[name]?.yield(())
            updates.continuation.yield()
        }
    }

    private func note(_ notice: Result<WindowNotification, DomainError<AutomationReason>>) {
        switch notice {
        case .failure(let failure): send(.failure(failure))
        case .success(.appUnresponsive), .success(.appResponsive): _ = update()
        case .success(.created), .success(.destroyed), .success(.shown), .success(.hidden):
            reconciliation.windowsChanged = true
            windowUpdates.continuation.yield()
            updates.continuation.yield()
        case .success(.reordered):
            reconciliation.reordered = true
            windowUpdates.continuation.yield()
        case .success: windowUpdates.continuation.yield()
        }
    }

    // --- [OBSERVATION]

    func watch(_ next: ObservationMode) {
        mode = next
        switch next {
        case .active: updates.continuation.yield()
        case .passive: relinquish()
        }
        register()
    }

    func register() {
        let session = observer?[case: \.success]
        let read: (answer: AXError, values: [NSAccessibility.Attribute: AttributeValue])? =
            switch (mode, supported, session) {
            case (.active, nil, _?): applicationElement.attributes(Array(processedSessionNotifications.keys))
            case (.active, _, _), (.passive, _, _): nil
            }
        supported = read.flatMap { read in read.answer == .success ? Set(processedSessionNotifications.filter { attribute, _ in read.values[attribute]?.bool == true }.values) : nil } ?? supported
        let wanted: Set<NSAccessibility.Notification> =
            switch mode {
            case .active:
                Set(sessionNotifications).subtracting(
                    Set(processedSessionNotifications.values).subtracting(supported ?? []).union(processingFollowed.withLock { followed in followed } ? [] : [.mainThreadIdle]))
            case .passive: passiveSessionNotifications
            }
        let added = sessionNotifications.filter { notification in wanted.contains(notification) && !answered.contains(notification) }
        let removed = answered.subtracting(wanted).filter { notification in steps.running == 0 || notification == .mainThreadIdle }
        let answers: [(notification: NSAccessibility.Notification, answer: AXError)] =
            session.map { session in
                added.map { notification in (notification, session.addNotification(notification, for: applicationElement)) }
                    + removed.map { notification in (notification, session.removeNotification(notification, for: applicationElement)) }
            } ?? []
        answered.formSymmetricDifference(answers.filter { entry in entry.answer != .cannotComplete }.map(\.notification))
        answers.filter { entry in ![AXError.success, .cannotComplete, .notificationUnsupported, .notificationAlreadyRegistered, .notificationNotRegistered].contains(entry.answer) }.forEach {
            notification, answer in send(.failure(DomainError<AutomationReason>(answer, subject: "\(notification.rawValue) of \(instance.displayName)", process: instance.process.pid)))
        }
    }

    // --- [WINDOWS]

    private func refresh() {
        let catalog = WindowCatalog(connection: connection)
        let process = instance.process.pid
        do throws(DomainError<AutomationReason>) {
            let listed = try InstanceState.Window.listed(in: catalog, responsibleFor: process)
            let ordered = exchange(&reconciliation.reordered, with: false)
            let blocking = state.running?.status.is(\.unresponsive) == true
            let before = windows(blocking: blocking).keyed(by: \.number)
            reconciliation.rows = listed
            let shown = windows(blocking: blocking)
            let after = shown.keyed(by: \.number)
            let events: [(change: WindowNotification, window: InstanceState.Window)] = chain(shown.map(\.number), before.keys.sorted()).uniqued().flatMap {
                number -> [(WindowNotification, InstanceState.Window)] in
                let changes: [WindowNotification] =
                    switch (before[number], after[number]) {
                    case (nil, _?): [.created]
                    case (_?, nil): [.destroyed]
                    case let (held?, read?):
                        [
                            held.onScreen != read.onScreen && (read.spaces.isEmpty || held.hidden != read.hidden) ? (read.onScreen ? .shown : .hidden) : nil,
                            held.layer != read.layer ? .levelChanged : nil, held.frame.origin != read.frame.origin ? .moved : nil, held.frame.size != read.frame.size ? .resized : nil,
                            Set(read.spaces.map(\.id)).isSubset(of: held.spaces.map(\.id)) ? nil : .addedToSpace,
                            Set(held.spaces.map(\.id)).isSubset(of: read.spaces.map(\.id)) ? nil : .removedFromSpace
                        ].compactMap(\.self)
                    case (nil, nil): []
                    }
                return (after[number] ?? before[number]).map { row in changes.map { change in (change, row) } } ?? []
            }
            let touched = Dictionary(grouping: events, by: \.change).mapValues { group in Set(group.map(\.window.number)) }
            let destroyed = touched[.destroyed, default: []]
            let hidden = touched[.hidden, default: []]
            let appeared = touched[.created, default: []].union(touched[.shown, default: []])
            reconciliation.notifiedWindows.removeAll { number, _ in after[number] == nil }
            events.filter { event in event.window.container == nil || ![.created, .destroyed, .moved, .resized].contains(event.change) }.forEach { event in
                emit(.window(change: event.change, window: event.window))
            }
            destroyed.forEach(forgetArrangement(of:))
            shut(open.values.filter { container in container.window.map { number in destroyed.contains(number) || (container.kind == .menu && hidden.contains(number)) } ?? false })
            _ = state.running.map { held in publish(.running(activity(held.status, usage: held.usage))) }
            reconciliation.stepWindows.formUnion(steps.running > 0 ? appeared : [])
            let covering: Set<CGWindowID> =
                switch (mode, ordered || !appeared.isEmpty) {
                case (.active, true):
                    try DomainError<AutomationReason>.catching { try ProcessSerial.frontProcess() }.map { front in
                        let stack = InstanceState.Window.listed(in: catalog) { row in row.onScreen && row.layer == CGWindowLevelForKey(.normalWindow) }
                        return Set((stack.firstIndex { row in row.owner == front }.map { ahead in stack[..<ahead] } ?? []).filter { row in row.owner == process }.map(\.number))
                    } ?? []
                case (.active, false), (.passive, _): reconciliation.lowered
                }
            let raised: Set<CGWindowID>? = covering.isSubset(of: reconciliation.lowered) || !covering.isDisjoint(with: reconciliation.stepWindows) ? nil : covering
            reconciliation.lowered = raised ?? reconciliation.lowered.intersection(covering)
            _ = raised.map { _ in instance.application.unhide() }
        } catch { send(.failure(error)) }
    }

    func windows(blocking: Bool) -> [InstanceState.Window] {
        let placed = Dictionary(grouping: open.values, by: \.window)
        return reconciliation.rows.map { row in row.described(by: placed[row.number] ?? [], blocked: blocking || quitSent) }
    }

    // --- [STATE]

    func update() -> InstanceState {
        let read: Result<InstanceState.Activity, DomainError<AutomationReason>>? =
            closed
            ? nil
            : Result { () throws(DomainError<AutomationReason>) -> InstanceState.Activity in
                let noticed = pendingNotifications.withLock { queued in exchange(&queued, with: [:]) }
                arrangement.arrangementWindows.filter { _, element in noticed[element]?.contains(.uiElementDestroyed) == true }.keys.forEach(forgetArrangement(of:))
                let marked = exchange(&reconciliation.deferredNotifications, with: [:]).merging(noticed) { deferred, arrived in
                    (arrived.isDisjoint(with: menuVisibilityNotifications) ? deferred : deferred.subtracting(menuVisibilityNotifications)).union(arrived)
                }
                let now = (active: instance.isActive, hidden: instance.isHidden)
                let announcements: [InstanceEvent.Change] = announced.withLock { queued in exchange(&queued, with: []) }.map { text, priority in .announced(text: text, priority: priority) }
                let toggled: [InstanceEvent.Change?] = [now.active == activation.active ? nil : .frontmost(active: now.active), now.hidden == activation.hidden ? nil : .hidden(hidden: now.hidden)]
                chain(announcements, toggled.compactMap(\.self)).forEach(emit)
                let unhiding: RunningApplication? = revealing && now.hidden ? instance : nil
                _ = unhiding?.application.unhide()
                revealing = revealing && !now.hidden && !now.active
                activation = now
                _ = marked.values.first { names in names.contains(.titleChanged) }.map { _ in windowUpdates.continuation.yield() }
                let thread = try DomainError<AutomationReason>.catching(subject: instance.displayName) { try MainThread(of: instance.process) }
                let pending = try DomainError<AutomationReason>.catching { try serial?.pendingEventAge() }
                let asked = [reconciliation.unanswered, sampling?.began].compactMap(\.self).min().map { began in began.duration(to: .now) }
                let held = [.stopped, .traced].contains(thread.state) || pending != nil
                reconciliation.deferredNotifications = held ? marked : [:]
                do throws(DomainError<AutomationReason>) {
                    _ = try (held || (instance.activationPolicy == .prohibited && marked.isEmpty) ? nil : marked).map(reconcile)
                    let writing = assistance == .undecided && !held && mode == .active
                    let accepts = try writing ? applicationElement.settable(.manualAccessibility) : false
                    let refused = accepts ? manuallyAccessible(true) : nil
                    assistance =
                        switch (writing, accepts, refused) {
                        case (false, _, _): assistance
                        case (true, false, _): .unmanaged
                        case (true, true, nil): .manual
                        case (true, true, let refused?) where [.unanswered, .unansweredMayHaveRun, .system(.noSuchProcess)].contains(refused.reason): throw refused
                        case (true, true, _?): .unmanaged
                        }
                    _ = refused.map { refused in send(.failure(refused)) }
                } catch  where [.unanswered, .unansweredMayHaveRun].contains(error.reason) { reconciliation.deferredNotifications = marked }
                let status = InstanceState.Activity.Status(
                    unresponsive: pending.flatMap { age in asked.map { elapsed in elapsed < age } ?? true || state.running?.status.is(\.unresponsive) == true ? thread.state : nil },
                    ready: instance.isFinishedLaunching || open.values.contains(where: \.prompting))
                let usage: Result<ResourceUsage.Interval, Errno>? =
                    status.is(\.unresponsive)
                    ? (state.running?.usage?[case: \.success]?.start.map(Result.success) ?? Result { () throws(Errno) in try ResourceUsage(of: instance.process) }).flatMap { start in
                        Result { () throws(Errno) in try ResourceUsage.Interval(since: start) }
                    } : nil
                return activity(status, usage: usage)
            }
        let next: InstanceState? =
            switch (state, read) {
            case (.exited, _), (_, nil): nil
            case (_, .success(let activity)): .running(activity)
            case (_, .failure(let failure)) where failure.reason == .system(.noSuchProcess): nil
            case (_, .failure(let failure)): .failed(failure: failure)
            }
        _ = next.map(publish)
        return state
    }

    private func publish(_ next: InstanceState) {
        let changes: [InstanceEvent.Change] =
            switch (state, next) {
            case (.running(let held), .running(let read)) where held.status == read.status: []
            case (_, .running(let read)): [.status(status: read.status)]
            case (.exited(let held), .exited(let ended)) where held == ended: []
            case (_, .exited(let ended)): [.exited(termination: ended)]
            case (_, .failed): []
            }
        let entering = next.running?.status.is(\.unresponsive) == true && state.running?.status.is(\.unresponsive) != true
        changes.forEach(emit)
        sampling =
            mode == .active && sampling == nil && entering
            ? (
                began: ContinuousClock.now,
                task: Task {
                    let report = await Result { () async throws(DomainError<DiagnosticReason>) -> URL in try await ProcessSampler.sample(instance.process, for: policy.messagingTimeout) }
                    _ = state.running?.status[case: \.unresponsive].map { _ in emit(report.map(InstanceEvent.Change.sampled(report:))) }
                    sampling = nil
                    updates.continuation.yield()
                }
            ) : sampling
        state = next
        send(.state(next))
    }

    private func activity(_ status: InstanceState.Activity.Status, usage: Result<ResourceUsage.Interval, Errno>?) -> InstanceState.Activity {
        InstanceState.Activity(status: status, active: activation.active, windows: windows(blocking: status.is(\.unresponsive)), usage: usage, statusItems: nil)
    }

    // --- [ASSISTANCE]

    private func manuallyAccessible(_ enabled: Bool) -> DomainError<AutomationReason>? {
        switch applicationElement.writeAttribute(.manualAccessibility, value: enabled as CFBoolean) {
        case .success, .attributeUnsupported, .notImplemented: nil
        case let answer: DomainError<AutomationReason>(answer, subject: "AXManualAccessibility of \(instance.displayName)", process: instance.process.pid)
        }
    }

    private func relinquish() {
        switch assistance {
        case .manual:
            switch manuallyAccessible(false) {
            case let failure? where failure.reason != .system(.noSuchProcess): send(.failure(failure))
            case .some, .none: assistance = .undecided
            }
        case .undecided, .unmanaged: ()
        }
    }

    func shifted() -> Bool {
        let read = applicationElement.attributes([.enhancedUserInterface, .manualAccessibility])
        let assisted: Bool? = read.answer == .success ? read.values.values.contains { value in value.bool == true } : nil
        let changed: Bool = assisted.map { assisted in assisted != (assistance == .manual) } ?? false
        assistance = assisted == true ? .manual : assistance
        return changed
    }

    // --- [QUIT]

    enum QuitMode: String, Decodable, Sendable { case asking, saving, discarding, forcing }

    func quit(_ mode: QuitMode) async throws(DomainError<AutomationReason>) -> (state: InstanceState, released: DomainError<AutomationReason>?) {
        let saving: OSType? =
            switch mode {
            case .saving: OSType(kAEYes)
            case .discarding: OSType(kAENo)
            case .asking, .forcing: nil
            }
        let scripted: Installation? = try DomainError<AutomationReason>.catching {
            try saving.flatMap { _ in instance.bundleURL }.map { url in try Installation(at: url) }.flatMap { installation in try installation.scriptable ? installation : nil }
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
        let quitting: OSType? = accepts(AEEventClass(kCoreEventClass), AEEventID(kAEQuitApplication)) ? saving : nil
        let closing: OSType? = quitting == nil && accepts(AEEventClass(kAECoreSuite), AEEventID(kAEClose)) ? saving : nil
        let (pid, subject) = (instance.process.pid, "quit of \(instance.displayName)")
        let hold = try await foregroundGrant.holding(excluding: { application in application.processIdentifier == pid }) { () async throws(DomainError<AutomationReason>) -> InstanceState in
            switch (mode, open.values.first(where: \.prompting)) {
            case (.asking, _?), (.saving, _?), (.discarding, _?): return state
            case (.forcing, _), (_, nil):
                let stream = messages()
                quitSent = true
                defer { quitSent = false }
                return try await Task.race(
                    { () async throws(DomainError<AutomationReason>) -> InstanceState in
                        let settled = await stream.reductions((state: InstanceState?.none, prompted: false)) { watch, message in
                            (message.state, watch.prompted || message.event?.change.is(\.prompting) == true)
                        }.first { watch in
                            switch (watch.state, mode) {
                            case (.exited(let termination), _): termination.report != nil || termination.exit.producesReport == false
                            case (.failed, _): true
                            case (.running, .asking), (.running, .saving), (.running, .discarding): watch.prompted
                            case (.running, .forcing), (nil, _): false
                            }
                        }
                        return switch settled?.state {
                        case .failed(let failure): throw failure
                        case let state?: state
                        case nil: await self.current
                        }
                    },
                    until: { [instance] () async -> Result<InstanceState, DomainError<AutomationReason>>? in
                        let deliver = {
                            (eventClass: AEEventClass, eventID: AEEventID, parameters: sending [(AEKeyword, NSAppleEventDescriptor)]) async -> Result<Void, DomainError<AppleEventReason>> in
                            let event = NSAppleEventDescriptor.event(class: eventClass, id: eventID, target: NSAppleEventDescriptor(processIdentifier: pid), parameters: parameters)
                            do throws(DomainError<AppleEventReason>) { return .success(try await NSAppleEventDescriptor.send(event, reading: { _ in })) } catch { return .failure(error) }
                        }
                        let kill = { (signal: Int32) -> DomainError<AutomationReason>? in
                            switch Result(catching: { () throws(DomainError<ProcessReason>) in try instance.process.signal(signal) }) {
                            case .success: nil
                            case .failure(let error) where error.reason == .system(.noSuchProcess): nil
                            case .failure(let error): DomainError<AutomationReason>(subject: subject, reason: .process(error))
                            }
                        }
                        let closed: Result<Void, DomainError<AppleEventReason>> =
                            switch (closing, AppleEventValue.Ordinal.every.specifier(DescType(cDocument))) {
                            case let (saving?, every?):
                                await deliver(
                                    AEEventClass(kAECoreSuite), AEEventID(kAEClose), [(AEKeyword(keyDirectObject), every), (AEKeyword(keyAESaveOptions), NSAppleEventDescriptor(enumCode: saving))])
                            case (nil, _), (_, nil): .success(())
                            }
                        let asked: Result<Void, DomainError<AppleEventReason>>? =
                            switch (mode, closed) {
                            case (.forcing, _): nil
                            case (_, .failure(let error)) where error.reason[case: \.replied]?.0.code != OSStatus(errAENoSuchObject): .failure(error)
                            case (_, .success), (_, .failure):
                                await deliver(
                                    AEEventClass(kCoreEventClass), AEEventID(kAEQuitApplication),
                                    quitting.map { saving in [(AEKeyword(keyAESaveOptions), NSAppleEventDescriptor(enumCode: saving))] } ?? [])
                            }
                        let refusal: DomainError<AutomationReason>? =
                            switch asked {
                            case nil: kill(SIGKILL)
                            case .success: nil
                            case .failure where instance.process.hasExited: nil
                            case .failure(let error) where error.reason == .undelivered(AppleEventStatus(OSStatus(procNotFound))): kill(SIGTERM)
                            case .failure(let error) where mode == .asking && error.reason.is(\.notPermitted):
                                instance.application.terminate() ? nil : DomainError<AutomationReason>(subject: subject, reason: .event(error))
                            case .failure(let error): DomainError<AutomationReason>(subject: subject, reason: .event(error))
                            }
                        return refusal.map(Result.failure)
                    })
            }
        }
        return (try hold.value.get(), hold.released)
    }
}
