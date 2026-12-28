internal import AccessibilityControl
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
public import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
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
        let language: Locale.Language?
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

    private enum Owner: Hashable, Sendable {
        case retained
        case borrower(UUID)
    }

    private struct HeldSession: Sendable {
        let session: ApplicationSession
        let ready = Deferred<Void, AutomationError>()
        let ended = Deferred<Void, Never>()
        let stop = AsyncStream<Void>.makeStream()
        var owners: Set<Owner> = []

        func retireIfUnused() async {
            switch owners.isEmpty {
            case true:
                stop.continuation.finish()
                _ = await ended.outcome()
            case false: ()
            }
        }
    }

    private struct Inventory: Sendable {
        struct Input: Sendable {
            let serial: ProcessSerial?
            var isPending: Result<Bool, AutomationError>
        }

        var inputs: [ProcessInstance: Input] = [:]
        private var windows: [ProcessInstance: [InstanceState.Window]] = [:]
        private var watchFailure: AutomationError?
        private var menuBarWindows: [pid_t: Set<CGWindowID>] = [:]
        private var counts: (observed: [ProcessInstance: Int], failure: AutomationError?)?
        private var statusObservers: [ProcessInstance: ApplicationSession.Subscriptions] = [:]
        var listed: Result<OrderedDictionary<RunningApplication, InstanceState>, AutomationError> = .success([:])
        var watched: OrderedDictionary<RunningApplication, TrackedState> = [:]

        var tracked: Result<OrderedDictionary<RunningApplication, TrackedState>, AutomationError> {
            listed.map { listed in
                listed.mapValues { state in TrackedState(state: state, language: nil) }.merging(watched) { inventoried, followed in
                    switch (inventoried.state.running, followed.state.running) {
                    case (let counted?, let activity?):
                        .init(
                            state: .running(
                                .init(
                                    status: activity.status, active: activity.active, windows: activity.windows, usage: activity.usage, statusItems: counted.statusItems,
                                    statusItemFailure: counted.statusItemFailure, windowFailure: counted.windowFailure, inputFailure: counted.inputFailure)), language: followed.language)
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
            switch inputs.keys.first(where: { process in process.pid == pid && !process.hasExited }) {
            case let process?: inputs[process]?.isPending = .success(!isResponsive)
            case nil: ()
            }
        }

        private mutating func recount(using connection: ServerConnection, changes: AsyncStream<Void>.Continuation) async {
            let items = await connection.statusItems(in: menuBarWindows, priority: .low)
            let hosts = Set(items.values.compactMap(\.host).filter { !$0.hasExited })
            let names: [NSAccessibility.Notification] = [.layoutChanged, .uiElementDestroyed]
            let previous = statusObservers
            let logger = Logger(label: String(reflecting: SessionRegistry.self))
            previous.keys.filter { !hosts.contains($0) }.forEach { previous[$0]?.observer.invalidate() }
            let watched = await hosts.concurrentMap { host async -> (ProcessInstance, ApplicationSession.Subscriptions)? in
                do throws(AccessibilityError) {
                    var session: ApplicationSession.Subscriptions =
                        switch previous[host] {
                        case let held? where !held.ended.isResolved: held
                        default: try await .init(connection.accessibility.worker(for: host), ending: { changes.yield() }) { _ in changes.yield() }
                        }
                    let installed = names.filter(session.receives)
                    let errors = await session.update(names, retryUnsupported: installed.isEmpty)
                    errors.forEach { logger.notice("status item registration", error: AutomationError($0, process: host)) }
                    let subscribed = names.filter(session.receives)
                    switch subscribed {
                    case installed: ()
                    default: changes.yield()
                    }
                    return subscribed.first.map { _ in (host, session) }
                } catch {
                    logger.notice("status item observer", error: error)
                    return nil
                }
            }
            statusObservers = Dictionary(uniqueKeysWithValues: watched.compactMap { $0 })
            counts = await InstanceState.Activity.statusItemCounts(items)
        }

        mutating func list(
            _ connection: Result<ServerConnection, AutomationError>, observing registration: Result<ServerConnection.Notifications, AutomationError>, changes: AsyncStream<Void>.Continuation,
            recounting: Bool = false, matching: (NSRunningApplication) -> Bool
        ) async {
            do throws(AutomationError) {
                let instances = try await AutomationError.catching { try await RunningApplication.all { application in application.activationPolicy != .prohibited && matching(application) } }
                let windowFailure: AutomationError?
                let statusItemAvailability: AutomationError?
                do throws(AutomationError) {
                    let server = try connection.get()
                    let catalog = try AutomationError.catching { try server.windows(reading: [.spaces, .title]) }
                    let subscription: AutomationError?
                    do throws(AutomationError) {
                        let events = try registration.get()
                        try AutomationError.catching { try events.watch(Set(catalog.ids)) }
                        subscription = nil
                    } catch { subscription = error }
                    let bars = catalog.menuBarWindows
                    switch bars {
                    case menuBarWindows where !recounting && counts != nil: ()
                    default:
                        menuBarWindows = bars
                        await recount(using: server, changes: changes)
                    }
                    let owned = Dictionary(grouping: try InstanceState.Window.listed(in: server, among: catalog)) { $0.owner }
                    windows = Dictionary(uniqueKeysWithValues: instances.compactMap { instance in owned[instance.process.pid].map { (instance.process, $0) } })
                    statusItemAvailability = counts?.failure
                    windowFailure = AutomationError([subscription, watchFailure])
                } catch {
                    let live = Set(instances.map { $0.process })
                    windows = windows.filter { process, _ in live.contains(process) }
                    statusItemAvailability = error
                    windowFailure =
                        switch registration {
                        case .success: AutomationError([error, watchFailure])
                        case .failure(let failure): AutomationError([error, failure, watchFailure])
                        }
                }
                let read = instances.map { instance in (instance, input(of: instance.process)) }.filter { $0.0.isAlive }
                inputs = Dictionary(uniqueKeysWithValues: read.map { instance, input in (instance.process, input) })
                let present = OrderedDictionary(
                    uniqueKeys: read.map { $0.0 },
                    values: read.map { instance, input -> InstanceState in
                        let observed = counts?.observed[instance.process]
                        let statusItems: Result<Int, AutomationError>? = observed.map(Result.success) ?? statusItemAvailability.map(Result.failure) ?? counts.map { _ in .success(0) }
                        let (status, inputFailure): (InstanceState.Activity.Status, AutomationError?) =
                            switch input.isPending {
                            case .success(true): (.init(stall: .windowServer, thread: Result { () throws(Errno) in try MainThread(of: instance.process).state }), nil)
                            case .success(false): (.init(ready: instance.isFinishedLaunching), nil)
                            case .failure(let failure): (.init(ready: instance.isFinishedLaunching), failure)
                            }
                        return .running(
                            .init(
                                status: status, active: instance.isActive, windows: windows[instance.process] ?? [], usage: nil, statusItems: statusItems,
                                statusItemFailure: observed.flatMap { _ in statusItemAvailability }, windowFailure: windowFailure, inputFailure: inputFailure))
                    })
                listed = .success(present)
                watched.removeAll { instance, tracked in tracked.state.exited != nil && present[instance] == nil }
            } catch { listed = .failure(error) }
        }

        mutating func recordWatchFailure(_ failure: AutomationError) { watchFailure = failure }
    }

    private static let applicationChanges = WindowServerNotification.windows.union([.activeSpaceChanged, .applicationUnresponsive, .applicationResponsive])

    private var held: OrderedDictionary<ProcessInstance, HeldSession>? = [:]
    private let pending = AsyncStream<HeldSession>.makeStream()
    private let admissions = AsyncLock(keyedBy: ProcessInstance.self)
    private let launches = AsyncLock(keyedBy: String.self)
    private let followers = Broadcast<ApplicationSession>()
    private let connection: Result<ServerConnection, AutomationError>
    private let tables: URL
    private let policy: SessionPolicy
    nonisolated let foregroundGrant: ForegroundGrant
    nonisolated let dictionaries: ScriptingDictionaries
    private init(connection: Result<ServerConnection, AutomationError>, tables: URL, foregroundGrant: ForegroundGrant, dictionaries: ScriptingDictionaries, policy: SessionPolicy) {
        (self.connection, self.tables, self.foregroundGrant, self.dictionaries, self.policy) = (connection, tables, foregroundGrant, dictionaries, policy)
    }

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
        let missing: [PrivacyError] =
            switch policy.accessibility {
            case .allApplications: await Permission.request([.accessibility])
            case .attachedApplications: []
            }
        let stale = Result { () throws(AutomationError) in
            try AutomationError.catching {
                try (tables.ifPresent { try FileManager.default.contentsOfDirectory(at: tables, includingPropertiesForKeys: nil) } ?? []).filter { table in
                    ProcessInstance(rawValue: table.lastPathComponent).map(\.hasExited) ?? true
                }.forEach(FileManager.default.removeItem(at:))
            }
        }
        let recovered = [stale, armed, Result(catching: grant.recover)].compactMap { outcome -> AutomationError? in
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
                let nonnegative =
                    [policy.handleLimit, policy.walkBudget, policy.lineageLimit, policy.maxProjectedAttributes, policy.menuWalkDepth].map(Double.init) + [
                        Double(policy.windowFrameMatchTolerance), policy.geometryDebounce / .seconds(1), policy.observationRest
                    ]
                let positive = [policy.messagingTimeout, policy.foregroundHoldLimit, policy.recordingTimeout].map { $0 / .seconds(1) }
                let invalid = nonnegative.first { !$0.isFinite || $0 < 0 } ?? positive.first { $0 <= 0 }
                return switch invalid {
                case let value?: throw .invalidValue(.number(value))
                case nil: try AutomationError.catching { try ServerConnection(accessibility: .init(messagingTimeout: policy.messagingTimeout)) }
                }
            }, tables: tables, foregroundGrant: grant, dictionaries: policy.dictionaries, policy: policy)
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
        await connection[case: \.success]?.finish()
    }

    private func finish() {
        held.take()?.values.forEach { entry in
            entry.ready.resolve(with: .failure(.cancelled))
            entry.stop.continuation.finish()
        }
        pending.continuation.finish()
        followers.finish()
    }

    private func observe(_ entry: HeldSession) async {
        let process = entry.session.instance.process
        await entry.session.observe(until: entry.stop.stream, receiving: Self.applicationChanges) { entry.ready.resolve() }
        held?[process] = nil
        let failure: AutomationError =
            switch held {
            case nil: .cancelled
            case .some: .system(.noSuchProcess)
            }
        entry.ready.resolve(with: .failure(failure))
        entry.ended.resolve()
    }

    // --- [WINDOW_SERVER]

    fileprivate nonisolated func notifications(for kinds: Set<WindowServerNotification>) -> Result<ServerConnection.Notifications, AutomationError> {
        connection.flatMap { server in Result { () throws(WindowServerError) in try server.notifications(for: kinds) }.mapError(AutomationError.init) }
    }

    // --- [SCRIPTING]

    public nonisolated func scriptingDictionary(
        of installation: Installation, instance selected: ProcessInstance? = nil, prompting: Bool = false, within limit: Duration? = nil
    ) async throws(AutomationError) -> ScriptingDictionary {
        let deadline = ContinuousClock.now.advanced(by: limit ?? foregroundGrant.limit)
        switch selected {
        case let process?:
            let app = try instance(process, matching: { $0 == installation.identifier })
            return try await AutomationError.catching { try await dictionaries.dictionary(of: app, in: installation, prompting: prompting, by: deadline) }
        case nil where prompting: throw .event(.invalidData)
        case nil: return try await AutomationError.catching { try await dictionaries.dictionary(of: installation, by: deadline) }
        }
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
        return try await withSession(for: app, retaining: false, body)
    }

    nonisolated func withSession<Value>(
        for process: ProcessInstance, matching: (String?) -> Bool, retaining: Bool = false, _ body: (ApplicationSession) async throws(AutomationError) -> Value
    ) async throws(AutomationError) -> Value { try await withSession(for: instance(process, matching: matching), retaining: retaining, body) }

    private nonisolated func withSession<Value>(
        for app: RunningApplication, retaining: Bool, _ body: (ApplicationSession) async throws(AutomationError) -> Value
    ) async throws(AutomationError) -> Value {
        let owner = Owner.borrower(UUID())
        let owners: Set<Owner> =
            switch retaining {
            case true: [.retained, owner]
            case false: [owner]
            }
        let session = try await attach(app, for: owners)
        defer { await detach(app.process, owner: owner, matching: session) }
        try AutomationError.checkCancellation()
        return try await body(session)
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

    @discardableResult func activeConnection() throws(AutomationError) -> ServerConnection {
        switch (held, Task.isCancelled) {
        case (.some, false): try connection.get()
        default: throw .cancelled
        }
    }

    private func attach(bundleIdentifier identifier: String) async throws(AutomationError) -> ApplicationSession {
        let running = try await matchingBundle(identifier)
        try activeConnection()
        switch running {
        case let application?: return try await session(for: application)
        case nil: ()
        }
        let installation =
            switch try AutomationError.catching({ try Installation(bundleIdentifier: identifier) }) {
            case let installed?: installed
            case nil: throw .absent
            }
        let launch = try await foregroundGrant.holding(excluding: installation.runs) { () async throws(AutomationError) in
            try activeConnection()
            return try await AutomationError.catching {
                try await installation.open { configuration in
                    configuration.activates = false
                    configuration.promptsUserIfNeeded = false
                    configuration.addsToRecentItems = false
                }
            }
        }
        return switch (launch.value, launch.released) {
        case (.success(let instance), nil): try await session(for: instance)
        case (.success, let failure?): throw failure
        case (.failure(let failure), let released): throw failure.adding([released])
        }
    }

    public nonisolated func session(for instance: RunningApplication) async throws(AutomationError) -> ApplicationSession { try await attach(instance, for: [.retained]) }

    private func attach(_ instance: RunningApplication, for owners: Set<Owner>) async throws(AutomationError) -> ApplicationSession {
        let process = instance.process
        return try await admissions.withLock(for: process) { () async throws(AutomationError) in
            try activeConnection()
            let entry =
                switch held?[process] {
                case let existing? where existing.session.instance == instance: existing
                case nil where instance.isAlive: try await start(instance)
                default: throw AutomationError.system(.noSuchProcess)
                }
            do throws(AutomationError) {
                try await entry.ready.value()
                try await entry.session.requireOpen()
                try activeConnection()
                switch held?[process]?.session {
                case let current? where current === entry.session:
                    held?[process]?.owners.formUnion(owners)
                    switch entry.owners.isEmpty {
                    case true: followers.yield(current)
                    case false: ()
                    }
                    return current
                default: throw .system(.noSuchProcess)
                }
            } catch {
                await withTaskCancellationShield { await entry.retireIfUnused() }
                throw error
            }
        }
    }

    private func start(_ instance: RunningApplication) async throws(AutomationError) -> HeldSession {
        switch policy.accessibility {
        case .attachedApplications: await Permission.request([.accessibility(of: [instance.bundleIdentifier].compactMap(\.self))], forResponsibleProcess: true)
        case .allApplications: ()
        }
        let connection = try activeConnection()
        let session = try AutomationError.catching {
            try ApplicationSession(instance, connection: connection, tables: tables, policy: policy, foregroundGrant: foregroundGrant, dictionaries: dictionaries)
        }
        let entry = HeldSession(session: session)
        held?[instance.process] = entry
        pending.continuation.yield(entry)
        return entry
    }

    public nonisolated func release(_ session: ApplicationSession) async { await detach(session.instance.process, owner: .retained, matching: session) }

    nonisolated func release(_ process: ProcessInstance) async { await detach(process, owner: .retained, matching: nil) }

    private func detach(_ process: ProcessInstance, owner: Owner, matching session: ApplicationSession?) async {
        await withTaskCancellationShield {
            _ = try? await admissions.withLock(for: process) { () async throws(CancellationError) in
                switch held?[process] {
                case let entry? where session == nil || entry.session === session:
                    held?[process]?.owners.remove(owner)
                    await held?[process]?.retireIfUnused()
                default: ()
                }
            }
        }
    }

    nonisolated func instance(_ process: ProcessInstance, matching: (String?) -> Bool) throws(AutomationError) -> RunningApplication {
        switch Result(catching: { () throws(ApplicationError) in try RunningApplication(process) }) {
        case .success(let found) where matching(found.bundleIdentifier): found
        case .success: throw .outsideClaim
        case .failure(let error) where [.notRunning, .system(.noSuchProcess)].contains(error): throw AutomationError.absent
        case .failure(let error): throw AutomationError(error)
        }
    }

    // --- [DIAGNOSTICS]

    nonisolated func diagnostics(
        of application: (url: URL, instance: ProcessInstance?)?, folders: [LogLine.Folder], since: Duration?, limit: Int, find: String?, matching: (String?) -> Bool
    ) async throws(AutomationError) -> DiagnosticsReport {
        let now = Date.now
        let selected = application?.instance
        let running = try selected.flatMap { process throws(AutomationError) -> RunningApplication? in
            do throws(AutomationError) { return try instance(process, matching: matching) } catch where error == .absent && process.hasExited { return nil }
        }
        let origin: (writes: (CrashReport) -> Bool, source: Result<LogEntry.Source, AutomationError>) =
            switch (running, application) {
            case (let running?, _): ({ report in (report.launched != nil || report.date <= now) && report.isWritten(by: running.process) }, .success(.process(running.process)))
            case (nil, let application?):
                switch try AutomationError.catching({ try Installation(at: application.url) }) {
                case let installation where !matching(installation.identifier): throw .outsideClaim
                case let installation:
                    switch (Bundle(url: installation.url), selected) {
                    case (let bundle?, let process?): ({ report in report.launched != nil && report.isWritten(by: process) && report.isWritten(by: bundle) }, .failure(.system(.noSuchProcess)))
                    case (let bundle?, nil): ({ report in report.isWritten(by: bundle) }, bundle.executableURL.map { .success(.executable($0)) } ?? .failure(.absent))
                    case (nil, _): ({ _ in false }, .failure(.absent))
                    }
                }
            case (nil, nil):
                ({ report in report.isWritten(by: Bundle.main) }, Result { () throws(AutomationError) -> LogEntry.Source in try .process(AutomationError.catching { try ProcessInstance.current() }) })
            }
        let floor = max(since.map { now.addingTimeInterval(-($0 / .seconds(1))) } ?? .distantPast, selected?.startDate ?? .distantPast)
        let reports = CrashReport.reports(since: floor, limit: limit) { report in report.date >= floor && origin.writes(report) }
        let sampled = selected.map { process in Result { () throws(FileError) in try process.samples(since: floor) } } ?? .success([])
        let logs = LogLine.newest(in: folders, since: floor, limit: limit) { line in find.map { text in line.text.localizedCaseInsensitiveContains(text) } ?? true }
        let unified: EncodedResult<[LogEntry]> =
            switch origin.source {
            case .success(let source):
                EncodedResult(
                    await Result { () async throws(AutomationError) -> [LogEntry] in
                        let entries = try await AutomationError.catching {
                            try await LogEntry.history(of: source, since: floor, limit: limit, matching: find.map { text in .matching(text: text) } ?? .notable)
                        }
                        return switch selected {
                        case let process? where try AutomationError.catching({ try process.presence() }) != .living: throw .system(.noSuchProcess)
                        default: entries
                        }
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
                    let now = Date.now
                    let reached =
                        await held?.values.map(\.session).filter { session in
                            let process = session.instance.process
                            return report.isWritten(by: process) && (report.launched != nil || report.date <= now && Result(catching: process.presence) == .success(.living))
                        } ?? []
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
        let (geometry, moved) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (workspace, center) = (NSWorkspace.shared, NSWorkspace.shared.notificationCenter)
        let tokens = [
            center.addObserver(of: workspace, for: NSWorkspace.DidLaunchApplicationMessage.self) { _ in recount.yield() },
            center.addObserver(of: workspace, for: NSWorkspace.DidActivateApplicationMessage.self) { _ in relist.yield() },
            center.addObserver(of: workspace, for: NSWorkspace.DidDeactivateApplicationMessage.self) { _ in relist.yield() }
        ]
        let running = workspace.observe(\.runningApplications) { _, _ in recount.yield() }
        recount.onTermination = { _ in
            tokens.forEach { token in center.removeObserver(token) }
            running.invalidate()
        }
        let registration = notifications(for: Self.applicationChanges)
        let events = registration[case: \.success]
        let responses = [events].compactMap(\.self).async.flatMap { source in source.results() }.compactMap { event -> Change? in
            switch event {
            case .success(.application(let pid, let isResponsive)): return .responded(pid, isResponsive: isResponsive)
            case .success(.window(_, .moved)), .success(.window(_, .resized)), .success(.window(_, .addedToSpace)), .success(.window(_, .removedFromSpace)): moved.yield()
            case .success: relist.yield()
            case .failure(let failure): return .refused(AutomationError(failure))
            }
            return nil
        }
        let changes = merge(
            chain([.recount].async, recounts.map { _ in Change.recount }), merge(relists, geometry.debounce(for: policy.geometryDebounce)).map { _ in Change.relist },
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
            case .recount: await inventory.list(connection, observing: registration, changes: recount, recounting: true, matching: matching)
            case .relist: await inventory.list(connection, observing: registration, changes: recount, matching: matching)
            case .responded(let pid, let isResponsive):
                inventory.hear(pid, isResponsive: isResponsive)
                await inventory.list(connection, observing: registration, changes: recount, matching: matching)
            case .refused(let failure):
                inventory.recordWatchFailure(failure)
                await inventory.list(connection, observing: registration, changes: recount, matching: matching)
            case .watched(let instance, let state): inventory.watched[instance] = state
            case .released(let instance): inventory.watched[instance] = inventory.watched[instance].flatMap { tracked in tracked.state.exited != nil ? tracked : nil }
            }
        }.map(\.tracked).removeDuplicates().buffer(policy: .bufferingLatest(1))
    }

    nonisolated func reports(of matching: @escaping @Sendable (NSRunningApplication) -> Bool) -> some AsyncSequence<Reports, Never> & Sendable {
        let pending = Mutex(Reports())
        let (pulls, pull) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let holding = Task {
            await updates(for: matching).compactMap(\.message).forEach { message in
                let arrived = pending.withLock { batch in
                    switch message {
                    case .event(let event): batch.events.append(.success(event))
                    case .failure(let failure): batch.events.append(.failure(failure))
                    case .observation(let snapshot):
                        batch.observations.removeAll { ($0.instance, $0.observation.container) == (snapshot.instance, snapshot.observation.container) }
                        batch.observations.append(snapshot)
                    case .state, .signal: return false
                    }
                    return true
                }
                switch arrived {
                case true: pull.yield()
                case false: ()
                }
            }
            pull.finish()
        }
        pull.onTermination = { _ in holding.cancel() }
        return pulls.map { _ in pending.withLock { batch in exchange(&batch, with: Reports()) } }.filter { batch in !batch.events.isEmpty || !batch.observations.isEmpty }
    }

    nonisolated func updates(for matching: @escaping @Sendable (NSRunningApplication) -> Bool) -> some AsyncSequence<Update, Never> & Sendable {
        let (updates, delivery) = AsyncStream<Update>.makeStream()
        let following = Task {
            let followed = Mutex<[ProcessInstance: ApplicationSession]>([:])
            await withDiscardingTaskGroup { group in
                await sessions().filter { matching($0.instance.application) }.forEach { session in
                    let process = session.instance.process
                    followed.withLock { $0[process] = session }
                    group.addTask {
                        let messages = chain(await session.messages().map(Optional.some), [ApplicationSession.Message?.none].async)
                        await messages.forEach { message in
                            let language: Locale.Language? =
                                switch message {
                                case .state?: await session.language
                                default: nil
                                }
                            followed.withLock { active in
                                switch active[process] {
                                case let current? where current === session:
                                    delivery.yield(Update(instance: session.instance, message: message, language: language))
                                    active[process] = message.map { _ in current }
                                default: ()
                                }
                            }
                        }
                    }
                }
            }
            delivery.finish()
        }
        delivery.onTermination = { _ in following.cancel() }
        return updates
    }

    private func sessions() -> AsyncStream<ApplicationSession> { followers.stream(initial: held?.values.filter { !$0.owners.isEmpty }.map(\.session) ?? []) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LoginSession {
    static func changes(from sessions: SessionRegistry) -> some AsyncSequence<Result<Self, AutomationError>, Never> & Sendable {
        let observed = Result { () throws(DesktopError) in try changes() }
        let secure = sessions.notifications(for: [.secureInputEnabled, .secureInputDisabled])
        let watched = [observed[case: \.success]].compactMap(\.self)
        let events = [secure[case: \.success]].compactMap(\.self)
        let refused: [Result<Self, AutomationError>] = [observed[case: \.failure].map(AutomationError.init), secure[case: \.failure]].compactMap(\.self).map(Result.failure)
        return merge(
            refused.async, watched.async.flatMap { changes in changes.map(Result<Self, AutomationError>.success) },
            events.async.flatMap { changes in changes.results().map { event in event.mapError(AutomationError.init).map { _ in Self.current() } } })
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
