package import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
package import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Desktop
package import Diagnostics
internal import Encoding
package import Errors
internal import Files
package import Foundation
package import OrderedCollections
package import Processes
internal import Synchronization
internal import System
internal import WindowServer

// --- [SERVICES] ------------------------------------------------------------------------

package actor SessionRegistry {
    // --- [TYPES]

    struct Notice: Sendable {
        let notification: WindowNotification
        let window: CGWindowID?
        let owner: pid_t?
    }

    package struct DiagnosticsReport: Encodable, Sendable {
        let reports: [CrashReport]
        let samples: [URL]
        let logs: [LogLine]
        let unified: EncodedResult<[LogEntry]>
        let unreadable: [EncodedError]
    }

    package struct Update: Sendable {
        let instance: RunningApplication
        let message: ApplicationSession.Message?
        let language: Locale.Language
    }

    package struct TrackedState: Equatable, Sendable {
        package var state: InstanceState
        package let language: Locale.Language?
    }

    private struct HeldSession: Sendable {
        let session: ApplicationSession
        let startup: Task<Void, Never>
    }

    private enum InventoryTrigger: Sendable {
        case recount
        case relist
    }

    private enum Change: Sendable {
        case listed(Result<OrderedDictionary<RunningApplication, InstanceState>, DomainError<AutomationReason>>)
        case watched(instance: RunningApplication, state: TrackedState)
        case released(RunningApplication)
    }

    // --- [CONSTANTS]

    private static let geometryNotifications: Set<WindowNotification> = [.moved, .resized, .addedToSpace, .removedFromSpace]
    private static let structuralNotifications: Set<WindowNotification> = [
        .created, .destroyed, .shown, .hidden, .activeSpaceChanged, .appUnresponsive, .appResponsive,
    ]

    // --- [STATE]

    private var held: [ProcessInstance: HeldSession] = [:]
    private var finished = false
    private var reporting: Task<Void, Never>?
    private let followers = Broadcast<ApplicationSession>()
    private let serverConnection: Result<ServerConnection, DomainError<AutomationReason>>
    private let tables: URL
    private let policy: SessionPolicy
    nonisolated let foregroundGrant: ForegroundGrant
    private let staleTableRemoval: DomainError<AutomationReason>?

    // --- [INITIALIZATION]

    package init(stateDirectory: URL, foregroundGrant: ForegroundGrant, policy: SessionPolicy = SessionPolicy()) {
        self.foregroundGrant = foregroundGrant
        self.policy = policy
        serverConnection = Result { () throws(DomainError<AutomationReason>) in
            let timed: AXError = AXUIElementCreateSystemWide().setMessagingTimeout(Float(policy.messagingTimeout / .seconds(1)))
            guard timed == .success else {
                throw DomainError<AutomationReason>(timed, subject: "system-wide AX messaging timeout", process: nil)
            }
            return try DomainError<AutomationReason>.mapping(ServerConnection())
        }
        let tables = stateDirectory.appending(component: "locators", directoryHint: .isDirectory)
        self.tables = tables
        staleTableRemoval =
            switch Result(catching: { () throws -> Void in
                let entries: [URL] =
                    try tables.ifPresent { () throws -> [URL] in
                        try FileManager.default.contentsOfDirectory(at: tables, includingPropertiesForKeys: nil)
                    } ?? []
                for table in entries where ProcessInstance(rawValue: table.lastPathComponent)?.hasExited != false {
                    try FileManager.default.removeItem(at: table)
                }
            }) {
                case .success:
                    nil
                case .failure(let error):
                    DomainError<AutomationReason>(subject: tables.path(percentEncoded: false), cause: error)
            }
    }

    // --- [NOTICES]

    nonisolated func notices(of notifications: Set<WindowNotification>, from owner: pid_t? = nil) -> AsyncStream<Result<Notice, DomainError<AutomationReason>>> {
        let connection: ServerConnection
        switch serverConnection {
            case .success(let active): connection = active
            case .failure(let failure):
                return AsyncStream { continuation in
                    continuation.yield(.failure(failure))
                    continuation.finish()
                }
        }
        let slsKinds = Set(notifications.compactMap(\.serverNotification))
        let isWindowed = !notifications.isDisjoint(with: WindowNotification.windowed)
        let catalog = WindowCatalog(connection: connection)
        let (stream, continuation) = AsyncStream<Result<Notice, DomainError<AutomationReason>>>.makeStream()
        let watcher = Task {
            let initial = isWindowed ? catalog.allWindows(options: []).filter { record in owner.map { expected in expected == record.ownerPID } ?? true } : []
            var known = Dictionary(initial.map { record in (record.id, record.ownerPID) }) { _, latest in latest }
            if isWindowed { connection.addObservedWindows(known.keys) }
            defer { continuation.finish() }
            do {
                let events = try connection.notifications(for: slsKinds)
                for try await event in events {
                    guard let parsed = WindowNotification.parse(event), notifications.contains(parsed.notification) else { continue }
                    switch (parsed.window, parsed.owner, owner) {
                        case (let window?, _, let expected):
                            let windowOwner =
                                parsed.notification == .created
                                ? catalog.window(id: window)?.ownerPID
                                : known[window] ?? catalog.window(id: window)?.ownerPID
                            guard expected == nil || windowOwner == expected else { continue }
                            switch parsed.notification {
                                case .created:
                                    known[window] = windowOwner
                                    connection.addObservedWindows([window])
                                case .destroyed:
                                    known[window] = nil
                                    connection.removeObservedWindows([window])
                                default:
                                    known[window] = windowOwner
                            }
                            continuation.yield(.success(Notice(notification: parsed.notification, window: window, owner: windowOwner)))
                        case (nil, let eventOwner?, let expected?) where eventOwner == expected:
                            continuation.yield(.success(Notice(notification: parsed.notification, window: nil, owner: eventOwner)))
                        case (nil, let eventOwner?, nil):
                            continuation.yield(.success(Notice(notification: parsed.notification, window: nil, owner: eventOwner)))
                        case (nil, _?, _?):
                            continue
                        case (nil, nil, _):
                            continuation.yield(.success(Notice(notification: parsed.notification, window: nil, owner: nil)))
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                continuation.yield(.failure(DomainError<AutomationReason>(subject: "WindowServer notifications", cause: error)))
            }
        }
        continuation.onTermination = { _ in watcher.cancel() }
        return stream
    }

    // --- [SESSIONS]

    func instance(_ process: ProcessInstance, matching: @Sendable () -> NSPredicate) throws(DomainError<AutomationReason>) -> RunningApplication {
        let lookup: Result<RunningApplication?, DomainError<AutomationReason>> =
            if let session = held[process] {
                .success(session.session.instance)
            } else {
                Result { () throws(DomainError<ApplicationReason>) -> RunningApplication? in
                    try RunningApplication.all { application in application.processIdentifier == process.pid }.first
                }
                .mapError(DomainError<AutomationReason>.init)
            }
        let running: RunningApplication? =
            switch lookup {
                case .success(let found): found
                case .failure(let error) where error.reason == .system(.noSuchProcess): nil
                case .failure(let error): throw error
            }
        guard let found = running, found.process == process, !found.isTerminated else {
            throw DomainError<AutomationReason>(subject: "process \(process.pid)", reason: .absent)
        }
        guard matching().evaluate(with: found.application) else {
            throw DomainError<AutomationReason>(subject: found.displayName, reason: .outsideClaim)
        }
        return found
    }

    func session(for instance: RunningApplication) async throws(DomainError<AutomationReason>) -> ApplicationSession {
        guard !finished else { throw DomainError<AutomationReason>(subject: instance.displayName, reason: .cancelled) }
        let entry: HeldSession
        if let active = held[instance.process] {
            entry = active
        } else {
            let started = ApplicationSession(instance, connection: try serverConnection.get(), tables: tables, policy: policy, foregroundGrant: foregroundGrant)
            let windowed = Set(WindowNotification.allCases).subtracting([.secureInputEnabled, .secureInputDisabled])
            let startup = Task { [self] in
                await started.start(windows: notices(of: windowed, from: instance.process.pid)) { [weak registry = self] in
                    await registry?.remove(instance.process, started)
                }
                if held[instance.process]?.session === started {
                    followers.yield(started)
                    if reporting == nil {
                        reporting = Task { await self.report() }
                    }
                }
            }
            let created = HeldSession(session: started, startup: startup)
            held[instance.process] = created
            entry = created
        }
        await entry.startup.value
        guard !finished, held[instance.process]?.session === entry.session else {
            throw DomainError<AutomationReason>(subject: instance.displayName, reason: .cancelled)
        }
        return entry.session
    }

    package func resolve(_ process: ProcessInstance, matching: @Sendable () -> NSPredicate) async throws(DomainError<AutomationReason>) -> ApplicationSession {
        try await session(for: instance(process, matching: matching))
    }

    package func finish() async {
        finished = true
        let reportTask = exchange(&reporting, with: nil)
        reportTask?.cancel()
        followers.finish()
        let active = Array(held.values)
        held.removeAll()
        await withDiscardingTaskGroup { group in
            for entry in active {
                group.addTask {
                    await entry.startup.value
                    await entry.session.finish()
                }
            }
        }
        await reportTask?.value
    }

    package func release(_ process: ProcessInstance) async {
        guard let entry = held.removeValue(forKey: process) else { return }
        await entry.startup.value
        await entry.session.finish()
    }

    private func remove(_ process: ProcessInstance, _ session: ApplicationSession) {
        if held[process]?.session === session { held[process] = nil }
    }

    private func sessions() -> some AsyncSequence<ApplicationSession, Never> & Sendable {
        chain(
            Array(held.values).async.map { entry in
                await entry.startup.value
                return entry.session
            },
            followers.stream(),
        )
    }

    // --- [DIAGNOSTICS]

    package nonisolated func diagnostics(
        application: (url: URL, instance: ProcessInstance?)?,
        folders: [LogLine.Folder],
        since: Duration?,
        limit: Int,
        find: String?,
        matching: @escaping @Sendable () -> NSPredicate,
    ) async throws(DomainError<AutomationReason>) -> DiagnosticsReport {
        let predicate = matching()
        let running: RunningApplication? = if let process = application?.instance { try await instance(process, matching: matching) } else { nil }
        let bundle: Bundle? =
            switch (running, application) {
                case (nil, let app?):
                    switch Result(catching: { () throws(DomainError<ApplicationReason>) in try Installation(at: app.url, matching: predicate).url }) {
                        case .success(let url): Bundle(url: url)
                        case .failure(let error): throw DomainError<AutomationReason>(error)
                    }
                case (nil, nil):
                    Bundle.main
                case (.some, _):
                    nil
            }
        let owns: (CrashReport) -> Bool =
            switch (running?.process, bundle) {
                case (.some(let process), _): { report in report.isWritten(by: process) }
                case (.none, .some(let bundle)): { report in report.isWritten(by: bundle) }
                case (.none, .none): { _ in false }
            }
        let earliest = [since.map { since in Date.now.addingTimeInterval(-(since / .seconds(1))) }, running?.launchDate].compactMap(\.self).max()
        let reports = CrashReport.reports(since: earliest ?? .distantPast, limit: limit, where: owns)
        let (samples, unsampled): ([URL], [DomainError<DiagnosticReason>]) =
            switch Result(catching: { () throws(DomainError<DiagnosticReason>) -> [URL] in
                guard let running else { return [] }
                return try ProcessSampler.samples(of: running.process, since: earliest ?? .distantPast)
            }) {
                case .success(let found): (Array(found.prefix(limit)), [])
                case .failure(let failure): ([], [failure])
            }
        let logs = LogLine.newest(in: folders, since: earliest, limit: limit) { line in find.map { text in line.text.localizedCaseInsensitiveContains(text) } ?? true }
        let unified = await Result { () async throws(any Error) -> [LogEntry] in
            let source: LogEntry.Source =
                switch (running?.process, application, bundle?.executableURL) {
                    case (let process?, _, _): .process(process)
                    case (nil, nil, _): try .process(ProcessInstance.current())
                    case (nil, _?, let executable?): .executable(executable)
                    case (nil, let application?, nil): throw DomainError<AutomationReason>(subject: application.url.path(percentEncoded: false), reason: .absent)
                }
            return try await LogEntry.history(of: source, since: earliest ?? .distantPast, limit: limit, containing: find)
        }
        let unreadable: [[any ModuleError]] = [reports.failures, logs.failures, unsampled]
        return DiagnosticsReport(
            reports: reports.reports,
            samples: samples,
            logs: logs.lines,
            unified: EncodedResult(unified),
            unreadable: unreadable.flatMap(\.self).map { error in EncodedError(error: error, search: .nest) },
        )
    }

    private func report() async {
        let began: Date = .now
        for await found in CrashReport.written(since: began) {
            await deliver(found)
        }
    }

    private func deliver(_ found: Result<CrashReport, DomainError<DiagnosticReason>>) async {
        let reached: [ApplicationSession] = held.filter { process, _ in
            switch found {
                case .success(let report): report.isWritten(by: process)
                case .failure: true
            }
        }.values.map(\.session)
        for session in reached {
            await session.report(found)
        }
    }

    // --- [STREAMS]

    package nonisolated func updates(for matching: @escaping @Sendable (NSRunningApplication) -> Bool) -> some AsyncSequence<Update, Never> & Sendable {
        let (output, delivery) = AsyncStream<Update>.makeStream()
        let following = Task {
            await withDiscardingTaskGroup { group in
                let followed = Mutex<[ProcessInstance: ObjectIdentifier]>([:])
                for await session in await self.sessions() {
                    guard matching(session.instance.application) else { continue }
                    let process = session.instance.process
                    let identity = ObjectIdentifier(session)
                    let fresh = followed.withLock { active in
                        guard active[process] != identity else { return false }
                        active[process] = identity
                        return true
                    }
                    guard fresh else { continue }
                    group.addTask {
                        let language = await session.language
                        let messages = await session.messages().map(Optional.some)
                        for await message in chain(messages, [nil].async) {
                            guard followed.withLock({ active in active[process] == identity }) else { break }
                            delivery.yield(Update(instance: session.instance, message: message, language: language))
                        }
                        followed.withLock { active in
                            if active[process] == identity { active[process] = nil }
                        }
                    }
                }
            }
            delivery.finish()
        }
        delivery.onTermination = { _ in following.cancel() }
        return output
    }

    package nonisolated func states(
        of matching: @escaping @Sendable (NSRunningApplication) -> Bool,
        following updates: some AsyncSequence<Update, Never> & Sendable,
    ) -> some AsyncSequence<Result<OrderedDictionary<RunningApplication, TrackedState>, DomainError<AutomationReason>>, Never> & Sendable {
        let (output, delivery) = AsyncStream<Result<OrderedDictionary<RunningApplication, TrackedState>, DomainError<AutomationReason>>>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (recounts, recount) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (relists, relist) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (geometryEvents, geometryEvent) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (noticeFailures, noticeFailure) = AsyncStream<DomainError<AutomationReason>>.makeStream()
        let workspace = NSWorkspace.shared
        let workspaceCenter = workspace.notificationCenter
        let observations: [NotificationCenter.ObservationToken] = [
            workspaceCenter.addObserver(of: workspace, for: NSWorkspace.WillLaunchApplicationMessage.self) { _ in recount.yield() },
            workspaceCenter.addObserver(of: workspace, for: NSWorkspace.DidLaunchApplicationMessage.self) { _ in recount.yield() },
            workspaceCenter.addObserver(of: workspace, for: NSWorkspace.DidTerminateApplicationMessage.self) { _ in recount.yield() },
            workspaceCenter.addObserver(of: workspace, for: NSWorkspace.DidActivateApplicationMessage.self) { _ in relist.yield() },
            workspaceCenter.addObserver(of: workspace, for: NSWorkspace.DidDeactivateApplicationMessage.self) { _ in relist.yield() },
        ]
        recount.yield()
        let windowed = notices(of: Self.structuralNotifications.union(Self.geometryNotifications))
        let relisting = Task {
            for await delivered in windowed {
                switch delivered {
                    case .success(let notice) where Self.geometryNotifications.contains(notice.notification):
                        geometryEvent.yield()
                    case .success:
                        relist.yield()
                    case .failure(let failure):
                        noticeFailure.yield(failure)
                }
            }
        }
        let debouncedGeometry = Task {
            for await _ in geometryEvents.debounce(for: policy.geometryDebounce) {
                relist.yield()
            }
        }
        let catalogResult = serverConnection.map(WindowCatalog.init(connection:))
        let bars = catalogResult.flatMap { catalog in
            Result { () throws(DomainError<AutomationReason>) in
                try InstanceState.Activity.statusBars(in: InstanceState.Window.all(.optionAll, catalog: catalog))
            }
        }
        let hosts: [Result<AXObserverSession, DomainError<AutomationReason>>] = Set((bars[case: \.success] ?? []).map(\.owner)).map { host in
            Result { () throws(DomainError<AutomationReason>) in
                let observer = try DomainError<AutomationReason>.mapping(AXObserverSession(pid: host) { _, _, _ in recount.yield() })
                let application = AXUIElement.application(for: host)
                let refused: AXError? = [NSAccessibility.Notification.layoutChanged, .uiElementDestroyed]
                    .map { name in observer.addNotification(name, for: application) }
                    .first { answer in answer != .success }
                if let refused {
                    let hostName = ServerConnection.processDisplayName(of: host) ?? "menu bar"
                    throw DomainError<AutomationReason>(refused, subject: "status item notifications of \(hostName)", process: host)
                }
                return observer
            }
        }
        let activeObservers: [AXObserverSession] = hosts.compactMap { host in host[case: \.success] }
        let refused: [DomainError<AutomationReason>] = hosts.compactMap { host in host[case: \.failure] } + [bars[case: \.failure], staleTableRemoval].compactMap(\.self)
        let refusals = refused.map(Result<InventoryTrigger, DomainError<AutomationReason>>.failure).async
        let recounted = chain(refusals, recounts.map { () -> Result<InventoryTrigger, DomainError<AutomationReason>> in .success(.recount) })
        let triggers = merge(
            recounted,
            relists.map { () -> Result<InventoryTrigger, DomainError<AutomationReason>> in .success(.relist) },
            noticeFailures.map(Result<InventoryTrigger, DomainError<AutomationReason>>.failure),
        )
        let counted: (counts: Result<[pid_t: Int], DomainError<AutomationReason>>, change: Change) = (.success([:]), .listed(.success([:])))
        let listed = triggers.reductions(into: counted) { held, trigger in
            guard case .success(let event) = trigger else {
                held.change = .listed(trigger.map { _ in [:] })
                return
            }
            let listing = catalogResult.flatMap { catalog in
                Result { () throws(DomainError<AutomationReason>) in
                    try InstanceState.Window.all(.optionAll, catalog: catalog)
                }
            }
            if case .recount = event {
                held.counts = Result { () throws(DomainError<AutomationReason>) in
                    try InstanceState.Activity.statusItems(hostedIn: listing.get())
                }
            }
            let counts: Result<[pid_t: Int], DomainError<AutomationReason>> = held.counts
            let running: Result<(instances: [RunningApplication], windows: [pid_t: [InstanceState.Window]]), DomainError<AutomationReason>> = Result { () throws(DomainError<AutomationReason>) in
                let instances: [RunningApplication] =
                    switch Result(catching: { () throws(DomainError<ApplicationReason>) in
                        try RunningApplication.all { application in application.activationPolicy != .prohibited && matching(application) }
                    }) {
                        case .success(let apps): apps
                        case .failure(let error): throw DomainError<AutomationReason>(error)
                    }
                let windows: [InstanceState.Window] = try listing.get()
                return (instances, Dictionary(grouping: windows, by: \.owner))
            }
            held.change = .listed(
                running.map { listed in
                    OrderedDictionary(
                        uniqueKeysWithValues: listed.instances.map { instance in
                            let read = Result { () throws(DomainError<AutomationReason>) -> InstanceState.Activity in
                                let serial: ProcessSerial? = ProcessSerial(process: instance.process.pid)
                                let pending: Duration? = try DomainError<AutomationReason>.mapping(serial?.pendingEventAge())
                                let thread: MainThread.Status? =
                                    switch Result(catching: { () throws(Errno) -> MainThread.Status? in
                                        try pending.map { _ throws(Errno) -> MainThread.Status in try MainThread(of: instance.process).state }
                                    }) {
                                        case .success(let status): status
                                        case .failure(let error): throw DomainError<AutomationReason>(subject: instance.displayName, reason: .system(error))
                                    }
                                let status: InstanceState.Activity.Status =
                                    switch (thread, instance.isFinishedLaunching) {
                                        case (let thread?, _): .unresponsive(thread: thread)
                                        case (nil, true): .responding
                                        case (nil, false): .launching
                                    }
                                return InstanceState.Activity(
                                    status: status,
                                    active: instance.isActive,
                                    windows: listed.windows[instance.process.pid] ?? [],
                                    usage: nil,
                                    statusItems: counts.map { counts in counts[instance.process.pid, default: 0] },
                                )
                            }
                            let state: InstanceState =
                                switch read {
                                    case .success(let activity): .running(activity)
                                    case .failure(let failure): .failed(failure: failure)
                                }
                            return (instance, state)
                        }
                    )
                }
            )
        }
        .map(\.change)
        let activeUpdates = updates.compactMap { update -> Change? in
            guard let message = update.message else { return .released(update.instance) }
            return message[case: \.state].map { state in .watched(instance: update.instance, state: TrackedState(state: state, language: update.language)) }
        }
        let seed: (listed: Result<OrderedDictionary<RunningApplication, InstanceState>, DomainError<AutomationReason>>, watched: OrderedDictionary<RunningApplication, TrackedState>) = (
            .success([:]), [:],
        )
        let held = merge(listed, activeUpdates).reductions(into: seed) { held, change in
            switch change {
                case .listed(let listing):
                    held.listed = listing
                    if case .success(let items) = listing {
                        held.watched.removeAll { instance, watched in watched.state.is(\.exited) && items[instance] == nil }
                    }
                case .watched(let instance, let state):
                    held.watched[instance] = state
                case .released(let instance) where held.watched[instance]?.state.is(\.exited) == false:
                    held.watched[instance] = nil
                case .released:
                    break
            }
        }
        let projected = held.map { held in
            held.listed.map { listing in
                listing.mapValues { state in TrackedState(state: state, language: nil) }
                    .merging(held.watched) { listed, watched in
                        guard case .running(var activity) = watched.state else { return watched }
                        if case .running(let listedActivity) = listed.state {
                            activity.statusItems = listedActivity.statusItems
                        }
                        return TrackedState(state: .running(activity), language: watched.language)
                    }
            }
        }
        .removeDuplicates()
        let runner = Task {
            for await state in projected {
                delivery.yield(state)
            }
            delivery.finish()
        }
        delivery.onTermination = { _ in
            _ = activeObservers
            for token in observations { NSWorkspace.shared.notificationCenter.removeObserver(token) }
            relisting.cancel()
            debouncedGeometry.cancel()
            runner.cancel()
            recount.finish()
            relist.finish()
            geometryEvent.finish()
            noticeFailure.finish()
        }
        return output
    }

    package nonisolated func reports(
        from updates: some AsyncSequence<Update, Never> & Sendable
    ) -> some AsyncSequence<(events: [Result<InstanceEvent, DomainError<AutomationReason>>], observations: [ApplicationSession.SessionSnapshot]), Never> & Sendable {
        let held = Mutex<[ApplicationSession.Message]>([])
        let (pulls, pull) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let holding = Task {
            for await update in updates {
                guard let message = update.message, !message.is(\.state) else { continue }
                held.withLock { held in
                    if let snapshot = message[case: \.observation] {
                        held.removeAll { prior in
                            prior[case: \.observation].map { prior in (prior.instance, prior.observation.container) == (snapshot.instance, snapshot.observation.container) } ?? false
                        }
                    }
                    held.append(message)
                }
                pull.yield()
            }
            pull.finish()
        }
        pull.onTermination = { _ in holding.cancel() }
        return pulls.map { _ in held.withLock { held in exchange(&held, with: []) } }.filter { batch in !batch.isEmpty }.map { batch in
            let events: [Result<InstanceEvent, DomainError<AutomationReason>>] = batch.compactMap { message in
                switch message {
                    case .event(let event): .success(event)
                    case .failure(let failure): .failure(failure)
                    case .state, .observation: nil
                }
            }
            return (events: events, observations: batch.compactMap { message in message[case: \.observation] })
        }
    }
}

extension LoginSession {
    package static func changes(from sessions: SessionRegistry) -> some AsyncSequence<Result<Self, DomainError<AutomationReason>>, Never> & Sendable {
        let secureNotices: Set<WindowNotification> = [.secureInputEnabled, .secureInputDisabled]
        let secureInput: AsyncStream<Result<SessionRegistry.Notice, DomainError<AutomationReason>>> = sessions.notices(of: secureNotices)
        let sessionChanges = Self.changes().map { session in Result<Self, DomainError<AutomationReason>>.success(session) }
        let secureChanges = secureInput.map { delivered in delivered.map { _ in Self.current() } }
        return merge(sessionChanges, secureChanges)
    }

    package static func require(_ subject: String) throws(DomainError<AutomationReason>) {
        let reason: AutomationReason? =
            switch Self.current().availability {
                case .notOnConsole: .notOnConsole
                case .screenLocked: .screenLocked
                case .displayAsleep: .displayAsleep
                case .available: nil
            }
        if let reason {
            throw DomainError<AutomationReason>(subject: subject, reason: reason)
        }
    }
}
