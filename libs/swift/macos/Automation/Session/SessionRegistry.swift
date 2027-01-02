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
internal import MacOSSPI
internal import OrderedCollections
internal import Privacy
public import Processes
internal import Search
internal import Synchronization
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public actor SessionRegistry {
    public enum Target: Sendable {
        case instance(ProcessInstance)
        case bundleIdentifier(String)
    }

    struct TrackedState: Equatable, Sendable {
        let state: InstanceState
        let language: Locale.Language?
        let referenceScope: UUID?
    }

    struct Reports: Sendable {
        var events: [(referenceScope: UUID, read: Result<InstanceEvent, AutomationError>)] = []
        private(set) var observations: [Int: (referenceScope: UUID, snapshot: ApplicationSession.SessionSnapshot)] = [:]
        private var positions: [ProcessInstance: [Locator: Int]] = [:]
        private var next = 0

        var isEmpty: Bool { events.isEmpty && observations.isEmpty }

        mutating func append(_ message: ApplicationSession.Message, referenceScope: UUID) {
            switch message {
            case .event(let event): events.append((referenceScope, .success(event)))
            case .failure(let failure): events.append((referenceScope, .failure(failure)))
            case .observation(let snapshot):
                let previous = positions[snapshot.instance, default: [:]].updateValue(next, forKey: snapshot.observation.container)
                observations = observations.filter { position, prior in position != previous || prior.referenceScope != referenceScope || !prior.snapshot.continues(as: snapshot) }
                observations[next] = (referenceScope, snapshot)
                next += 1
            case .state, .signal: return
            }
        }
    }

    struct DiagnosticsReport: Encodable, Sendable {
        let reports: [CrashReport]
        let samples: [URL]
        let logs: [FileLogLine]
        let unified: EncodedResult<[LogEntry]>
        let unreadable: [EncodedError]
    }

    enum Change: Equatable, Sendable {
        case recount
        case relist
        case responded(pid_t, isResponsive: Bool)
        case refused(AutomationError)
        case watched(instance: RunningApplication, state: TrackedState)
        case released(RunningApplication, referenceScope: UUID)
    }

    enum Owner: Hashable, Sendable {
        case retained
        case borrower(UUID)
    }

    struct HeldSession<Session: Actor>: Sendable {
        let session: Session
        let ready = Deferred<Void, AutomationError>()
        let ended = Deferred<Void, Never>()
        let stop = AsyncStream<Void>.makeStream()
        var owners: Set<Owner> = []

        nonisolated(nonsending) static func attach(
            _ existing: Self?, starting start: () async throws(AutomationError) -> Self, admitting admit: (Self) async throws(AutomationError) -> Void
        ) async throws(AutomationError) -> Session {
            let entry =
                switch existing {
                case let held?: held
                case nil: try await start()
                }
            do throws(AutomationError) {
                try await entry.ready.value()
                try await admit(entry)
                return entry.session
            } catch {
                await withTaskCancellationShield { await entry.unused?.retire() }
                throw error
            }
        }

        static func detach(_ owner: Owner, for process: ProcessInstance, matching session: Session? = nil, from held: inout OrderedDictionary<ProcessInstance, Self>?) -> Self? {
            switch held?[process] {
            case let entry? where session == nil || entry.session === session:
                held?[process]?.owners.remove(owner)
                return held?[process]
            case .some, nil: return nil
            }
        }

        func claim(_ claimed: Set<Owner>, for process: ProcessInstance, in held: inout OrderedDictionary<ProcessInstance, Self>?) throws(AutomationError) -> Bool {
            let current = try AutomationError.require(held?[process].flatMap { $0.session === session ? $0 : nil }, or: .system(.noSuchProcess))
            held?[process]?.owners.formUnion(claimed)
            return current.owners.isEmpty && !claimed.isEmpty
        }

        func finish(for process: ProcessInstance, in held: inout OrderedDictionary<ProcessInstance, Self>?) {
            ready.resolve(with: .failure(held == nil ? .cancelled : .system(.noSuchProcess)))
            let kept = held?[process]?.session === session ? nil : held?[process]
            held?[process] = kept
            ended.resolve()
        }

        var unused: Self? { owners.isEmpty ? self : nil }

        func retire() async {
            stop.continuation.finish()
            _ = await ended.wait()
        }
    }

    struct Inventory: Sendable {
        struct Input: Sendable {
            let serial: ProcessSerial?
            var isPending: Result<Bool, AutomationError>
        }

        private var inputs: [ProcessInstance: Input] = [:]
        private(set) var windows: [ProcessInstance: [InstanceState.Window]] = [:]
        private var watchFailure: AutomationError?
        private var menuBarWindows: [pid_t: Set<CGWindowID>] = [:]
        private var counts: (observed: [ProcessInstance: Int], failure: AutomationError?)?
        private var statusObservers: [ProcessInstance: ApplicationSession.Subscriptions] = [:]
        private var listed: Result<OrderedDictionary<RunningApplication, InstanceState>, AutomationError> = .success([:])
        private var watched: OrderedDictionary<RunningApplication, TrackedState> = [:]

        var tracked: Result<OrderedDictionary<RunningApplication, TrackedState>, AutomationError> {
            listed.map { listed in
                listed.mapValues { state in TrackedState(state: state, language: nil, referenceScope: nil) }.merging(watched) { inventoried, followed in
                    switch (inventoried.state.running, followed.state.running) {
                    case (let counted?, var activity?):
                        activity.statusItems = counted.statusItems
                        activity.statusItemFailure = counted.statusItemFailure
                        activity.windowFailure = counted.windowFailure
                        activity.inputFailure = counted.inputFailure
                        return TrackedState(state: .running(activity), language: followed.language, referenceScope: followed.referenceScope)
                    case (nil, _), (_, nil): return followed
                    }
                }
            }
        }

        static func states(
            on operations: AsyncStream<@Sendable () async -> Void>.Continuation, reports: AsyncStream<Void>.Continuation,
            _ body: @escaping @Sendable (inout Self, AsyncStream<Result<OrderedDictionary<RunningApplication, TrackedState>, AutomationError>>.Continuation) async -> Void
        ) -> AsyncStream<Result<OrderedDictionary<RunningApplication, TrackedState>, AutomationError>> {
            let (states, output) = AsyncStream<Result<OrderedDictionary<RunningApplication, TrackedState>, AutomationError>>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let stop = Deferred<Void, Never>()
            output.onTermination = { _ in
                stop.resolve()
                reports.finish()
            }
            let enqueued = operations.yield {
                await Task.race {
                    var inventory = Self()
                    await body(&inventory, output)
                    await withTaskCancellationShield { await inventory.retire() }
                } against: {
                    await stop.outcome()
                }
                output.finish()
            }
            return enqueued.isTerminated ? AsyncStream { $0.finish() } : states
        }

        mutating func produce(
            _ changes: some AsyncSequence<Change, Never>, to output: AsyncStream<Result<OrderedDictionary<RunningApplication, TrackedState>, AutomationError>>.Continuation,
            applying apply: (inout Self, Change) async -> Result<OrderedDictionary<RunningApplication, TrackedState>, AutomationError>
        ) async {
            var iterator = chain(CollectionOfOne(Change.recount).async, changes).makeAsyncIterator()
            var delivered: Result<OrderedDictionary<RunningApplication, TrackedState>, AutomationError>?
            var isRead = true
            while isRead, let change = await iterator.next(isolation: #isolation), !Task.isCancelled {
                let next = await apply(&self, change)
                isRead = exchange(&delivered, with: next) == next || !output.yield(next).isTerminated
            }
        }

        mutating func apply(
            _ change: Change, using connection: Result<ServerConnection, AutomationError>, observing registration: Result<ServerConnection.Notifications, AutomationError>,
            changed: @escaping @Sendable () -> Void, matching: (NSRunningApplication) -> Bool
        ) async -> Result<OrderedDictionary<RunningApplication, TrackedState>, AutomationError> {
            switch change {
            case .watched(let instance, let state): watched[instance] = state
            case .released(let instance, let scope): watched[instance] = watched[instance].flatMap { tracked in tracked.referenceScope == scope && tracked.state.exited == nil ? nil : tracked }
            case .responded(let pid, let isResponsive):
                inputs.keys.filter { process in process.pid == pid && !process.hasExited }.forEach { inputs[$0]?.isPending = .success(!isResponsive) }
                await relist(using: connection, observing: registration, changed: changed, matching: matching)
            case .refused(let failure):
                watchFailure = failure
                await relist(using: connection, observing: registration, changed: changed, matching: matching)
            case .relist: await relist(using: connection, observing: registration, changed: changed, matching: matching)
            case .recount: await relist(recounting: true, using: connection, observing: registration, changed: changed, matching: matching)
            }
            return tracked
        }

        private mutating func relist(
            recounting: Bool = false, using connection: Result<ServerConnection, AutomationError>, observing registration: Result<ServerConnection.Notifications, AutomationError>,
            changed: @escaping @Sendable () -> Void, matching: (NSRunningApplication) -> Bool
        ) async {
            do throws(AutomationError) {
                let instances = try await AutomationError.catching { try await RunningApplication.all { application in application.activationPolicy != .prohibited && matching(application) } }
                let catalog = connection.flatMap { server in
                    Result { () throws(AutomationError) in try AutomationError.catching { (server: server, records: try server.windows(reading: [.spaces, .title])) } }
                }
                let subscription =
                    registration.failure
                    ?? registration.success.flatMap { events in
                        catalog.success.flatMap { listed in AutomationError.failure { () throws(AutomationError) in try AutomationError.catching { try events.watch(Set(listed.records.ids)) } } }
                    }
                counts =
                    switch catalog {
                    case .success(let listed) where recounting || counts == nil || listed.records.menuBarWindows != menuBarWindows:
                        await recount(listed.records.menuBarWindows, using: listed.server, changed: changed)
                    case .success, .failure: counts
                    }
                let rows = catalog.flatMap { listed in Result { () throws(AutomationError) in try InstanceState.Window.listed(in: listed.server, among: listed.records) } }
                updateWindows(rows.success, for: instances.map(\.process))
                let statusItemAvailability = AutomationError([rows.failure, counts?.failure])
                let windowFailure = AutomationError([rows.failure, subscription, watchFailure])
                let isObserved = subscription == nil && watchFailure == nil
                inputs = isObserved ? inputs : [:]
                let read = instances.map { instance in
                    (instance, input(of: instance.process, serial: ProcessSerial.of(instance.process.pid)) { serial throws(WindowServerError) in try serial.pendingEventAge() })
                }.filter { $0.0.isAlive }
                inputs = isObserved ? Dictionary(uniqueKeysWithValues: read.map { instance, input in (instance.process, input) }) : [:]
                let present = OrderedDictionary(
                    uniqueKeysWithValues: read.map { instance, input -> (RunningApplication, InstanceState) in
                        let observed = counts?.observed[instance.process]
                        let statusItems: Result<Int, AutomationError>? = observed.map(Result.success) ?? statusItemAvailability.map(Result.failure) ?? counts.map { _ in .success(0) }
                        let status: InstanceState.Activity.Status =
                            input.isPending == .success(true)
                            ? .init(stall: .windowServer, thread: Result { () throws(Errno) in try MainThread(of: instance.process).state }) : .init(ready: instance.isFinishedLaunching)
                        let activity = InstanceState.Activity(
                            status: status, active: instance.isActive, windows: windows[instance.process] ?? [], usage: nil, statusItems: statusItems,
                            statusItemFailure: observed.flatMap { _ in statusItemAvailability }, windowFailure: windowFailure, inputFailure: input.isPending.failure)
                        return (instance, .running(activity))
                    })
                listed = .success(present)
                watched.removeAll { instance, tracked in tracked.state.exited != nil && present[instance] == nil }
            } catch { (listed, inputs) = (.failure(error), [:]) }
        }

        mutating func updateWindows(_ rows: [InstanceState.Window]?, for lifetimes: [ProcessInstance]) {
            let owned = rows.map { Dictionary(grouping: $0, by: \.owner) }
            windows = Dictionary(uniqueKeysWithValues: Set(lifetimes).compactMap { process in (owned.map { $0[process.pid] } ?? windows[process]).map { (process, $0) } })
        }

        func input(of process: ProcessInstance, serial: @autoclosure () -> ProcessSerial?, age: (ProcessSerial) throws(WindowServerError) -> Duration?) -> Input {
            let known = inputs[process]
            return switch (known?.isPending, known?.serial ?? serial()) {
            case (.success(false)?, let serial?): Input(serial: serial, isPending: .success(false))
            case (_, let serial?): Input(serial: serial, isPending: Result { () throws(AutomationError) in try AutomationError.catching { try age(serial) } != nil })
            case (_, nil): Input(serial: nil, isPending: .failure(.absent))
            }
        }

        private mutating func recount(
            _ bars: [pid_t: Set<CGWindowID>], using connection: ServerConnection, changed: @escaping @Sendable () -> Void
        ) async -> (observed: [ProcessInstance: Int], failure: AutomationError?) {
            menuBarWindows = bars
            let items = await connection.statusItems(in: bars, priority: .low)
            await observeStatus(of: Set(items.values.compactMap(\.host).filter { !$0.hasExited }), using: connection.accessibility, changed: changed)
            return await InstanceState.Activity.statusItemCounts(items)
        }

        mutating func observeStatus(of hosts: Set<ProcessInstance>, using client: AccessibilityClient, changed: @escaping @Sendable () -> Void) async {
            let names: Set<NSAccessibility.Notification> = [.layoutChanged, .uiElementDestroyed]
            let previous = exchange(&statusObservers, with: [:])
            let retained = previous.filter { host, session in hosts.contains(host) && session.observer.ending == nil }
            let watched = await hosts.concurrentMap { host async -> (host: ProcessInstance, session: ApplicationSession.Subscriptions?, isChanged: Bool, failures: [AutomationError]) in
                let asked = client.currentInstant()
                do throws(AccessibilityError) {
                    var session: ApplicationSession.Subscriptions =
                        switch retained[host] {
                        case let held?: held
                        case nil: try await .init(client, of: host, startingAt: asked, ending: changed) { _ in changed() }
                        }
                    let installed = names.filter(session.observer.receives)
                    let errors = await session.update(names, retryUnsupported: installed.isEmpty, startingAt: asked)
                    return (host, session, names.filter(session.observer.receives) != installed, errors.map { AutomationError($0) })
                } catch { return (host, nil, false, [AutomationError(error)]) }
            }
            watched.filter(\.isChanged).forEach { _ in changed() }
            let held = watched.compactMap { watch in watch.session.map { (watch.host, $0) } }
            let (idle, active) = held.partitioned { _, session in names.contains(where: session.observer.receives) }
            statusObservers = Dictionary(uniqueKeysWithValues: active)
            let departed = previous.filter { retained[$0.key] == nil }.map(\.value) + idle.map(\.1)
            await Self.report(watched.flatMap(\.failures) + ApplicationSession.Subscriptions.retire(departed))
        }

        private mutating func retire() async { await Self.report(ApplicationSession.Subscriptions.retire(Array(exchange(&statusObservers, with: [:]).values))) }

        private static func report(_ failures: [AutomationError]) {
            let logger = Logger(label: String(reflecting: SessionRegistry.self))
            failures.forEach { failure in logger.notice("status item registration", error: failure) }
        }
    }

    private static let applicationChanges = WindowServerNotification.windows.union([.activeSpaceChanged, .applicationUnresponsive, .applicationResponsive])

    private var held: OrderedDictionary<ProcessInstance, HeldSession<ApplicationSession>>? = [:]
    private let pending = AsyncStream<@Sendable () async -> Void>.makeStream()
    private let admissions = AsyncLock(keyedBy: ProcessInstance.self)
    private let launches = AsyncLock(keyedBy: String.self)
    private let followers = Broadcast<ApplicationSession>()
    private let connection: Result<ServerConnection, AutomationError>
    private let tables: URL
    private let policy: SessionPolicy
    nonisolated let foregroundPermit: ForegroundPermit

    private init(connection: Result<ServerConnection, AutomationError>, tables: URL, foregroundPermit: ForegroundPermit, policy: SessionPolicy) {
        (self.connection, self.tables, self.foregroundPermit, self.policy) = (connection, tables, foregroundPermit, policy)
    }

    // --- [LIFECYCLE]

    public static func withSessions<Value, Failure: Error>(policy: SessionPolicy = SessionPolicy(), _ body: (SessionRegistry) async throws(Failure) -> Value) async throws(Failure) -> Value {
        let tables = (policy.stateDirectory ?? AppIdentity.current.state).appending(component: "locators", directoryHint: .isDirectory)
        let permit = ForegroundPermit(limit: policy.timing.foregroundHold)
        var recovery: ExitCommand?
        let armed = Result { () throws(AutomationError) in
            do throws(Errno) { recovery = try policy.foregroundRecovery.map { command throws(Errno) in try ExitCommand(command.executable, arguments: command.arguments) } } catch {
                throw .system(error)
            }
        }
        let missing = await Permission.request([policy.accessibility.startupPermission].compactMap(\.self))
        let stale = Result { () throws(AutomationError) in
            try AutomationError.catching {
                try (FileError.ifPresent { try FileManager.default.contentsOfDirectory(at: tables, includingPropertiesForKeys: nil) } ?? []).filter { table in
                    ProcessInstance(rawValue: table.lastPathComponent).map(\.hasExited) ?? true
                }.forEach { try $0.remove() }
            }
        }
        let logger = Logger(label: String(reflecting: SessionRegistry.self))
        missing.forEach { failure in logger.notice("missing permission", error: failure) }
        [stale, armed, Result(catching: permit.recover)].compactMap(\.failure).forEach { failure in logger.error("session state recovery failed", error: failure) }
        let registry = SessionRegistry(
            connection: Result { () throws(AutomationError) -> ServerConnection in
                try policy.requireValidLimits()
                return try AutomationError.catching { try ServerConnection(accessibility: policy.requests) }
            }, tables: tables, foregroundPermit: permit, policy: policy)
        let stop = AsyncStream<Void>.makeStream()
        async let managing: Void = withTaskCancellationShield {
            await run(
                registry.pending.stream, until: stop.stream, reporting: { await registry.report() }, stopping: { await registry.finish() }, closing: { await registry.connection.success?.finish() })
        }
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

    public static func recoverForeground() throws(AutomationError) { try ForegroundPermit(limit: .zero).recover() }

    static func run(
        _ operations: AsyncStream<@Sendable () async -> Void>, until stop: AsyncStream<Void>, reporting: @escaping @Sendable () async -> Void, stopping: @escaping @Sendable () async -> Void,
        closing: @Sendable () async -> Void
    ) async {
        await withDiscardingTaskGroup { group in
            group.addTask { await reporting() }
            group.addTask {
                _ = await stop.first { _ in true }
                await stopping()
            }
            await operations.forEach { operation in group.addTask { await operation() } }
            group.cancelAll()
        }
        await closing()
    }

    private func finish() {
        held.take()?.values.forEach { entry in
            entry.ready.resolve(with: .failure(.cancelled))
            entry.stop.continuation.finish()
        }
        pending.continuation.finish()
        followers.finish()
    }

    private func observe(_ entry: HeldSession<ApplicationSession>) async {
        await entry.session.observe(until: entry.stop.stream, receiving: Self.applicationChanges, ready: entry.ready)
        entry.finish(for: entry.session.instance.process, in: &held)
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
                            return report.isWritten(by: process, runningAt: Result(catching: process.presence) == .success(.running) ? now : nil)
                        } ?? []
                    await reached.concurrentForEach { session in await session.emit(.reported(report: report)) }
                case .failure(let failure): logger.warning("Diagnostic report could not be read", error: failure)
                }
            }
        } catch { logger.warning("Diagnostic reports are no longer followed", error: error) }
    }

    // --- [SESSIONS]

    public nonisolated func withSession<Value>(for target: Target, _ body: (ApplicationSession) async throws(AutomationError) -> Value) async throws(AutomationError) -> Value {
        let app: RunningApplication =
            switch target {
            case .instance(let process): try instance(process, matching: { _ in true })
            case .bundleIdentifier(let identifier): try await AutomationError.require(matchingBundle(identifier), or: .absent)
            }
        return try await withSession(for: app, retaining: false, body)
    }

    nonisolated func withSession<Value>(
        for process: ProcessInstance, matching: (String?) -> Bool, retaining: Bool = false, requiring admission: @Sendable () throws(AutomationError) -> Void = AutomationError.checkCancellation,
        _ body: (ApplicationSession) async throws(AutomationError) -> Value
    ) async throws(AutomationError) -> Value { try await withSession(for: instance(process, matching: matching), retaining: retaining, requiring: admission, body) }

    private nonisolated func withSession<Value>(
        for app: RunningApplication, retaining: Bool, requiring admission: @Sendable () throws(AutomationError) -> Void = AutomationError.checkCancellation,
        _ body: (ApplicationSession) async throws(AutomationError) -> Value
    ) async throws(AutomationError) -> Value {
        try admission()
        let owner = Owner.borrower(UUID())
        let session = try await attach(app, for: retaining ? [.retained, owner] : [owner], requiring: admission)
        defer { await detach(app.process, matching: session, owner: owner) }
        try admission()
        return try await body(session)
    }

    private nonisolated func matchingBundle(_ identifier: String) async throws(AutomationError) -> RunningApplication? {
        let matches = try await AutomationError.catching { try await RunningApplication.all(bundleIdentifier: identifier) }
        return switch matches.count {
        case 0...1: matches.first
        default: throw .ambiguousInstances(matches, query: identifier)
        }
    }

    public nonisolated func session(bundleIdentifier identifier: String) async throws(AutomationError) -> ApplicationSession {
        try await launches.withLock(for: identifier) { () async throws(AutomationError) in try await self.attach(bundleIdentifier: identifier) }
    }

    @discardableResult func activeConnection() throws(AutomationError) -> ServerConnection {
        try AutomationError.require(held != nil && !Task.isCancelled, .cancelled)
        return try connection.get()
    }

    private func attach(bundleIdentifier identifier: String) async throws(AutomationError) -> ApplicationSession {
        let running = try await matchingBundle(identifier)
        try activeConnection()
        return switch running {
        case let application?: try await session(for: application)
        case nil: try await session(for: open(AutomationError.require(AutomationError.catching { try Installation(bundleIdentifier: identifier) }, or: .absent)))
        }
    }

    private func open(_ installation: Installation) async throws(AutomationError) -> RunningApplication {
        let launch = try await foregroundPermit.holding(excluding: installation.runs) { () async throws(AutomationError) in
            try activeConnection()
            return try await AutomationError.catching { try await installation.open(configure: LaunchOptions().apply) }
        }
        return try launch.value.joined(with: launch.released)
    }

    public nonisolated func session(for instance: RunningApplication) async throws(AutomationError) -> ApplicationSession { try await attach(instance, for: [.retained]) }

    private func attach(
        _ instance: RunningApplication, for owners: Set<Owner>, requiring admission: @Sendable () throws(AutomationError) -> Void = AutomationError.checkCancellation
    ) async throws(AutomationError) -> ApplicationSession {
        let process = instance.process
        return try await admissions.withLock(for: process) { () async throws(AutomationError) in
            try admission()
            try activeConnection()
            let existing = held?[process]
            try AutomationError.require(existing.map { $0.session.instance == instance } ?? true, .system(.noSuchProcess))
            return try await HeldSession.attach(existing) { () async throws(AutomationError) in
                try await start(instance, requiring: admission)
            } admitting: { entry async throws(AutomationError) in
                try await entry.session.requireOpen()
                try activeConnection()
                try admission()
                let joined = try entry.claim(owners, for: process, in: &held) ? [entry.session] : []
                followers.enqueue(joined)?()
            }
        }
    }

    private func start(_ instance: RunningApplication, requiring admission: @Sendable () throws(AutomationError) -> Void) async throws(AutomationError) -> HeldSession<ApplicationSession> {
        try AutomationError.catching(instance.requireLive)
        await Permission.request([policy.accessibility.permission(for: instance.bundleIdentifier)].compactMap(\.self))
        let installation = try? instance.installation
        try admission()
        let connection = try activeConnection()
        let session = try AutomationError.catching {
            try instance.requireLive()
            return try ApplicationSession(instance, installation: installation, connection: connection, tables: tables, policy: policy, foregroundPermit: foregroundPermit)
        }
        let entry = HeldSession(session: session)
        held?[instance.process] = entry
        pending.continuation.yield { await self.observe(entry) }
        return entry
    }

    public nonisolated func release(_ session: ApplicationSession) async { await detach(session.instance.process, matching: session, owner: .retained) }
    nonisolated func release(_ process: ProcessInstance) async { await detach(process, owner: .retained) }

    private func detach(_ process: ProcessInstance, matching session: ApplicationSession? = nil, owner: Owner) async {
        await withTaskCancellationShield { _ = try? await admissions.withLock(for: process) { await HeldSession.detach(owner, for: process, matching: session, from: &held)?.unused?.retire() } }
    }

    nonisolated func instance(_ process: ProcessInstance, matching: (String?) -> Bool) throws(AutomationError) -> RunningApplication {
        switch Result(catching: { () throws(ApplicationError) in try RunningApplication(process) }) {
        case .success(let found) where matching(found.bundleIdentifier): found
        case .success: throw .outsideClaim
        case .failure(let error) where [.notRunning, .system(.noSuchProcess)].contains(error): throw AutomationError.absent
        case .failure(let error): throw AutomationError(error)
        }
    }

    // --- [QUERIES]

    public nonisolated func scriptingDictionary(
        of installation: Installation, instance selected: ProcessInstance? = nil, prompting: Bool = false, within limit: Duration? = nil
    ) async throws(AutomationError) -> ScriptingDictionary {
        let deadline = ContinuousClock.now.advanced(by: limit ?? foregroundPermit.limit)
        switch selected {
        case let process?:
            let app = try instance(process, matching: { $0 == installation.identifier })
            return try await AutomationError.catching { try await policy.dictionaries.dictionary(of: app, in: installation, prompting: prompting, by: deadline) }
        case nil where prompting: throw .event(.invalidData)
        case nil: return try await AutomationError.catching { try await policy.dictionaries.dictionary(of: installation, by: deadline) }
        }
    }

    nonisolated func diagnostics(
        of application: (url: URL, instance: ProcessInstance?)?, folders: [FileLogLine.Folder], since: Duration?, limit: Int, find: String?, matching: (String?) -> Bool
    ) async throws(AutomationError) -> DiagnosticsReport {
        let now = Date.now
        let selected = application?.instance
        let running = try selected.flatMap { process throws(AutomationError) -> RunningApplication? in
            do throws(AutomationError) { return try instance(process, matching: matching) } catch where error == .absent && process.hasExited { return nil }
        }
        let origin = try await diagnosticOrigin(running: running, url: application?.url, instance: selected, at: now, matching: matching)
        let floor = max(since.map { now.addingTimeInterval(-($0 / .seconds(1))) } ?? .distantPast, selected?.startDate ?? .distantPast)
        let reports = CrashReport.reports(since: floor, limit: limit) { report in report.date >= floor && origin.writes(report) }
        let sampled = selected.map { process in Result { () throws(FileError) in try process.samples(since: floor) } } ?? .success([])
        let logs = FileLogLine.newest(in: folders, since: floor, limit: limit) { line in find.map { text in line.text.localizedCaseInsensitiveContains(text) } ?? true }
        let unified = await Result { () async throws(AutomationError) -> [LogEntry] in
            let source = try origin.source.get()
            let entries = try await AutomationError.catching { try await LogEntry.history(of: source, since: floor, limit: limit, matching: find.map { text in .matching(text: text) } ?? .notable) }
            let presence = try selected.map { process throws(AutomationError) in try AutomationError.catching(process.presence(), as: AutomationError.system) }
            try AutomationError.require(presence == nil || presence == .running, .system(.noSuchProcess))
            return entries
        }
        return DiagnosticsReport(
            reports: reports.reports, samples: Array((sampled.success ?? []).prefix(limit)), logs: logs.lines, unified: EncodedResult(unified),
            unreadable: (reports.failures + logs.failures + [sampled.failure].compactMap(\.self)).map { error in EncodedError(error, causes: .nested) })
    }

    private nonisolated func diagnosticOrigin(
        running: RunningApplication?, url: URL?, instance selected: ProcessInstance?, at now: Date, matching: (String?) -> Bool
    ) async throws(AutomationError) -> (writes: (CrashReport) -> Bool, source: Result<LogEntry.Source, AutomationError>) {
        switch (running, url) {
        case (let running?, _): return ({ report in report.isWritten(by: running.process, runningAt: now) }, .success(.process(running.process)))
        case (nil, nil): return ({ report in report.isWritten(by: Bundle.main) }, Result { () throws(AutomationError) in try .process(AutomationError.catching { try ProcessInstance.current() }) })
        case (nil, let url?):
            let installation = try await AutomationError.catching { try await Installation.read(at: url) }
            try AutomationError.require(matching(installation.identifier), .outsideClaim)
            return switch (installation.executable, selected) {
            case (let executable?, let process?):
                ({ report in report.launched != nil && report.isWritten(by: process) && report.isWritten(by: executable, identifier: installation.identifier) }, .failure(.system(.noSuchProcess)))
            case (let executable?, nil): ({ report in report.isWritten(by: executable, identifier: installation.identifier) }, .success(.executable(executable)))
            case (nil, _): ({ _ in false }, .failure(.absent))
            }
        }
    }

    // --- [STREAMS]

    nonisolated func subscribe(
        to matching: @escaping @Sendable (NSRunningApplication) -> Bool
    ) -> (states: AsyncStream<Result<OrderedDictionary<RunningApplication, TrackedState>, AutomationError>>, reports: some AsyncSequence<Reports, Never> & Sendable) {
        let reports = Mutex<Reports?>(Reports())
        let (pulls, pull) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        pull.onTermination = { reason in reports.withLock { held in held = reason.isCancelled ? nil : held } }
        let states = Inventory.states(on: pending.continuation, reports: pull) { [self] inventory, output in
            let (recounts, recount) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let (relists, relist) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let (geometry, moved) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let (updates, update) = AsyncStream<Change>.makeStream()
            let center = NSWorkspace.shared.notificationCenter
            let launches = center.signals(of: NSWorkspace.self, for: .didLaunchApplication)
            let focused = merge(center.signals(of: NSWorkspace.self, for: .didActivateApplication), center.signals(of: NSWorkspace.self, for: .didDeactivateApplication))
            let visibility = merge(center.signals(of: NSWorkspace.self, for: .didHideApplication), center.signals(of: NSWorkspace.self, for: .didUnhideApplication))
            let desktop = merge(focused, visibility, center.signals(of: NSWorkspace.self, for: .activeSpaceDidChange))
            let running = await RunningApplication.listingChanges()
            let registration = notifications(for: Self.applicationChanges)
            defer {
                registration.success?.cancel()
                [recount, relist, moved].forEach { $0.finish() }
                update.finish()
            }
            let refreshes = merge(desktop, relists, geometry.debounce(for: policy.timing.geometryDebounce))
            let changes = merge(merge(recounts, launches).map { _ in Change.recount }, refreshes.map { _ in Change.relist }, updates)
            let following = await sessions()
            let publish = { @Sendable (message: ApplicationSession.Message, scope: UUID) -> Void in
                reports.withLock { $0?.append(message, referenceScope: scope) }
                pull.yield()
            }
            await withDiscardingTaskGroup { group in
                defer { group.cancelAll() }
                group.addTask { await running.forEach { _ in recount.yield() } }
                group.addTask {
                    await registration.success?.results().forEach { event in
                        switch event {
                        case .success(.application(let pid, let isResponsive)): update.yield(.responded(pid, isResponsive: isResponsive))
                        case .success(.window(_, .moved)), .success(.window(_, .resized)), .success(.window(_, .addedToSpace)), .success(.window(_, .removedFromSpace)): moved.yield()
                        case .success(.window), .success(.frontmostApplicationChanged), .success(.activeSpaceChanged), .success(.missionControlChanged), .success(.secureInputChanged): relist.yield()
                        case .failure(let failure): update.yield(.refused(AutomationError(failure)))
                        }
                    }
                }
                group.addTask { [self] in
                    await withDiscardingTaskGroup { followers in
                        await following.filter { matching($0.instance.application) }.forEach { session in followers.addTask { [self] in await follow(session, to: update, reporting: publish) } }
                    }
                }
                _ = await recounts.first { _ in true }
                await inventory.produce(changes, to: output) { [connection] inventory, change in
                    await inventory.apply(change, using: connection, observing: registration, changed: { recount.yield() }, matching: matching)
                }
            }
        }
        let batches = pulls.compactMap { _ in reports.withLock { batch in batch?.isEmpty == false ? exchange(&batch, with: Reports()) : nil } }
        return (states, batches.singleReader())
    }

    private func follow(_ session: ApplicationSession, to output: AsyncStream<Change>.Continuation, reporting report: @Sendable (ApplicationSession.Message, UUID) -> Void) async {
        let (instance, scope) = (session.instance, session.referenceScope)
        await session.messages().prefix { _ in !Task.isCancelled }.filter { message in await self.follows(message, of: session) }.forEach { message in
            switch message {
            case .state(let state): output.yield(.watched(instance: instance, state: TrackedState(state: state, language: await session.language, referenceScope: scope)))
            case .event, .failure, .observation, .signal: report(message, scope)
            }
        }
        output.yield(.released(instance, referenceScope: scope))
    }

    private func follows(_ message: ApplicationSession.Message, of session: ApplicationSession) -> Bool {
        let entry = held?[session.instance.process]
        let isEnding = message.state?.exited != nil || message.event?.change.exited != nil
        return (entry == nil || entry?.session === session) && (isEnding || entry?.owners.isEmpty == false)
    }

    fileprivate nonisolated func notifications(for kinds: Set<WindowServerNotification>) -> Result<ServerConnection.Notifications, AutomationError> {
        connection.flatMap { server in Result { () throws(WindowServerError) in try server.notifications(for: kinds) }.mapError(AutomationError.init) }
    }

    private func sessions() -> AsyncStream<ApplicationSession> { followers.stream(initial: held?.values.filter { !$0.owners.isEmpty }.map(\.session) ?? []) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AsyncStream.Continuation.YieldResult {
    fileprivate var isTerminated: Bool {
        switch self {
        case .terminated: true
        case .enqueued, .dropped: false
        @unknown default: false
        }
    }
}

extension AsyncStream.Continuation.Termination {
    fileprivate var isCancelled: Bool {
        switch self {
        case .cancelled: true
        case .finished: false
        @unknown default: false
        }
    }
}

extension AutomationError {
    static func ambiguousInstances(_ matches: [RunningApplication], query: String? = nil) -> Self {
        .unmatched(SearchError(subject: "running process", reason: .ambiguous, query: query, candidates: matches.map(\.process.rawValue).sorted()))
    }
}

extension SessionPolicy {
    fileprivate func requireValidLimits() throws(AutomationError) {
        let counts = [limits.references, limits.nodes, limits.ancestors, limits.projectedAttributes, limits.textRangeLength, limits.menuDepth].map(Double.init)
        let nonnegative = counts + [Double(windowFrameMatchTolerance), timing.geometryDebounce / .seconds(1), timing.observationIdleRatio]
        let positive = [requests.messagingTimeout, timing.foregroundHold, timing.recording].map { $0 / .seconds(1) }
        let invalid = nonnegative.first { !$0.isFinite || $0 < 0 } ?? positive.first { $0 <= 0 }
        try invalid.map { AutomationError.invalidValue(.number($0)) }?.raise()
    }
}

extension SessionPolicy.AccessibilityScope {
    var startupPermission: Permission? { self == .allApplications ? .accessibility : nil }

    func permission(for identifier: String?) -> Permission? {
        switch (self, identifier) {
        case (.attachedApplications, let identifier?) where !identifier.isEmpty: .accessibility(of: [identifier])
        case (.attachedApplications, _), (.allApplications, _): nil
        }
    }
}

extension LoginSession {
    static func changes(from sessions: SessionRegistry) -> some AsyncSequence<Result<Self, AutomationError>, Never> & Sendable {
        let system = Result { () throws(AutomationError) in try AutomationError.catching { try systemEvents() } }
        let secure = sessions.notifications(for: [.secureInputEnabled, .secureInputDisabled])
        let refused: [Result<Void, AutomationError>] = [system.failure, secure.failure].compactMap(\.self).map(Result.failure)
        let transitions = [system.success].compactMap(\.self).async.flatMap { events in events.map { _ in Result<Void, AutomationError>.success(()) } }
        let secured = [secure.success].compactMap(\.self).async.flatMap { events in events.results().map { event in event.map { _ in () }.mapError(AutomationError.init) } }
        return chain((refused + [.success(())]).async, merge(transitions, secured)).prefix { _ in !Task.isCancelled }.map { invalidation -> Result<Self, AutomationError> in
            switch invalidation {
            case .success: await Result { () async throws(AutomationError) in try await AutomationError.catching { try await current() } }
            case .failure(let failure): .failure(failure)
            }
        }.removeDuplicates { previous, next in previous.failure == nil && previous == next }.singleReader()
    }
}
