internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Algorithms
internal import AppleEvents
package import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Desktop
internal import Diagnostics
internal import Encoding
package import Errors
internal import Files
package import Foundation
internal import Logging
internal import OrderedCollections
internal import Privacy
internal import Processes
internal import Synchronization
package import System
internal import WindowServer

// --- [SERVICES] ------------------------------------------------------------------------

struct ScriptingDictionaries: Sendable {
    private let cache = DictionaryCache()
    let cachedDefinition: @Sendable (Installation) -> URL?

    func dictionary(of installation: Installation) async throws(DomainError<AutomationReason>) -> ScriptingDictionary {
        try await DomainError<AutomationReason>.catching(subject: installation.name) {
            try await cache.dictionary(
                for: installation.url, identifier: installation.identifier, build: installation.build, executableName: installation.executableName,
                scriptingDefinitionFile: installation.scriptingDefinitionFile, isDynamic: installation.scriptingDefinitionIsDynamic,
                running: Set(RunningApplication.all(matching: installation.runs).map(\.process)), fallbackDefinition: cachedDefinition(installation))
        }
    }
}

package actor SessionRegistry {
    // --- [TYPES]

    struct Notice: Sendable {
        let notification: WindowNotification
        let window: CGWindowID?
        let owner: pid_t?
    }

    struct Update: Sendable {
        let instance: RunningApplication
        let message: ApplicationSession.Message?
        let language: Locale.Language
    }

    struct TrackedState: Equatable, Sendable {
        let state: InstanceState
        let language: Locale.Language?
    }

    struct Reports: Sendable {
        var events: [Result<InstanceEvent, DomainError<AutomationReason>>] = []
        var observations: [ApplicationSession.SessionSnapshot] = []
    }

    struct DiagnosticsReport: Encodable, Sendable {
        let reports: [CrashReport]
        let samples: [URL]
        let logs: [LogLine]
        let unified: EncodedResult<[LogEntry]>
        let unreadable: [EncodedError]
    }

    private enum Change: Sendable {
        case recount, relist
        case refused(DomainError<AutomationReason>)
        case watched(instance: RunningApplication, state: TrackedState)
        case released(RunningApplication)
    }

    private struct Inventory: Sendable {
        var counts: Result<[pid_t: Int], DomainError<AutomationReason>> = .success([:])
        var listed: Result<OrderedDictionary<RunningApplication, InstanceState>, DomainError<AutomationReason>> = .success([:])
        var watched: OrderedDictionary<RunningApplication, TrackedState> = [:]

        var tracked: Result<OrderedDictionary<RunningApplication, TrackedState>, DomainError<AutomationReason>> {
            listed.map { listed in
                listed.mapValues { state in TrackedState(state: state, language: nil) }.merging(watched) { inventoried, followed in
                    switch (inventoried.state.running, followed.state.running) {
                    case let (counted?, activity?):
                        TrackedState(
                            state: .running(
                                InstanceState.Activity(status: activity.status, active: activity.active, windows: activity.windows, usage: activity.usage, statusItems: counted.statusItems)),
                            language: followed.language)
                    case (nil, _), (_, nil): followed
                    }
                }
            }
        }

        mutating func list(_ windows: Result<[InstanceState.Window], DomainError<AutomationReason>>, matching: (NSRunningApplication) -> Bool) {
            listed = Result { () throws(DomainError<AutomationReason>) in
                let owned = Dictionary(grouping: try windows.get(), by: \.owner)
                let instances = try DomainError<AutomationReason>.catching { try RunningApplication.all { application in application.activationPolicy != .prohibited && matching(application) } }
                return OrderedDictionary(
                    uniqueKeys: instances,
                    values: instances.map { instance -> InstanceState in
                        switch Result(catching: { () throws(DomainError<AutomationReason>) in
                            try DomainError<AutomationReason>.catching(subject: instance.displayName) {
                                try ProcessSerial.of(instance.process.pid)?.pendingEventAge().map { _ in try MainThread(of: instance.process).state }
                            }
                        }) {
                        case .success(let thread):
                            .running(
                                InstanceState.Activity(
                                    status: .init(unresponsive: thread, ready: instance.isFinishedLaunching), active: instance.isActive, windows: owned[instance.process.pid] ?? [], usage: nil,
                                    statusItems: counts.map { counts in counts[instance.process.pid, default: 0] }))
                        case .failure(let failure): .failed(failure: failure)
                        }
                    })
            }
            _ = listed[case: \.success].map { present in watched.removeAll { instance, tracked in tracked.state.is(\.exited) && present[instance] == nil } }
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

    package static func withSessions<Value, Failure: Error>(
        policy: SessionPolicy = SessionPolicy(), stateDirectory: URL = AppIdentity.current.state, grantDirectory: FilePath = URL.temporaryDirectory.filePath,
        cachedDefinition: @escaping @Sendable (Installation) -> URL? = { _ in nil }, _ body: (SessionRegistry) async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let tables = stateDirectory.appending(component: "locators", directoryHint: .isDirectory)
        let grant = ForegroundGrant(stateDirectory: grantDirectory)
        let missing = await Permission.request([.accessibility, .screenCapture]).map { permission in DomainError<AutomationReason>(subject: permission.subject, reason: .privacy(permission)) }
        let stale = Result { () throws(DomainError<AutomationReason>) in
            try DomainError<AutomationReason>.catching(subject: tables.path(percentEncoded: false)) {
                try (tables.ifPresent { try FileManager.default.contentsOfDirectory(at: tables, includingPropertiesForKeys: nil) } ?? []).filter { table in
                    ProcessInstance(rawValue: table.lastPathComponent).map(\.hasExited) ?? true
                }.forEach(FileManager.default.removeItem(at:))
            }
        }
        let recovered = [stale, grant.recover()].compactMap(\.error)
        let logger = Logger(label: String(reflecting: SessionRegistry.self))
        missing.forEach { failure in logger.notice("missing permission", error: failure) }
        recovered.forEach { failure in logger.error("session state recovery failed", error: failure) }
        let registry = SessionRegistry(
            connection: Result { () throws(DomainError<AutomationReason>) -> ServerConnection in
                switch AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), Float(policy.messagingTimeout / .seconds(1))) {
                case .success: try DomainError<AutomationReason>.catching { try ServerConnection() }
                case let refused: throw DomainError<AutomationReason>(refused, subject: "system-wide AX messaging timeout", process: nil)
                }
            }, tables: tables, foregroundGrant: grant, dictionaries: ScriptingDictionaries(cachedDefinition: cachedDefinition), policy: policy, refused: missing + recovered)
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
        of notifications: Set<WindowNotification>, from owner: pid_t? = nil, bufferingPolicy: AsyncStream<Result<Notice, DomainError<AutomationReason>>>.Continuation.BufferingPolicy = .unbounded
    ) -> AsyncStream<Result<Notice, DomainError<AutomationReason>>> {
        let (notices, continuation) = AsyncStream<Result<Notice, DomainError<AutomationReason>>>.makeStream(bufferingPolicy: bufferingPolicy)
        let watcher = Task {
            let watched = await Result { () async throws(DomainError<AutomationReason>) in
                let connection = try self.connection.get()
                let listed = notifications.isDisjoint(with: WindowNotification.windowed) ? [] : connection.windows(reading: [])
                let observing: [WindowNotification: ([CGWindowID]) -> Void] = [.created: connection.addObservedWindows, .destroyed: connection.removeObservedWindows]
                connection.addObservedWindows(listed.filter { record in owner.map { owner in owner == record.ownerPID } ?? true }.map(\.id))
                let events = try DomainError<AutomationReason>.catching { try connection.notifications(for: Set(notifications.compactMap(\.serverNotification))) }
                _ = try await DomainError<AutomationReason>.catching(subject: "WindowServer notifications") {
                    try await events.compactMap(WindowNotification.parse).filter { parsed in notifications.contains(parsed.notification) }.reduce(into: listed.keyed(by: \.id).mapValues(\.ownerPID)) {
                        owners, parsed in
                        let resolved: pid_t? =
                            switch (parsed.notification, parsed.window) {
                            case (.created, let window?): connection.window(id: window)?.ownerPID
                            case (_, let window?): owners[window] ?? connection.window(id: window)?.ownerPID
                            case (_, nil): parsed.owner
                            }
                        let notice: Notice? =
                            switch (owner, resolved, parsed.window) {
                            case (nil, _, _), (_?, nil, nil),
                                (_?, _?, _) where owner == resolved:
                                Notice(notification: parsed.notification, window: parsed.window, owner: resolved)
                            case (_?, _?, _), (_?, nil, _?): nil
                            }
                        _ = parsed.window.map { window in owners[window] = parsed.notification == .destroyed ? nil : resolved }
                        _ = notice.map { notice in
                            observing[notice.notification]?([notice.window].compactMap(\.self))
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

    package func session(bundleIdentifier identifier: String) async throws(DomainError<AutomationReason>) -> ApplicationSession {
        let absent = DomainError<AutomationReason>(subject: identifier, reason: .absent)
        let running = try DomainError<AutomationReason>.catching { try RunningApplication.all { application in application.bundleIdentifier == identifier }.first }
        let installation: Installation? =
            switch (running, NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier)) {
            case (_?, _): nil
            case (nil, let url?): try DomainError<AutomationReason>.catching { try Installation(at: url) }
            case (nil, nil): throw absent
            }
        let events: [LaunchEvent] =
            switch installation {
            case let installation?: await Array(launch(installation))
            case nil: []
            }
        let launched: RunningApplication =
            switch (running, events.firstNonNil { event in event[case: \.launched]?.instance }, events.firstNonNil { event in event[case: \.failed] }) {
            case (let running?, _, _): running
            case (nil, let process?, _): try instance(process) { NSPredicate(value: true) }
            case (nil, nil, let failure?): throw failure
            case (nil, nil, nil): throw absent
            }
        return try await session(for: launched)
    }

    func session(for instance: RunningApplication) async throws(DomainError<AutomationReason>) -> ApplicationSession {
        let cancelled = DomainError<AutomationReason>(subject: instance.displayName, reason: .cancelled)
        let entry =
            switch held.map({ active in active[instance.process] }) {
            case let entry??: entry
            case .some(nil): try start(instance)
            case nil: throw cancelled
            }
        await entry.startup.value
        return switch standing(entry.session) {
        case let session?: session
        case nil: throw cancelled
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
        of application: AutomationRequest.Application?, folders: [LogLine.Folder], since: Duration?, limit: Int, find: String?, matching: () -> NSPredicate
    ) async throws(DomainError<AutomationReason>) -> DiagnosticsReport {
        let running = try application?.instance.map { (process: ProcessInstance) throws(DomainError<AutomationReason>) -> RunningApplication in try instance(process, matching: matching) }
        let subject: (writes: (CrashReport) -> Bool, source: Result<LogEntry.Source, any Error>) =
            switch (running, application) {
            case (let running?, _): ({ report in report.isWritten(by: running.process) }, .success(.process(running.process)))
            case (nil, let application?):
                switch Bundle(url: try DomainError<AutomationReason>.catching { try Installation(at: application.url, matching: matching()).url }).flatMap({ bundle in
                    bundle.executableURL.map { executable in (bundle: bundle, executable: executable) }
                }) {
                case let installed?: ({ report in report.isWritten(by: installed.bundle) }, .success(.executable(installed.executable)))
                case nil: ({ _ in false }, .failure(DomainError<AutomationReason>(subject: application.url.path(percentEncoded: false), reason: .absent)))
                }
            case (nil, nil): ({ report in report.isWritten(by: Bundle.main) }, Result { () throws(any Error) -> LogEntry.Source in try .process(ProcessInstance.current()) })
            }
        let earliest = [since.map { since in Date.now.addingTimeInterval(-(since / .seconds(1))) }, running?.launchDate].compactMap(\.self).max()
        let floor = earliest ?? .distantPast
        let reports = CrashReport.reports(since: floor, limit: limit, where: subject.writes)
        let sampled = running.map { running in Result { () throws(DomainError<DiagnosticReason>) in try ProcessSampler.samples(of: running.process, since: floor) } } ?? .success([])
        let logs = LogLine.newest(in: folders, since: earliest, limit: limit) { line in find.map { text in line.text.localizedCaseInsensitiveContains(text) } ?? true }
        let unified = await Result { () async throws(any Error) -> [LogEntry] in try await LogEntry.history(of: subject.source.get(), since: floor, limit: limit, containing: find) }
        return DiagnosticsReport(
            reports: reports.reports, samples: Array((sampled[case: \.success] ?? []).prefix(limit)), logs: logs.lines, unified: EncodedResult(unified),
            unreadable: (reports.failures + logs.failures + [sampled[case: \.failure]].compactMap(\.self)).map { error in EncodedError(error: error, search: .nest) })
    }

    private nonisolated func report() async {
        await CrashReport.written(since: .now).reduce(into: ()) { _, found in
            let reached = (await held ?? [:]).filter { process, _ in
                switch found {
                case .success(let report): report.isWritten(by: process)
                case .failure: true
                }
            }.values.map(\.session)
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
        let listing: @Sendable () -> Result<[InstanceState.Window], DomainError<AutomationReason>> = { [connection] in connection.map { connection in InstanceState.Window.listed(in: connection) } }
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
                relists.map { _ in DomainError<AutomationReason>?.none }, notices(of: Self.structural, bufferingPolicy: .bufferingNewest(1)).map(\.error),
                notices(of: Self.geometry, bufferingPolicy: .bufferingNewest(1)).debounce(for: policy.geometryDebounce).map(\.error)
            ).map { failure in failure.map(Change.refused) ?? .relist },
            updates(for: matching).compactMap { update -> Change? in
                switch update.message {
                case nil: Change.released(update.instance)
                case let message?: message.state.map { state in Change.watched(instance: update.instance, state: TrackedState(state: state, language: update.language)) }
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

    nonisolated func reports(of matching: @escaping @Sendable (NSRunningApplication) -> Bool) -> some AsyncSequence<Reports, Never> & Sendable {
        let pending = Mutex(Reports())
        let (pulls, pull) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let holding = Task {
            await updates(for: matching).compactMap(\.message).compactMap { (message: ApplicationSession.Message) -> Reports? in
                switch message {
                case .event(let event): Reports(events: [.success(event)])
                case .failure(let failure): Reports(events: [.failure(failure)])
                case .observation(let snapshot): Reports(observations: [snapshot])
                case .state: nil
                }
            }.reduce(into: ()) { _, arrived in
                pending.withLock { batch in
                    batch = Reports(
                        events: batch.events + arrived.events,
                        observations: batch.observations.filter { prior in
                            arrived.observations.allSatisfy { snapshot in (prior.instance, prior.observation.container) != (snapshot.instance, snapshot.observation.container) }
                        } + arrived.observations)
                }
                pull.yield()
            }
            pull.finish()
        }
        pull.onTermination = { _ in holding.cancel() }
        return pulls.map { _ in pending.withLock { batch in exchange(&batch, with: Reports()) } }.filter { batch in !batch.events.isEmpty || !batch.observations.isEmpty }
    }

    nonisolated func updates(for matching: @escaping @Sendable (NSRunningApplication) -> Bool) -> some AsyncSequence<Update, Never> & Sendable {
        let (updates, delivery) = AsyncStream<Update>.makeStream()
        let following = Task {
            let followed = Mutex<[ProcessInstance: ObjectIdentifier]>([:])
            await withDiscardingTaskGroup { group in
                await sessions().filter { session in
                    matching(session.instance.application)
                        && followed.withLock { active in active.updateValue(ObjectIdentifier(session), forKey: session.instance.process) != ObjectIdentifier(session) }
                }.reduce(into: ()) { _, session in
                    let (process, identity) = (session.instance.process, ObjectIdentifier(session))
                    group.addTask {
                        let language = await session.language
                        let messages = chain(await session.messages().map(Optional.some), [ApplicationSession.Message?.none].async)
                        await messages.prefix { _ in followed.withLock { active in active[process] == identity } }.reduce(into: ()) { _, message in
                            delivery.yield(Update(instance: session.instance, message: message, language: language))
                        }
                        followed.withLock { active in active[process] = active[process] == identity ? nil : active[process] }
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

    @discardableResult static func require(_ subject: String) throws(DomainError<AutomationReason>) -> Self {
        let session = current()
        return switch session.availability {
        case .available: session
        case .notOnConsole: throw .init(subject: subject, reason: .notOnConsole)
        case .screenLocked: throw .init(subject: subject, reason: .screenLocked)
        case .displayAsleep: throw .init(subject: subject, reason: .displayAsleep)
        }
    }
}
