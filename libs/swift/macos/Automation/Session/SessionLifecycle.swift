internal import Algorithms
internal import AppKit
internal import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import ConcurrencyExtras
internal import CoreServices.AE
internal import Hosting
public import Encoding
internal import Files
internal import Foundation
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

extension InstanceState.Activity.Status { init(unresponsive thread: MainThread.Status?, ready: Bool) { self = thread.map(Self.unresponsive(thread:)) ?? (ready ? .responding : .launching) } }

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
        until stop: AsyncStream<Void>, receiving windows: @escaping @Sendable (@escaping @Sendable (Result<SessionRegistry.Notice, DomainError<AutomationReason>>) async -> Void) async -> Void,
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
        windows: @escaping @Sendable (@escaping @Sendable (Result<SessionRegistry.Notice, DomainError<AutomationReason>>) async -> Void) async -> Void, started: @escaping @Sendable () async -> Void
    ) async {
        await prepareObservation()
        await withDiscardingTaskGroup { group in
            group.addTask { await self.updates.stream.forEach { _ in _ = await self.update() } }
            group.addTask { await windows { notice in await self.note(notice) } }
            group.addTask { await self.windowUpdates.stream.forEach { _ in await self.refresh() } }
            await (Task.isCancelled ? nil : started)?()
            await instance.lifetime(clock: SuspendingClock()).forEach { next in
                group.cancelAll()
                await self.publish(next)
            }
            group.cancelAll()
        }
    }

    private func prepareObservation() {
        observer = Result { () throws(DomainError<WindowServerReason>) in try AXObserverSession(pid: instance.process.pid) { [weak self] element, name, fields in self?.noticed(element, name, fields) }
        }.mapError(DomainError<AutomationReason>.init)
        language =
            (applicationElement.rawAttribute(.preferredLanguage).value as? String).flatMap { spoken in
                spoken.isEmpty ? nil : Locale.Language(identifier: Locale.canonicalLanguageIdentifier(from: spoken))
            } ?? language
        observations = [\NSRunningApplication.isActive, \.isHidden, \.isFinishedLaunching].map { property in instance.application.observe(property) { [updates] _, _ in updates.continuation.yield() } }
        register()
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
            _ = Result { () throws in try table.ifPresent { () throws in try FileManager.default.removeItem(at: table) } }.error.map { error in
                send(.failure(DomainError<AutomationReason>(file: table, error)))
            }
        case nil: relinquish()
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
        processing.finish()
        let sample = exchange(&sampling, with: nil)?.task
        sample?.cancel()
        await sample?.value
    }

    func requireOpen() throws(DomainError<AutomationReason>) {
        switch (closed || instance.process.hasExited, Task.isCancelled) {
        case (_, true): throw .init(subject: instance.displayName, reason: .cancelled)
        case (true, false): throw .init(subject: instance.displayName, reason: .system(.noSuchProcess))
        case (false, false): break
        }
    }

    private nonisolated func noticed(_ element: AXUIElement, _ name: NSAccessibility.Notification, _ fields: [NSAccessibility.NotificationUserInfoKey: Any]) {
        switch Processed.decoders[name] {
        case let decode?: _ = decode(fields, getpid()).map(processing.yield)
        case nil:
            let named = [NSAccessibility.NotificationUserInfoKey.uiElements, .remoteApplicationElements].flatMap { key in (fields[key] as? [AnyObject])?.compactMap(AXUIElement.decode) ?? [] }
            let cleared: Set<NSAccessibility.Notification> = menuVisibilityNotifications.contains(name) ? menuVisibilityNotifications : []
            let changed: [(NoticeElement, Set<NSAccessibility.Notification>)] = (named.isEmpty ? [element] : named).map { changed in (NoticeElement(retaining: changed), [name]) }
            let announcement: String? = name == .announcementRequested ? (fields[.announcement] as? NSAttributedString)?.string ?? (fields[.announcement] as? String) : nil
            pendingNotifications.withLock { pending in pending.merge(changed) { held, arrived in held.subtracting(cleared).union(arrived) } }
            _ = announcement.map { text in announced.withLock { held in held.append((text, (fields[.priority] as? Int).flatMap(InstanceEvent.Change.Priority.level))) } }
            notified[name]?.yield(())
            updates.continuation.yield()
        }
    }

    private func note(_ notice: Result<SessionRegistry.Notice, DomainError<AutomationReason>>) {
        switch notice.map(\.notification) {
        case .failure(let failure): send(.failure(failure))
        case .success(.appUnresponsive), .success(.appResponsive): _ = update()
        case .success(.created), .success(.destroyed), .success(.shown), .success(.hidden):
            reconciliation.windowsChanged = true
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

    func watch(_ next: ObservationMode) {
        mode = next
        switch (next, steps) {
        case (.active, _): updates.continuation.yield()
        case (.passive, 0): relinquish()
        case (.passive, _): break
        }
        register()
    }

    func register() {
        let ready = instance.isFinishedLaunching
        switch (registrationReady, ready) {
        case (false, true):
            rejected = rejected.filter { _, answer in answer == .cannotComplete }
            supported = nil
        case (_, _): break
        }
        registrationReady = ready
        let session = observer?[case: \.success]
        let tracking: ObservationMode = steps > 0 ? .active : mode
        let read: (answer: AXError, values: [NSAccessibility.Attribute: AttributeValue])? =
            switch (tracking, supported, session) {
            case (.active, nil, _?): applicationElement.attributes(Array(processedSessionNotifications.keys))
            case (.active, _, _), (.passive, _, _): nil
            }
        supported = read.flatMap { read in read.answer == .success ? Set(processedSessionNotifications.filter { attribute, _ in read.values[attribute]?.bool == true }.values) : nil } ?? supported
        let wanted: Set<NSAccessibility.Notification> =
            switch tracking {
            case .active:
                Set(sessionNotifications).subtracting(
                    Set(processedSessionNotifications.values).subtracting(supported ?? []).union(processingFollowed.withLock { followed in followed } ? [] : [.mainThreadIdle]))
            case .passive: passiveSessionNotifications
            }
        let target = applicationElement
        let pending = rejected.filter { _, answer in answer == .cannotComplete }.keys
        let unsupported = rejected.filter { _, answer in answer == .notificationUnsupported }.keys
        let adding = wanted.subtracting(answered).subtracting(unsupported)
        let removing = answered.union(pending).subtracting(wanted)
        switch session {
        case nil: break
        case let observer?:
            let added = sessionNotifications.filter(adding.contains)
            let removed = sessionNotifications.filter { name in removing.contains(name) && (steps == 0 || name == .mainThreadIdle) }
            let additions = added.map { name in (name, observer.addNotification(name, for: target)) }
            let removals = removed.map { name in (name, observer.removeNotification(name, for: target)) }
            additions.forEach { notification, answer in
                switch answer {
                case .success, .notificationAlreadyRegistered:
                    answered.insert(notification)
                    rejected[notification] = nil
                default: rejected[notification] = answer
                }
            }
            answered.subtract(removed)
            removed.forEach { notification in rejected[notification] = nil }
            let routine: Set<AXError> = [.success, .cannotComplete, .notificationUnsupported, .notificationAlreadyRegistered, .notificationNotRegistered]
            (additions + removals).filter { _, answer in !routine.contains(answer) }.forEach { notification, answer in
                send(.failure(DomainError<AutomationReason>(answer, subject: "\(notification.rawValue) of \(instance.displayName)", process: instance.process)))
            }
        }
    }

    // --- [WINDOWS]

    private func refresh() {
        let process = instance.process.pid
        _ = Result { () throws(DomainError<AutomationReason>) in
            let listed = try InstanceState.Window.listed(in: connection, responsibleFor: process)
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
                    case let (held?, read?):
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
            let hidden = touched[.hidden, default: []]
            let appeared = touched[.created, default: []].union(touched[.shown, default: []])
            reconciliation.notifiedWindows.removeAll { number, _ in after[number] == nil }
            events.filter { event in event.window.container == nil || ![.created, .destroyed, .moved, .resized].contains(event.change) }.forEach { event in
                emit(.window(change: event.change, window: event.window))
            }
            destroyed.forEach(forgetArrangement(of:))
            shut(open.values.filter { container in container.window.map { number in destroyed.contains(number) || (container.kind == .menu && hidden.contains(number)) } ?? false })
            _ = state.running.map { held in publish(.running(activity(held.status, usage: held.usage))) }
            reconciliation.stepWindows.formUnion(steps > 0 ? appeared : [])
            let covering: Set<CGWindowID> =
                switch mode {
                case .active where ordered || !appeared.isEmpty:
                    try DomainError<AutomationReason>.catching { try ProcessSerial.frontProcess() }.map { front in
                        let stack = InstanceState.Window.listed(in: connection) { row in row.onScreen && !row.desktop && row.layer == CGWindowLevelForKey(.normalWindow) }
                        return Set((stack.firstIndex { row in row.owner == front }.map { ahead in stack[..<ahead] } ?? []).filter { row in row.owner == process }.map(\.number))
                    } ?? []
                case .active, .passive: reconciliation.lowered
                }
            let raised = !covering.isSubset(of: reconciliation.lowered) && covering.isDisjoint(with: reconciliation.stepWindows) ? covering : nil
            reconciliation.lowered = raised ?? reconciliation.lowered.intersection(covering)
            _ = raised.map { _ in instance.application.unhide() }
        }.error.map { failure in send(.failure(failure)) }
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
                let queued = pendingNotifications.withLock { queued in exchange(&queued, with: [:]) }
                let noticed = Dictionary(uniqueKeysWithValues: queued.map { entry in (entry.key.element, entry.value) })
                arrangement.arrangementWindows.filter { _, element in noticed[element]?.contains(.uiElementDestroyed) == true }.keys.forEach(forgetArrangement(of:))
                let marked = exchange(&reconciliation.deferredNotifications, with: [:]).merging(noticed) { deferred, arrived in
                    (arrived.isDisjoint(with: menuVisibilityNotifications) ? deferred : deferred.subtracting(menuVisibilityNotifications)).union(arrived)
                }
                let now = (active: instance.isActive, hidden: instance.isHidden)
                let announcements: [InstanceEvent.Change] = announced.withLock { queued in exchange(&queued, with: []) }.map { text, priority in .announced(text: text, priority: priority) }
                let toggled: [(changed: Bool, change: InstanceEvent.Change)] = [
                    (now.active != activation.active, .frontmost(active: now.active)), (now.hidden != activation.hidden, .hidden(hidden: now.hidden))
                ]
                chain(announcements, toggled.filter(\.changed).map(\.change)).forEach(emit)
                _ = (revealing && now.hidden ? instance : nil)?.application.unhide()
                revealing = revealing && !now.hidden && !now.active
                activation = now
                _ = marked.values.first { names in names.contains(.titleChanged) }.map { _ in windowUpdates.continuation.yield() }
                let thread = try DomainError<AutomationReason>.catching(subject: instance.displayName) { try MainThread(of: instance.process) }
                let pending = try DomainError<AutomationReason>.catching { try serial?.pendingEventAge() }
                let asked = [reconciliation.unanswered, sampling?.began].compactMap(\.self).min().map { began in began.duration(to: .now) }
                let held = [.stopped, .traced].contains(thread.state) || pending != nil
                reconciliation.deferredNotifications =
                    switch Result(catching: { () throws(DomainError<AutomationReason>) -> [AXUIElement: Set<NSAccessibility.Notification>] in
                        _ = try (held || (instance.activationPolicy == .prohibited && marked.isEmpty) ? nil : marked).map(reconcile)
                        let trial: Result<Assistance, DomainError<AutomationReason>>? = try
                            (assistance == .undecided && !held && (mode == .active || steps > 0) ? applicationElement.settable(.manualAccessibility) : nil).map { accepts in
                                accepts ? manuallyAccessible(true) : .success(.unmanaged)
                            }
                        assistance =
                            switch trial {
                            case .success(let decided): decided
                            case .failure(let refused) where [.unanswered, .unansweredMayHaveRun, .system(.noSuchProcess)].contains(refused.reason): throw refused
                            case .failure: .unmanaged
                            case nil: assistance
                            }
                        _ = trial?[case: \.failure].map { refused in send(.failure(refused)) }
                        return held ? marked : [:]
                    }) {
                    case .success(let deferred): deferred
                    case .failure(let error) where [.unanswered, .unansweredMayHaveRun].contains(error.reason): marked
                    case .failure(let error): throw error
                    }
                let stalled = pending.map { age in asked.map { elapsed in elapsed < age } ?? true || state.running?.status.is(\.unresponsive) == true } ?? false
                let usage: Result<ResourceUsage.Interval, Errno>? =
                    stalled
                    ? (state.running?.usage?[case: \.success]?.start.map(Result.success) ?? Result { () throws(Errno) in try ResourceUsage(of: instance.process) }).flatMap { start in
                        Result { () throws(Errno) in try ResourceUsage.Interval(since: start) }
                    } : nil
                return activity(.init(unresponsive: stalled ? thread.state : nil, ready: instance.isFinishedLaunching || open.values.contains(where: \.prompting)), usage: usage)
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
        let change: InstanceEvent.Change? =
            switch (state, next) {
            case (.running(let held), .running(let read)) where held.status == read.status: nil
            case (_, .running(let read)): .status(status: read.status)
            case (.exited(let held), .exited(let ended)) where held == ended: nil
            case (_, .exited(let ended)): .exited(termination: ended)
            case (_, .failed): nil
            }
        _ = change.map(emit)
        sampling =
            mode == .active && sampling == nil && next.running?.status.is(\.unresponsive) == true && state.running?.status.is(\.unresponsive) != true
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

    private func manuallyAccessible(_ enabled: Bool) -> Result<Assistance, DomainError<AutomationReason>> {
        switch applicationElement.writeAttribute(.manualAccessibility, value: enabled as CFBoolean) {
        case .success, .attributeUnsupported, .notImplemented: .success(enabled ? .manual : .undecided)
        case let answer: .failure(DomainError<AutomationReason>(answer, subject: "AXManualAccessibility of \(instance.displayName)", process: instance.process))
        }
    }

    private func relinquish() {
        let released = (assistance == .manual ? manuallyAccessible(false) : nil).map { released in
            released.flatMapError { failure in failure.reason == .system(.noSuchProcess) ? .success(.undecided) : .failure(failure) }
        }
        assistance = released?[case: \.success] ?? assistance
        _ = released?[case: \.failure].map { failure in send(.failure(failure)) }
    }

    func shifted() -> Bool {
        let read = applicationElement.attributes([.enhancedUserInterface, .manualAccessibility])
        let assisted: Bool? = read.answer == .success ? read.values.values.contains { value in value.bool == true } : nil
        let changed: Bool = assisted.map { assisted in assisted != (assistance == .manual) } ?? false
        assistance = assisted == true ? .manual : assistance
        return changed
    }

    // --- [QUIT]

    public enum QuitMode: String, Decodable, Sendable {
        case asking, saving, discarding, forcing

        var saveOptions: (quitting: OSType, closing: OSType?)? {
            switch self {
            case .asking: (OSType(kAEAsk), nil)
            case .saving: (OSType(kAEYes), OSType(kAEYes))
            case .discarding: (OSType(kAENo), OSType(kAENo))
            case .forcing: nil
            }
        }
    }

    public func quit(_ mode: QuitMode) async throws(DomainError<AutomationReason>) -> (state: InstanceState, released: DomainError<AutomationReason>?) {
        try requireOpen()
        let options = mode.saveOptions
        let scripted: Installation? = try DomainError<AutomationReason>.catching {
            try options.flatMap { _ in instance.bundleURL }.map { url in try Installation(at: url) }.flatMap { installation in try installation.scriptable ? installation : nil }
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
        let (pid, subject) = (instance.process.pid, "quit of \(instance.displayName)")
        let hold = try await foregroundGrant.holding(excluding: { application in application.processIdentifier == pid }) { () async throws(DomainError<AutomationReason>) -> InstanceState in
            let stream = messages()
            let declines = live.stream()
            quitSent = true
            defer { quitSent = false }
            return switch (mode, open.values.first(where: \.prompting)) {
            case (.asking, _?), (.saving, _?), (.discarding, _?): state
            case (.forcing, _), (_, nil):
                try await Task.race(
                    { () async throws(DomainError<AutomationReason>) -> InstanceState in
                        let settled = await stream.reductions((state: InstanceState?.none, prompted: false)) { watch, message in
                            (message.state, watch.prompted || message.event?.change.is(\.prompting) == true)
                        }.first { watch in
                            switch (watch.state, mode) {
                            case (.exited(let termination), _): !termination.reportPending
                            case (.failed, _): true
                            case (.running, .asking), (.running, .saving), (.running, .discarding): watch.prompted
                            case (.running, .forcing), (nil, _): false
                            }
                        }
                        return switch settled?.state {
                        case .failed(let failure): throw failure
                        case let state?: state
                        case nil: await self.state
                        }
                    },
                    until: { [instance] () async -> Result<InstanceState, DomainError<AutomationReason>>? in
                        let deliver = {
                            (eventClass: AEEventClass, eventID: AEEventID, parameters: sending [(AEKeyword, NSAppleEventDescriptor)]) async -> Result<Void, DomainError<AppleEventReason>> in
                            let event = NSAppleEventDescriptor.event(class: eventClass, id: eventID, target: NSAppleEventDescriptor(processIdentifier: pid), parameters: parameters)
                            do throws(DomainError<AppleEventReason>) { return .success(try await NSAppleEventDescriptor.send(event, reading: { _ in })) } catch { return .failure(error) }
                        }
                        let kill = { (signal: Int32) -> DomainError<AutomationReason>? in
                            Result { () throws(DomainError<ProcessReason>) in try instance.process.signal(signal) }.error.flatMap { error in
                                error.reason == .system(.noSuchProcess) ? nil : DomainError<AutomationReason>(subject: subject, reason: .process(error))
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
                        return switch (refusal, asked) {
                        case (let refusal?, _): .failure(refusal)
                        case (nil, .success): await declines.compactMap(\.state).first { state in state.running.map { activity in !activity.prompting } == true }.map(Result.success)
                        case (nil, nil), (nil, .failure): nil
                        }
                    })
            }
        }
        return (try hold.value.get(), hold.released)
    }
}
