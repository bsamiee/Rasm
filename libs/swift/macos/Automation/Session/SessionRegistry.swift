internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
public import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Desktop
public import Encoding
internal import Files
internal import Foundation
internal import Host
internal import Hosting
internal import IdentifiedCollections
internal import Logging
internal import OrderedCollections
internal import Privacy
public import Processes
internal import Search
internal import Synchronization
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public actor SessionRegistry {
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
        var events: [Result<InstanceEvent, AutomationError>] = []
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
        case recount
        case relist
        case responded(pid_t, isResponsive: Bool)
        case refused(AutomationError)
        case watched(instance: RunningApplication, state: TrackedState)
        case released(RunningApplication)
    }

    public enum Target: Sendable {
        case instance(ProcessInstance)
        case bundleIdentifier(String)
    }

    private struct HeldSession: Sendable {
        let session: ApplicationSession
        let ready = Broadcast<Void>()
        let ended = Broadcast<Void>()
        let stop = AsyncStream<Void>.makeStream()
        var consumers: Set<UUID> = []
        var registered = false
    }

    private struct Inventory: Sendable {
        struct Input: Sendable {
            let serial: ProcessSerial?
            var isPending: Result<Bool, AutomationError>
        }

        var inputs: [ProcessInstance: Input] = [:]
        var counts: Result<[pid_t: Int], AutomationError> = .success([:])
        var listed: Result<OrderedDictionary<RunningApplication, InstanceState>, AutomationError> = .success([:])
        var watched: OrderedDictionary<RunningApplication, TrackedState> = [:]

        var tracked: Result<OrderedDictionary<RunningApplication, TrackedState>, AutomationError> {
            listed.map { listed in
                listed.mapValues { state in TrackedState(state: state, language: nil) }.merging(watched) { inventoried, followed in
                    switch (inventoried.state.running, followed.state.running) {
                    case (let counted?, let activity?):
                        TrackedState(
                            state: .running(
                                InstanceState.Activity(status: activity.status, active: activity.active, windows: activity.windows, usage: activity.usage, statusItems: counted.statusItems)),
                            language: followed.language)
                    case (nil, _), (_, nil): followed
                    }
                }
            }
        }

        private func input(of process: ProcessInstance) -> Input {
            switch inputs[process] {
            case let known? where known.isPending == .success(false): return known
            case let known:
                let serial = known?.serial ?? ProcessSerial.of(process.pid)
                return Input(serial: serial, isPending: Result { () throws(AutomationError) in try AutomationError.catching { try serial?.pendingEventAge() } != nil })
            }
        }

        mutating func hear(_ pid: pid_t, isResponsive: Bool) {
            switch inputs.keys.first(where: { process in process.pid == pid }) {
            case let process?: inputs[process]?.isPending = .success(!isResponsive)
            case nil: ()
            }
        }

        mutating func list(_ windows: Result<[InstanceState.Window], AutomationError>, matching: (NSRunningApplication) -> Bool) async {
            let running = await Result { () async throws(AutomationError) in
                try await AutomationError.catching { try await RunningApplication.all { application in application.activationPolicy != .prohibited && matching(application) } }
            }
            listed = Result { () throws(AutomationError) in
                let owned = Dictionary(grouping: try windows.get(), by: \.owner)
                let instances = try running.get()
                let read: [(instance: RunningApplication, input: Input)] = instances.map { instance in (instance, input(of: instance.process)) }
                inputs = Dictionary(uniqueKeysWithValues: read.map { entry in (entry.instance.process, entry.input) })
                return OrderedDictionary(
                    uniqueKeys: instances,
                    values: read.map { instance, input -> InstanceState in
                        switch input.isPending {
                        case .success(let isPending):
                            .running(
                                InstanceState.Activity(
                                    status: isPending
                                        ? .init(stall: .windowServer, thread: Result { () throws(Errno) in try MainThread(of: instance.process).state }) : .init(ready: instance.isFinishedLaunching),
                                    active: instance.isActive, windows: owned[instance.process.pid] ?? [], usage: nil, statusItems: counts.map { counts in counts[instance.process.pid, default: 0] }))
                        case .failure(let failure): .failed(failure: failure)
                        }
                    })
            }
            switch listed {
            case .success(let present): watched.removeAll { instance, tracked in tracked.state.exited != nil && present[instance] == nil }
            case .failure: ()
            }
        }
    }

    private static let structural: Set<WindowServerNotification> = [.windowCreated, .windowDestroyed, .windowShown, .windowHidden, .activeSpaceChanged]
    private static let responsiveness: Set<WindowServerNotification> = [.applicationUnresponsive, .applicationResponsive]
    private static let geometry: Set<WindowServerNotification> = [.windowMoved, .windowResized, .windowAddedToSpace, .windowRemovedFromSpace]

    private var held: [ProcessInstance: HeldSession]? = [:]
    private let pending = AsyncStream<HeldSession>.makeStream()
    private let admissions = AsyncLock(keyedBy: ProcessInstance.self)
    private let launches = AsyncLock(keyedBy: String.self)
    private let followers = Broadcast<ApplicationSession>()
    private let connection: Result<ServerConnection, AutomationError>
    private let tables: URL
    private let policy: SessionPolicy
    nonisolated let foregroundGrant: ForegroundGrant
    nonisolated let dictionaries: ScriptingDictionaries
    private let refused: [AutomationError]

    private init(
        connection: Result<ServerConnection, AutomationError>, tables: URL, foregroundGrant: ForegroundGrant, dictionaries: ScriptingDictionaries, policy: SessionPolicy, refused: [AutomationError]
    ) { (self.connection, self.tables, self.foregroundGrant, self.dictionaries, self.policy, self.refused) = (connection, tables, foregroundGrant, dictionaries, policy, refused) }

    // --- [LIFECYCLE]

    public static func withSessions<Value, Failure: Error>(policy: SessionPolicy = SessionPolicy(), _ body: (SessionRegistry) async throws(Failure) -> Value) async throws(Failure) -> Value {
        let tables = (policy.stateDirectory ?? AppIdentity.current.state).appending(component: "locators", directoryHint: .isDirectory)
        let grant = ForegroundGrant(limit: policy.foregroundHoldLimit)
        var recovery: ExitCommand?
        let armed = Result { () throws(AutomationError) in
            do throws(Errno) { recovery = try policy.foregroundRecovery.map { command throws(Errno) in try ExitCommand(command.executable, arguments: command.arguments) } } catch {
                throw .system(error)
            }
        }
        let requested: [Permission] = policy.accessibility == .allApplications ? [.accessibility, .screenCapture] : [.screenCapture]
        let missing = await Permission.request(requested).map(AutomationError.init)
        let stale = Result { () throws(AutomationError) in
            try AutomationError.catching {
                try (tables.ifPresent { try FileManager.default.contentsOfDirectory(at: tables, includingPropertiesForKeys: nil) } ?? []).filter { table in
                    ProcessInstance(rawValue: table.lastPathComponent).map(\.hasExited) ?? true
                }.forEach(FileManager.default.removeItem(at:))
            }
        }
        let recovered: [AutomationError] = [stale, armed, Result(catching: grant.recover)].compactMap { outcome in
            switch outcome {
            case .success: nil
            case .failure(let failure): failure
            }
        }
        let logger = Logger(label: String(reflecting: SessionRegistry.self))
        missing.forEach { failure in logger.notice("missing permission", error: failure) }
        recovered.forEach { failure in logger.error("session state recovery failed", error: failure) }
        let registry = SessionRegistry(
            connection: Result { () throws(AutomationError) -> ServerConnection in
                let values = [
                    (name: "handle limit", invalid: policy.handleLimit < 0, value: Double(policy.handleLimit)), (name: "walk budget", invalid: policy.walkBudget < 0, value: Double(policy.walkBudget)),
                    (name: "lineage limit", invalid: policy.lineageLimit < 0, value: Double(policy.lineageLimit)),
                    (name: "max projected attributes", invalid: policy.maxProjectedAttributes < 0, value: Double(policy.maxProjectedAttributes)),
                    (name: "menu walk depth", invalid: policy.menuWalkDepth < 0, value: Double(policy.menuWalkDepth)),
                    (
                        name: "window frame match tolerance", invalid: !policy.windowFrameMatchTolerance.isFinite || policy.windowFrameMatchTolerance < 0,
                        value: Double(policy.windowFrameMatchTolerance)
                    ), (name: "geometry debounce", invalid: policy.geometryDebounce < .zero, value: policy.geometryDebounce / .seconds(1)),
                    (name: "AX messaging timeout", invalid: policy.messagingTimeout <= .zero, value: policy.messagingTimeout / .seconds(1)),
                    (name: "observation rest", invalid: !policy.observationRest.isFinite || policy.observationRest < 0, value: policy.observationRest),
                    (name: "foreground hold limit", invalid: policy.foregroundHoldLimit <= .zero, value: policy.foregroundHoldLimit / .seconds(1)),
                    (name: "recording timeout", invalid: policy.recordingTimeout <= .zero, value: policy.recordingTimeout / .seconds(1))
                ]
                switch values.first(where: \.invalid) {
                case let field?: throw .invalidValue(.number(field.value))
                case nil: ()
                }
                return switch AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), Float(policy.messagingTimeout / .seconds(1))) {
                case .success: try AutomationError.catching { try ServerConnection(accessibility: .init(messagingTimeout: policy.messagingTimeout)) }
                case let refused: throw AutomationError(refused, process: nil)
                }
            }, tables: tables, foregroundGrant: grant, dictionaries: policy.dictionaries, policy: policy, refused: missing + recovered)
        let stop = AsyncStream<Void>.makeStream()
        async let managing: Void = withTaskCancellationShield { await registry.run(until: stop.stream) }
        let outcome = await withTaskCancellationHandler {
            defer { stop.continuation.finish() }
            return await Result { () async throws(Failure) in try await body(registry) }
        } onCancel: {
            stop.continuation.finish()
        }
        await managing
        do throws(Errno) { try recovery.take()?.cancel() } catch { logger.error("the foreground recovery was not cancelled", error: error) }
        return try outcome.get()
    }

    public static func recoverForeground() throws(AutomationError) { try ForegroundGrant(limit: .zero).recover() }

    private nonisolated func run(until stop: AsyncStream<Void>) async {
        await withDiscardingTaskGroup { group in
            group.addTask { await self.report() }
            group.addTask {
                _ = await stop.first { _ in true }
                await self.finish()
            }
            await pending.stream.forEach { entry in group.addTask { await self.observe(entry) } }
            group.cancelAll()
        }
    }

    private func finish() {
        let sessions = held.take()
        pending.continuation.finish()
        followers.finish()
        connection[case: \.success]?.accessibility.shutdown()
        sessions?.values.forEach { entry in entry.stop.continuation.finish() }
    }

    private nonisolated func observe(_ entry: HeldSession) async {
        defer {
            entry.ready.finish()
            entry.ended.finish()
        }
        let owner = entry.session.instance.process.pid
        let receiving: @Sendable (@escaping @Sendable (WindowServerEvent) async -> Void) async throws(AutomationError) -> Void = { deliver throws(AutomationError) in
            try await self.watch(Self.structural.union(Self.geometry).union(Self.responsiveness).union([.windowReordered]), from: owner, delivering: deliver)
        }
        await entry.session.observe(until: entry.stop.stream, receiving: receiving) { await self.ready(entry) }
        await remove(entry.session)
    }

    private func ready(_ entry: HeldSession) {
        switch standing(entry.session) {
        case let session?: followers.yield(session)
        case nil: ()
        }
        entry.ready.finish()
    }

    private func remove(_ session: ApplicationSession) {
        switch standing(session) {
        case let session?: held?[session.instance.process] = nil
        case nil: ()
        }
    }

    // --- [WINDOW_SERVER]

    nonisolated func events(
        of notifications: Set<WindowServerNotification>, bufferingPolicy: AsyncStream<WindowServerEvent>.Continuation.BufferingPolicy = .unbounded
    ) -> ThrowingStream<WindowServerEvent, AutomationError> {
        let (events, continuation) = ThrowingStream<WindowServerEvent, AutomationError>.makeStream(bufferingPolicy: bufferingPolicy)
        let watcher = Task {
            do throws(AutomationError) {
                try await watch(notifications) { event in continuation.yield(event) }
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
        continuation.onTermination = { _ in watcher.cancel() }
        return events
    }

    private nonisolated func watch(
        _ notifications: Set<WindowServerNotification>, from owner: pid_t? = nil, delivering report: @Sendable (WindowServerEvent) async -> Void
    ) async throws(AutomationError) {
        let connection = try self.connection.get()
        let listed = try AutomationError.catching { try connection.windows(notifications.isDisjoint(with: WindowServerNotification.windows) ? [] : nil, reading: []) }
        connection.updateNotifiedWindows { windows in windows.formUnion(listed.filter { record in owner == nil || owner == record.ownerPID }.map(\.id)) }
        try await AutomationError.catching {
            var owners = listed.keyed(by: \.id).mapValues(\.ownerPID)
            try await connection.notifications(for: notifications).forEach { event in
                let subject: pid_t? =
                    switch event {
                    case .window(let window, .created): (try? connection.window(id: window, reading: []))?.ownerPID
                    case .window(let window, _): owners[window] ?? (try? connection.window(id: window, reading: []))?.ownerPID
                    case .application(let process, _), .frontmostApplicationChanged(let process): process
                    case .activeSpaceChanged, .missionControlChanged, .secureInputChanged: owner
                    }
                let isWatched = owner == nil || subject == owner
                switch event {
                case .window(let window, .created):
                    owners[window] = subject
                    _ = isWatched ? connection.updateNotifiedWindows { windows in windows.formUnion([window]) } : nil
                case .window(let window, .destroyed):
                    owners[window] = nil
                    _ = isWatched ? connection.updateNotifiedWindows { windows in windows.subtract([window]) } : nil
                case .window(let window, _): owners[window] = subject
                case .application, .frontmostApplicationChanged, .activeSpaceChanged, .missionControlChanged, .secureInputChanged: ()
                }
                _ = await isWatched ? report(event) : nil
            }
        }
    }

    // --- [SCRIPTING]

    public nonisolated func scriptingDictionary(of installation: Installation) async throws(AutomationError) -> ScriptingDictionary {
        try await AutomationError.catching { try await dictionaries.dictionary(of: installation) }
    }

    // --- [SESSIONS]

    public nonisolated func withSession<Value>(for target: Target, _ body: (ApplicationSession) async throws(AutomationError) -> Value) async throws(AutomationError) -> Value {
        let app: RunningApplication =
            switch target {
            case .instance(let process): try instance(process, matching: { _ in true })
            case .bundleIdentifier(let identifier):
                switch try await matchingBundle(identifier) {
                case let app?: app
                case nil: throw .absent
                }
            }
        let id = UUID()
        let session = try await admissions.withLock(for: app.process) { () async throws(AutomationError) in try await self.attached(to: app, owner: id) }
        let value = await Result { () async throws(AutomationError) in try await body(session) }
        await withTaskCancellationShield { await detach(app.process, owner: id, matching: session) }
        return try value.get()
    }

    private nonisolated func matchingBundle(_ identifier: String) async throws(AutomationError) -> RunningApplication? {
        let matches = try await AutomationError.catching { try await RunningApplication.all { application in application.bundleIdentifier == identifier } }
        return switch matches.count {
        case 0...1: matches.first
        default: throw .unmatched(SearchError(subject: "running process", reason: .ambiguous, query: identifier, candidates: matches.map(\.process.rawValue).sorted()))
        }
    }

    public nonisolated func session(bundleIdentifier identifier: String) async throws(AutomationError) -> ApplicationSession {
        try await launches.withLock(for: identifier) { () async throws(AutomationError) in try await self.attach(bundleIdentifier: identifier) }
    }

    private func attach(bundleIdentifier identifier: String) async throws(AutomationError) -> ApplicationSession {
        _ = try (held == nil ? Result<ServerConnection, AutomationError>.failure(.cancelled) : connection).get()
        let running = try await matchingBundle(identifier)
        let instance =
            switch running {
            case let running?: running
            case nil: try await openApplication(identifier)
            }
        return try await session(for: instance)
    }

    private func openApplication(_ identifier: String) async throws(AutomationError) -> RunningApplication {
        let installation =
            switch try AutomationError.catching({ try Installation(bundleIdentifier: identifier) }) {
            case let installed?: installed
            case nil: throw .absent
            }
        let held = try await foregroundGrant.holding(excluding: installation.runs) { () async throws(AutomationError) in
            try await AutomationError.catching {
                try await installation.open { configuration in
                    configuration.activates = false
                    configuration.promptsUserIfNeeded = false
                    configuration.addsToRecentItems = false
                }
            }
        }
        return switch (held.value, held.released) {
        case (.success(let instance), nil): instance
        case (.failure(let failure), nil), (.success, let failure?): throw failure
        case (.failure(let failure), let released?): throw failure.adding([released])
        }
    }

    nonisolated func session(for instance: RunningApplication) async throws(AutomationError) -> ApplicationSession {
        try await admissions.withLock(for: instance.process) { () async throws(AutomationError) in try await self.attached(to: instance) }
    }

    private func attached(to instance: RunningApplication, owner: UUID? = nil) async throws(AutomationError) -> ApplicationSession {
        switch (policy.accessibility, held?[instance.process]) {
        case (.attachedApplications, nil): await Permission.request([.accessibility(of: [instance.bundleIdentifier].compactMap(\.self))], forResponsibleProcess: true)
        case (.attachedApplications, _?), (.allApplications, _): ()
        }
        let entry =
            switch held.map({ active in active[instance.process] }) {
            case (let entry?)?: entry
            case .some(nil): try start(instance)
            case nil: throw .cancelled
            }
        _ = await entry.ready.stream().first { _ in true }
        switch Task.isCancelled ? nil : standing(entry.session) {
        case let session?:
            switch owner {
            case let id?: held?[instance.process]?.consumers.insert(id)
            case nil: held?[instance.process]?.registered = true
            }
            return session
        case nil:
            await relinquish(instance.process, matching: entry.session)
            throw .cancelled
        }
    }

    private func start(_ instance: RunningApplication) throws(AutomationError) -> HeldSession {
        let session = ApplicationSession(instance, connection: try connection.get(), tables: tables, policy: policy, foregroundGrant: foregroundGrant, dictionaries: dictionaries)
        let entry = HeldSession(session: session)
        held?[instance.process] = entry
        pending.continuation.yield(entry)
        return entry
    }

    nonisolated func resolve(_ process: ProcessInstance, matching: (String?) -> Bool) async throws(AutomationError) -> ApplicationSession {
        try await session(for: instance(process, matching: matching))
    }

    public nonisolated func release(_ session: ApplicationSession) async { await release(session.instance.process, matching: session) }

    nonisolated func release(_ process: ProcessInstance, matching session: ApplicationSession? = nil) async { await detach(process, owner: nil, matching: session) }

    private nonisolated func detach(_ process: ProcessInstance, owner: UUID?, matching session: ApplicationSession?) async {
        await withTaskCancellationShield { _ = try? await admissions.withLock(for: process) { () async throws(CancellationError) in await self.drop(process, owner: owner, matching: session) } }
    }

    private func drop(_ process: ProcessInstance, owner: UUID?, matching session: ApplicationSession?) async {
        switch (held?[process]?.session, owner) {
        case (let active?, let owner?) where session == nil || active === session: held?[process]?.consumers.remove(owner)
        case (let active?, nil) where session == nil || active === session: held?[process]?.registered = false
        default: ()
        }
        await relinquish(process, matching: session)
    }

    private func relinquish(_ process: ProcessInstance, matching session: ApplicationSession?) async {
        let entry = held?[process].flatMap { entry in (session == nil || entry.session === session) && !entry.registered && entry.consumers.isEmpty ? entry : nil }
        entry?.stop.continuation.finish()
        _ = await entry?.ended.stream().first { _ in true }
    }

    private nonisolated func instance(_ process: ProcessInstance, matching: (String?) -> Bool) throws(AutomationError) -> RunningApplication {
        switch Result(catching: { () throws(ApplicationError) in try RunningApplication(process) }) {
        case .success(let found) where matching(found.bundleIdentifier): found
        case .success: throw .outsideClaim
        case .failure(let error) where [.notRunning, .system(.noSuchProcess)].contains(error): throw AutomationError.absent
        case .failure(let error): throw AutomationError(error)
        }
    }

    private func standing(_ session: ApplicationSession) -> ApplicationSession? { held?[session.instance.process].flatMap { entry in entry.session === session ? session : nil } }

    // --- [DIAGNOSTICS]

    nonisolated func diagnostics(
        of application: (url: URL, instance: ProcessInstance?)?, folders: [LogLine.Folder], since: Duration?, limit: Int, find: String?, matching: (String?) -> Bool
    ) async throws(AutomationError) -> DiagnosticsReport {
        let running = try application?.instance.map { (process: ProcessInstance) throws(AutomationError) -> RunningApplication in try instance(process, matching: matching) }
        let origin: (writes: (CrashReport) -> Bool, source: Result<LogEntry.Source, AutomationError>) =
            switch (running, application) {
            case (let running?, _): ({ report in report.isWritten(by: running.process) }, .success(.process(running.process)))
            case (nil, let application?):
                switch try AutomationError.catching({ try Installation(at: application.url) }) {
                case let installation where !matching(installation.identifier): throw .outsideClaim
                case let installation:
                    switch Bundle(url: installation.url).flatMap({ bundle in bundle.executableURL.map { executable in (bundle: bundle, executable: executable) } }) {
                    case let installed?: ({ report in report.isWritten(by: installed.bundle) }, .success(.executable(installed.executable)))
                    case nil: ({ _ in false }, .failure(AutomationError.absent))
                    }
                }
            case (nil, nil):
                ({ report in report.isWritten(by: Bundle.main) }, Result { () throws(AutomationError) -> LogEntry.Source in try .process(AutomationError.catching { try ProcessInstance.current() }) })
            }
        let earliest = [since.map { since in Date.now.addingTimeInterval(-(since / .seconds(1))) }, running?.launchDate].compactMap(\.self).max()
        let floor = earliest ?? .distantPast
        let reports = CrashReport.reports(since: floor, limit: limit, where: origin.writes)
        let sampled = running.map { running in Result { () throws(FileError) in try running.process.samples(since: floor) } } ?? .success([])
        let logs = LogLine.newest(in: folders, since: floor, limit: limit) { line in find.map { text in line.text.localizedCaseInsensitiveContains(text) } ?? true }
        let unified: EncodedResult<[LogEntry]> =
            switch origin.source {
            case .success(let source):
                EncodedResult(
                    await Result { () async throws(ProcessError) in try await LogEntry.history(of: source, since: floor, limit: limit, matching: find.map { text in .matching(text: text) } ?? .notable)
                    })
            case .failure(let failure): EncodedResult(Result<[LogEntry], AutomationError>.failure(failure))
            }
        return DiagnosticsReport(
            reports: reports.reports, samples: Array((sampled[case: \.success] ?? []).prefix(limit)), logs: logs.lines, unified: unified,
            unreadable: (reports.failures + logs.failures + [sampled[case: \.failure]].compactMap(\.self)).map { error in EncodedError(error, causes: .nested) })
    }

    private nonisolated func report() async {
        let logger = Logger(label: String(reflecting: SessionRegistry.self))
        do throws(FileError) {
            try await CrashReport.written(since: .now).forEach { found in
                switch found {
                case .success(let report):
                    let reached = (await held ?? [:]).filter { process, _ in report.isWritten(by: process) }.values.map(\.session)
                    await withDiscardingTaskGroup { group in reached.forEach { session in group.addTask { await session.emit(.reported(report: report)) } } }
                case .failure(let failure): logger.warning("Diagnostic report could not be read", error: failure)
                }
            }
        } catch { logger.warning("Diagnostic reports are no longer followed", error: error) }
    }

    // --- [STREAMS]

    nonisolated func states(
        of matching: @escaping @Sendable (NSRunningApplication) -> Bool
    ) -> some AsyncSequence<Result<OrderedDictionary<RunningApplication, TrackedState>, AutomationError>, Never> & Sendable {
        let (recounts, recount) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (relists, relist) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (workspace, center) = (NSWorkspace.shared, NSWorkspace.shared.notificationCenter)
        let tokens = [
            center.addObserver(of: workspace, for: NSWorkspace.DidActivateApplicationMessage.self) { _ in relist.yield() },
            center.addObserver(of: workspace, for: NSWorkspace.DidDeactivateApplicationMessage.self) { _ in relist.yield() }
        ]
        let running = workspace.observe(\.runningApplications) { _, _ in recount.yield() }
        let listing: @Sendable () -> Result<[InstanceState.Window], AutomationError> = { [connection] in
            connection.flatMap { connection in Result { () throws(AutomationError) in try InstanceState.Window.listed(in: connection) } }
        }
        let hosts = ServerConnection.statusItemHosts.keys.map { host in
            Result { () throws(AutomationError) -> AXObserverSession in
                let observer = try AutomationError.catching { try AXObserverSession(pid: host) { _, _, _ in recount.yield() } }
                let application = AXUIElementCreateApplication(host)
                let refusal = [NSAccessibility.Notification.layoutChanged, .uiElementDestroyed].map { name in observer.addNotification(name, for: application) }.first { answer in
                    ![.success, .notificationAlreadyRegistered].contains(answer)
                }
                return switch refusal {
                case nil: observer
                case let refused?: throw AutomationError(refused, process: host)
                }
            }
        }
        let observers = hosts.compactMap { host in host[case: \.success] }
        recount.onTermination = { _ in
            tokens.forEach { token in center.removeObserver(token) }
            running.invalidate()
            extendLifetime(observers)
        }
        let refusals = refused + hosts.compactMap { host in host[case: \.failure] }
        let responses = events(of: Self.responsiveness).results().compactMap { event -> Change? in
            switch event {
            case .success(.application(let pid, let isResponsive)): .responded(pid, isResponsive: isResponsive)
            case .success: nil
            case .failure(let failure): .refused(failure)
            }
        }
        let changes = merge(
            chain((refusals.map(Change.refused) + [.recount]).async, recounts.map { _ in Change.recount }),
            merge(
                relists.map { _ in AutomationError?.none }, events(of: Self.structural, bufferingPolicy: .bufferingNewest(1)).results().map { event in event[case: \.failure] },
                events(of: Self.geometry, bufferingPolicy: .bufferingNewest(1)).results().debounce(for: policy.geometryDebounce).map { event in event[case: \.failure] }
            ).map { failure in failure.map(Change.refused) ?? .relist },
            merge(
                responses,
                updates(for: matching).compactMap { update -> Change? in
                    switch update.message {
                    case nil: Change.released(update.instance)
                    case let message?: message.state.map { state in Change.watched(instance: update.instance, state: TrackedState(state: state, language: update.language)) }
                    }
                }))
        return changes.reductions(into: Inventory()) { [connection] inventory, change in
            switch change {
            case .recount:
                let windows = listing()
                inventory.counts =
                    switch connection {
                    case .success(let connection): await Result { () async throws(AutomationError) in try await InstanceState.Activity.statusItems(using: connection.accessibility) }
                    case .failure: .success([:])
                    }
                await inventory.list(windows, matching: matching)
            case .relist: await inventory.list(listing(), matching: matching)
            case .responded(let pid, let isResponsive):
                inventory.hear(pid, isResponsive: isResponsive)
                await inventory.list(listing(), matching: matching)
            case .refused(let failure): inventory.listed = .failure(failure)
            case .watched(let instance, let state): inventory.watched[instance] = state
            case .released(let instance): inventory.watched[instance] = inventory.watched[instance].flatMap { tracked in tracked.state.exited != nil ? tracked : nil }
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
                case .state, .signal: nil
                }
            }.forEach { arrived in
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
                }.forEach { session in
                    let (process, identity) = (session.instance.process, ObjectIdentifier(session))
                    group.addTask {
                        let language = await session.language
                        let messages = chain(await session.messages().map(Optional.some), [ApplicationSession.Message?.none].async)
                        await messages.prefix { _ in followed.withLock { active in active[process] == identity } }.forEach { message in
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

    private func sessions() -> some AsyncSequence<ApplicationSession, Never> & Sendable {
        chain(
            (held.map { active in Array(active.values) } ?? []).async.compactMap { entry -> ApplicationSession? in
                _ = await entry.ready.stream().first { _ in true }
                return await self.standing(entry.session)
            }, followers.stream())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LoginSession {
    static func changes(from sessions: SessionRegistry) -> some AsyncSequence<Result<Self, AutomationError>, Never> & Sendable {
        let observed = Result { () throws(DesktopError) in try changes() }
        let watched = (try? observed.get()).map { changes in [changes] } ?? []
        let refused: [Result<Self, AutomationError>] =
            switch observed {
            case .success: []
            case .failure(let error): [.failure(AutomationError(error))]
            }
        return merge(
            refused.async, watched.async.flatMap { changes in changes.map(Result<Self, AutomationError>.success) },
            sessions.events(of: [.secureInputEnabled, .secureInputDisabled]).results().map { event in event.map { _ in Self.current() } })
    }

    @discardableResult static func require(waking limit: Duration = .seconds(5)) async throws(AutomationError) -> Self {
        let session = current()
        return switch session.availability {
        case .available: session
        case .notOnConsole: throw .notOnConsole
        case .screenLocked: throw .screenLocked
        case .displayAsleep:
            switch limit > .zero ? await woke(within: limit) : false {
            case true: try await require(waking: .zero)
            case false: throw .displayAsleep
            }
        }
    }

    private static func woke(within limit: Duration) async -> Bool {
        do {
            let activity = try UserActivity(reason: String(reflecting: Self.self))
            let sessions = try changes()
            let woken = await Task.withDeadline(in: limit) { await sessions.contains { session in session.availability != .displayAsleep } }
            extendLifetime(activity)
            return woken == true
        } catch { return false }
    }
}
