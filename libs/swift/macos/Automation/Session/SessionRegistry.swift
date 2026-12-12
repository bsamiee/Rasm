internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Algorithms
internal import AppleEvents
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Desktop
internal import Diagnostics
internal import Encoding
internal import Errors
internal import Files
internal import Foundation
internal import OrderedCollections
internal import Privacy
internal import Processes
internal import Synchronization
internal import System
internal import WindowServer

// --- [SERVICES] ------------------------------------------------------------------------

struct ScriptingDictionaries: Sendable {
    private let cache = DictionaryCache()
    let cachedDefinition: @Sendable (Installation) -> URL?

    func dictionary(of installation: Installation) async throws(DomainError<AutomationReason>) -> ScriptingDictionary {
        try await DomainError<AutomationReason>.catching(subject: installation.name) {
            try await cache.dictionary(
                for: (
                    url: installation.url, identifier: installation.identifier, build: installation.build, executableName: installation.executableName,
                    scriptingDefinitionFile: installation.scriptingDefinitionFile, isDynamic: installation.scriptingDefinitionIsDynamic
                ), running: Set(RunningApplication.all(matching: installation.runs).map(\.process)), fallbackDefinition: cachedDefinition(installation))
        }
    }
}

actor SessionRegistry {
    // --- [TYPES]

    struct DiagnosticsReport: Encodable, Sendable {
        let reports: [CrashReport]
        let samples: [URL]
        let logs: [LogLine]
        let unified: EncodedResult<[LogEntry]>
        let unreadable: [EncodedError]
    }

    struct TrackedState: Equatable, Sendable {
        let state: InstanceState
        let language: Locale.Language?
    }

    private enum Change: Sendable {
        case recount, relist
        case refused(DomainError<AutomationReason>)
        case watched(RunningApplication, TrackedState)
        case released(RunningApplication)
    }

    private struct Inventory: Sendable {
        var counts: Result<[pid_t: Int], DomainError<AutomationReason>> = .success([:])
        var listed: Result<OrderedDictionary<RunningApplication, InstanceState>, DomainError<AutomationReason>> = .success([:])
        var watched: OrderedDictionary<RunningApplication, TrackedState> = [:]

        var tracked: Result<OrderedDictionary<RunningApplication, TrackedState>, DomainError<AutomationReason>> {
            listed.map { listed in
                listed.mapValues { state in TrackedState(state: state, language: nil) }.merging(watched) { inventoried, followed in
                    switch (inventoried.state, followed.state) {
                    case (.running(let counted), .running(let activity)):
                        TrackedState(
                            state: .running(
                                InstanceState.Activity(status: activity.status, active: activity.active, windows: activity.windows, usage: activity.usage, statusItems: counted.statusItems)),
                            language: followed.language)
                    case (.running, .failed), (.running, .exited), (.failed, _), (.exited, _): followed
                    }
                }
            }
        }

        mutating func list(_ windows: Result<[InstanceState.Window], DomainError<AutomationReason>>, matching: (NSRunningApplication) -> Bool) {
            listed = windows.flatMap { windows in
                Result { () throws(DomainError<AutomationReason>) in
                    let owned = Dictionary(grouping: windows, by: \.owner)
                    let instances = try DomainError<AutomationReason>.catching { try RunningApplication.all { application in application.activationPolicy != .prohibited && matching(application) } }
                    return OrderedDictionary(
                        uniqueKeysWithValues: instances.map { instance in
                            let activity = Result { () throws(DomainError<AutomationReason>) -> InstanceState.Activity in
                                let thread = try DomainError<AutomationReason>.catching(subject: instance.displayName) {
                                    try ProcessSerial(process: instance.process.pid)?.pendingEventAge().map { _ in try MainThread(of: instance.process).state }
                                }
                                return InstanceState.Activity(
                                    status: .init(unresponsive: thread, ready: instance.isFinishedLaunching), active: instance.isActive, windows: owned[instance.process.pid] ?? [], usage: nil,
                                    statusItems: counts.map { counts in counts[instance.process.pid, default: 0] })
                            }
                            let state: InstanceState =
                                switch activity {
                                case .success(let activity): .running(activity)
                                case .failure(let failure): .failed(failure: failure)
                                }
                            return (instance, state)
                        })
                }
            }
            let present = listed[case: \.success]
            watched.removeAll { instance, tracked in tracked.state.is(\.exited) && present.map { present in present[instance] == nil } == true }
        }
    }

    // --- [CONSTANTS]

    private static let structural: Set<WindowNotification> = [.created, .destroyed, .shown, .hidden, .activeSpaceChanged, .appUnresponsive, .appResponsive]
    private static let geometry: Set<WindowNotification> = [.moved, .resized, .addedToSpace, .removedFromSpace]
    fileprivate static let secureInput: Set<WindowNotification> = [.secureInputEnabled, .secureInputDisabled]

    // --- [STATE]

    private var held: [ProcessInstance: (session: ApplicationSession, startup: Task<Void, Never>)]? = [:]
    private let followers = Broadcast<ApplicationSession>()
    private let connection: Result<ServerConnection, DomainError<AutomationReason>>
    private let tables: URL
    private let policy: SessionPolicy
    nonisolated let foregroundGrant: ForegroundGrant
    nonisolated let dictionaries: ScriptingDictionaries
    private let refused: [DomainError<AutomationReason>]

    // --- [LIFECYCLE]

    private init(
        connection: Result<ServerConnection, DomainError<AutomationReason>>, tables: URL, foregroundGrant: ForegroundGrant, dictionaries: ScriptingDictionaries, policy: SessionPolicy,
        refused: [DomainError<AutomationReason>]
    ) { (self.connection, self.tables, self.foregroundGrant, self.dictionaries, self.policy, self.refused) = (connection, tables, foregroundGrant, dictionaries, policy, refused) }

    static func withSessions<Value, Failure: Error>(
        policy: SessionPolicy = SessionPolicy(), cachedDefinition: @escaping @Sendable (Installation) -> URL?, _ body: (SessionRegistry) async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let tables = AppIdentity.current.state.appending(component: "locators", directoryHint: .isDirectory)
        let grant = ForegroundGrant(stateDirectory: FilePath(URL.temporaryDirectory.path(percentEncoded: false)))
        let missing = await Permission.request([.accessibility, .screenCapture]).map { permission in DomainError<AutomationReason>(subject: permission.subject, reason: .privacy(permission)) }
        let stale = Result { () throws(DomainError<AutomationReason>) in
            try DomainError<AutomationReason>.catching(subject: tables.path(percentEncoded: false)) {
                try (tables.ifPresent { try FileManager.default.contentsOfDirectory(at: tables, includingPropertiesForKeys: nil) } ?? []).filter { table in
                    ProcessInstance(rawValue: table.lastPathComponent)?.hasExited != false
                }.forEach(FileManager.default.removeItem(at:))
            }
        }
        let registry = SessionRegistry(
            connection: Result { () throws(DomainError<AutomationReason>) -> ServerConnection in
                switch AXUIElementCreateSystemWide().setMessagingTimeout(Float(policy.messagingTimeout / .seconds(1))) {
                case .success: try DomainError<AutomationReason>.catching { try ServerConnection() }
                case let refused: throw DomainError<AutomationReason>(refused, subject: "system-wide AX messaging timeout", process: nil)
                }
            }, tables: tables, foregroundGrant: grant, dictionaries: ScriptingDictionaries(cachedDefinition: cachedDefinition), policy: policy,
            refused: missing + [stale, grant.recover()].compactMap(\.error))
        async let _ = registry.report()
        let outcome = await Result { () async throws(Failure) in try await body(registry) }
        await withTaskCancellationShield { await registry.finish() }
        return try outcome.get()
    }

    private func finish() async {
        followers.finish()
        await end(held.take().map { held in Array(held.values) } ?? [])
    }

    // --- [NOTICES]

    nonisolated func notices(
        of notifications: Set<WindowNotification>, from owner: pid_t? = nil,
        bufferingPolicy: AsyncStream<Result<WindowNotification, DomainError<AutomationReason>>>.Continuation.BufferingPolicy = .unbounded
    ) -> AsyncStream<Result<WindowNotification, DomainError<AutomationReason>>> {
        let (notices, continuation) = AsyncStream<Result<WindowNotification, DomainError<AutomationReason>>>.makeStream(bufferingPolicy: bufferingPolicy)
        let watcher = Task {
            let watched = await Result { () async throws(DomainError<AutomationReason>) in
                let connection = try self.connection.get()
                let catalog = WindowCatalog(connection: connection)
                let listed = notifications.isDisjoint(with: WindowNotification.windowed) ? [] : catalog.allWindows(options: [])
                let observing: [WindowNotification: ([CGWindowID]) -> Void] = [.created: connection.addObservedWindows, .destroyed: connection.removeObservedWindows]
                connection.addObservedWindows(listed.filter { record in owner.map { owner in owner == record.ownerPID } ?? true }.map(\.id))
                let events = try DomainError<AutomationReason>.catching { try connection.notifications(for: Set(notifications.compactMap(\.serverNotification))) }
                _ = try await DomainError<AutomationReason>.catching(subject: "WindowServer notifications") {
                    try await events.compactMap(WindowNotification.parse).filter { parsed in notifications.contains(parsed.notification) }.reduce(into: listed.keyed(by: \.id).mapValues(\.ownerPID)) {
                        owners, parsed in
                        let found: pid_t? =
                            switch (owner, parsed.notification, parsed.window) {
                            case (nil, _, _): nil
                            case (_?, .created, let window?): catalog.window(id: window)?.ownerPID
                            case (_?, _, let window?): owners[window] ?? catalog.window(id: window)?.ownerPID
                            case (_?, _, nil): parsed.owner
                            }
                        let notice: WindowNotification? =
                            switch (owner, found, parsed.window) {
                            case (nil, _, _), (_?, nil, nil): parsed.notification
                            case (let expected?, let resolved?, _) where resolved == expected: parsed.notification
                            case (_?, _?, _), (_?, nil, _?): nil
                            }
                        _ = parsed.window.map { window in owners[window] = parsed.notification == .destroyed ? nil : found }
                        _ = notice.map { notice in
                            observing[notice]?([parsed.window].compactMap(\.self))
                            continuation.yield(.success(notice))
                        }
                    }
                }
            }
            _ = watched.error.map { failure in continuation.yield(.failure(failure)) }
            continuation.finish()
        }
        continuation.onTermination = { _ in watcher.cancel() }
        return notices
    }

    // --- [SESSIONS]

    func session(for instance: RunningApplication) async throws(DomainError<AutomationReason>) -> ApplicationSession {
        let entry: (session: ApplicationSession, startup: Task<Void, Never>) =
            switch held.map({ active in active[instance.process] }) {
            case let entry??: entry
            case .some(nil): try start(instance)
            case nil: throw DomainError<AutomationReason>(subject: instance.displayName, reason: .cancelled)
            }
        await entry.startup.value
        return switch standing(entry.session) {
        case let session?: session
        case nil: throw DomainError<AutomationReason>(subject: instance.displayName, reason: .cancelled)
        }
    }

    nonisolated func resolve(_ process: ProcessInstance, matching: () -> NSPredicate) async throws(DomainError<AutomationReason>) -> ApplicationSession {
        try await session(for: instance(process, matching: matching))
    }

    func release(_ process: ProcessInstance) async { await end(held?.removeValue(forKey: process).map { entry in [entry] } ?? []) }

    private nonisolated func instance(_ process: ProcessInstance, matching: () -> NSPredicate) throws(DomainError<AutomationReason>) -> RunningApplication {
        let found: RunningApplication? =
            switch Result(catching: { () throws(DomainError<ApplicationReason>) in try NSRunningApplication(processIdentifier: process.pid).map(RunningApplication.init(_:)) }) {
            case .success(let found): found.flatMap { found in found.process == process ? found : nil }
            case .failure(let error) where [.notRunning, .system(.noSuchProcess)].contains(error.reason): nil
            case .failure(let error): throw DomainError<AutomationReason>(error)
            }
        return switch found {
        case let found? where matching().evaluate(with: found.application): found
        case let found?: throw DomainError<AutomationReason>(subject: found.displayName, reason: .outsideClaim)
        case nil: throw DomainError<AutomationReason>(subject: "process \(process.pid)", reason: .absent)
        }
    }

    private func start(_ instance: RunningApplication) throws(DomainError<AutomationReason>) -> (session: ApplicationSession, startup: Task<Void, Never>) {
        let session = ApplicationSession(instance, connection: try connection.get(), tables: tables, policy: policy, foregroundGrant: foregroundGrant, dictionaries: dictionaries)
        let entry = (
            session: session,
            startup: Task {
                await session.start(windows: notices(of: Set(WindowNotification.allCases).subtracting(Self.secureInput), from: instance.process.pid)) { await self.remove(session) }
                _ = standing(session).map(followers.yield)
            }
        )
        held?[instance.process] = entry
        return entry
    }

    private func standing(_ session: ApplicationSession) -> ApplicationSession? { held?[session.instance.process].flatMap { entry in entry.session === session ? session : nil } }

    private func remove(_ session: ApplicationSession) { _ = standing(session).map { session in held?[session.instance.process] = nil } }

    private func end(_ entries: [(session: ApplicationSession, startup: Task<Void, Never>)]) async {
        await withDiscardingTaskGroup { group in
            entries.forEach { entry in
                group.addTask {
                    await entry.startup.value
                    await entry.session.finish()
                }
            }
        }
    }

    private func sessions() -> some AsyncSequence<ApplicationSession, Never> & Sendable {
        chain(
            (held.map { active in Array(active.values) } ?? []).async.map { entry -> ApplicationSession in
                await entry.startup.value
                return entry.session
            }, followers.stream())
    }

    // --- [DIAGNOSTICS]

    nonisolated func diagnostics(
        application: (url: URL, instance: ProcessInstance?)?, folders: [LogLine.Folder], since: Duration?, limit: Int, find: String?, matching: () -> NSPredicate
    ) async throws(DomainError<AutomationReason>) -> DiagnosticsReport {
        let running = try application?.instance.map { process throws(DomainError<AutomationReason>) in try instance(process, matching: matching) }
        let bundle: Bundle? =
            switch (running, application) {
            case (.some, _): nil
            case (nil, let application?): Bundle(url: try DomainError<AutomationReason>.catching { try Installation(at: application.url, matching: matching()).url })
            case (nil, nil): .main
            }
        let earliest = [since.map { since in Date.now.addingTimeInterval(-(since / .seconds(1))) }, running?.launchDate].compactMap(\.self).max()
        let floor = earliest ?? .distantPast
        let reports = CrashReport.reports(since: floor, limit: limit) { report in
            switch (running, bundle) {
            case (let running?, _): report.isWritten(by: running.process)
            case (nil, let bundle?): report.isWritten(by: bundle)
            case (nil, nil): false
            }
        }
        let sampled = running.map { running in Result { () throws(DomainError<DiagnosticReason>) in try ProcessSampler.samples(of: running.process, since: floor) } } ?? .success([])
        let logs = LogLine.newest(in: folders, since: earliest, limit: limit) { line in find.map { text in line.text.localizedCaseInsensitiveContains(text) } ?? true }
        let unified = await Result { () async throws(any Error) -> [LogEntry] in
            let source: LogEntry.Source =
                switch (running, application, bundle?.executableURL) {
                case (let running?, _, _): .process(running.process)
                case (nil, nil, _): try .process(ProcessInstance.current())
                case (nil, _?, let executable?): .executable(executable)
                case (nil, let application?, nil): throw DomainError<AutomationReason>(subject: application.url.path(percentEncoded: false), reason: .absent)
                }
            return try await LogEntry.history(of: source, since: floor, limit: limit, containing: find)
        }
        return DiagnosticsReport(
            reports: reports.reports, samples: Array((sampled[case: \.success] ?? []).prefix(limit)), logs: logs.lines, unified: EncodedResult(unified),
            unreadable: (reports.failures + logs.failures + [sampled[case: \.failure]].compactMap(\.self)).map { error in EncodedError(error: error, search: .nest) })
    }

    private nonisolated func report() async {
        await CrashReport.written(since: .now).reduce(into: ()) { _, found in
            let reached = (await held ?? [:]).filter { process, _ in found[case: \.success]?.isWritten(by: process) ?? true }.values.map(\.session)
            await withDiscardingTaskGroup { group in reached.forEach { session in group.addTask { await session.emit(found.map(InstanceEvent.Change.reported(report:))) } } }
        }
    }

    // --- [STREAMS]

    nonisolated func states(
        of matching: @escaping @Sendable (NSRunningApplication) -> Bool
    ) -> some AsyncSequence<Result<OrderedDictionary<RunningApplication, TrackedState>, DomainError<AutomationReason>>, Never> & Sendable {
        let (recounts, recount) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (relists, relist) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (workspace, center) = (NSWorkspace.shared, NSWorkspace.shared.notificationCenter)
        let tokens = [
            center.addObserver(of: workspace, for: NSWorkspace.WillLaunchApplicationMessage.self) { _ in recount.yield() },
            center.addObserver(of: workspace, for: NSWorkspace.DidLaunchApplicationMessage.self) { _ in recount.yield() },
            center.addObserver(of: workspace, for: NSWorkspace.DidTerminateApplicationMessage.self) { _ in recount.yield() },
            center.addObserver(of: workspace, for: NSWorkspace.DidActivateApplicationMessage.self) { _ in relist.yield() },
            center.addObserver(of: workspace, for: NSWorkspace.DidDeactivateApplicationMessage.self) { _ in relist.yield() }
        ]
        let catalog = connection.map(WindowCatalog.init(connection:))
        let listing: @Sendable () -> Result<[InstanceState.Window], DomainError<AutomationReason>> = { catalog.map { catalog in InstanceState.Window.listed(in: catalog) } }
        let bars = listing().map { windows in windows.filter(\.statusBar) }
        let hosts = Set(bars[case: \.success]?.map(\.owner) ?? []).map { host in
            Result { () throws(DomainError<AutomationReason>) -> AXObserverSession in
                let observer = try DomainError<AutomationReason>.catching { try AXObserverSession(pid: host) { _, _, _ in recount.yield() } }
                let application = AXUIElementCreateApplication(host)
                let refusal = [NSAccessibility.Notification.layoutChanged, .uiElementDestroyed].map { name in observer.addNotification(name, for: application) }.first { answer in answer != .success }
                return switch refusal {
                case nil: observer
                case let refused?: throw DomainError<AutomationReason>(refused, subject: "status item notifications of \(ServerConnection.processDisplayName(of: host) ?? "menu bar")", process: host)
                }
            }
        }
        let observers = hosts.compactMap { host in host[case: \.success] }
        recount.onTermination = { _ in
            tokens.forEach { token in center.removeObserver(token) }
            extendLifetime(observers)
        }
        let refusals = refused + [bars[case: \.failure]].compactMap(\.self) + hosts.compactMap { host in host[case: \.failure] }
        let changes = merge(
            chain((refusals.map(Change.refused) + [.recount]).async, recounts.map { _ in Change.recount }),
            merge(
                relists.map { _ in Change.relist }, notices(of: Self.structural, bufferingPolicy: .bufferingNewest(1)).map { notice in notice[case: \.failure].map(Change.refused) ?? .relist },
                notices(of: Self.geometry, bufferingPolicy: .bufferingNewest(1)).debounce(for: policy.geometryDebounce).map { notice in notice[case: \.failure].map(Change.refused) ?? .relist }),
            updates(for: matching).compactMap { update -> Change? in
                switch update.message {
                case nil: Change.released(update.instance)
                case let message?: message.state.map { state in Change.watched(update.instance, TrackedState(state: state, language: update.language)) }
                }
            })
        return changes.reductions(into: Inventory()) { inventory, change in
            switch change {
            case .recount:
                let windows = listing()
                inventory.counts = windows.flatMap { windows in Result { () throws(DomainError<AutomationReason>) in try InstanceState.Activity.statusItems(hostedIn: windows) } }
                inventory.list(windows, matching: matching)
            case .relist: inventory.list(listing(), matching: matching)
            case .refused(let failure): inventory.listed = .failure(failure)
            case .watched(let instance, let state): inventory.watched[instance] = state
            case .released(let instance): inventory.watched[instance] = inventory.watched[instance].flatMap { tracked in tracked.state.is(\.exited) ? tracked : nil }
            }
        }.map(\.tracked).removeDuplicates().buffer(policy: .bufferingLatest(1))
    }

    nonisolated func reports(
        of matching: @escaping @Sendable (NSRunningApplication) -> Bool
    ) -> some AsyncSequence<(events: [Result<InstanceEvent, DomainError<AutomationReason>>], observations: [ApplicationSession.SessionSnapshot]), Never> & Sendable {
        let held = Mutex<(events: [Result<InstanceEvent, DomainError<AutomationReason>>], observations: [ApplicationSession.SessionSnapshot])>(([], []))
        let (pulls, pull) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let holding = Task {
            await updates(for: matching).compactMap(\.message).filter { message in !message.is(\.state) }.reduce(into: ()) { _, message in
                held.withLock { batch in
                    batch.events += [message.event.map(Result.success) ?? message.failure.map(Result.failure)].compactMap(\.self)
                    batch.observations =
                        message.observation.map { snapshot in
                            batch.observations.filter { prior in (prior.instance, prior.observation.container) != (snapshot.instance, snapshot.observation.container) } + [snapshot]
                        } ?? batch.observations
                }
                pull.yield()
            }
            pull.finish()
        }
        pull.onTermination = { _ in holding.cancel() }
        return pulls.map { _ in held.withLock { batch in exchange(&batch, with: ([], [])) } }.filter { batch in !batch.events.isEmpty || !batch.observations.isEmpty }
    }

    private nonisolated func updates(
        for matching: @escaping @Sendable (NSRunningApplication) -> Bool
    ) -> AsyncStream<(instance: RunningApplication, message: ApplicationSession.Message?, language: Locale.Language)> {
        let (updates, delivery) = AsyncStream<(instance: RunningApplication, message: ApplicationSession.Message?, language: Locale.Language)>.makeStream()
        let following = Task {
            let followed = Mutex<[ProcessInstance: ObjectIdentifier]>([:])
            await withDiscardingTaskGroup { group in
                await sessions().filter { session in matching(session.instance.application) }.reduce(into: ()) { _, session in
                    let (process, identity) = (session.instance.process, ObjectIdentifier(session))
                    _ = followed.withLock { active -> ApplicationSession? in exchange(&active[process], with: identity) == identity ? nil : session }.map { session in
                        group.addTask {
                            let language = await session.language
                            let messages = chain(await session.messages().map(Optional.some), [ApplicationSession.Message?.none].async)
                            await messages.prefix { _ in followed.withLock { active in active[process] == identity } }.reduce(into: ()) { _, message in
                                delivery.yield((session.instance, message, language))
                            }
                            followed.withLock { active in active[process] = active[process] == identity ? nil : active[process] }
                        }
                    }
                }
            }
            delivery.finish()
        }
        delivery.onTermination = { _ in following.cancel() }
        return updates
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LoginSession {
    static func changes(from sessions: SessionRegistry) -> some AsyncSequence<Result<Self, DomainError<AutomationReason>>, Never> & Sendable {
        merge(changes().map(Result<Self, DomainError<AutomationReason>>.success), sessions.notices(of: SessionRegistry.secureInput).map { notice in notice.map { _ in Self.current() } })
    }

    static func require(_ subject: String) throws(DomainError<AutomationReason>) {
        switch current().availability {
        case .available: ()
        case .notOnConsole: throw .init(subject: subject, reason: .notOnConsole)
        case .screenLocked: throw .init(subject: subject, reason: .screenLocked)
        case .displayAsleep: throw .init(subject: subject, reason: .displayAsleep)
        }
    }
}
