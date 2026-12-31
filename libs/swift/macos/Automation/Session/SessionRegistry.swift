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
        let referenceScope: UUID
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

        mutating func append(_ message: ApplicationSession.Message?, referenceScope: UUID) -> Bool {
            switch message {
            case .event(let event)?: events.append((referenceScope, .success(event)))
            case .failure(let failure)?: events.append((referenceScope, .failure(failure)))
            case .observation(let snapshot)?:
                let key = snapshot.observation.container
                let superseded = positions[snapshot.instance]?[key].flatMap { position in
                    observations[position].flatMap { prior in prior.referenceScope == referenceScope && prior.snapshot.continues(as: snapshot) ? position : nil }
                }
                observations[superseded ?? next] = nil
                observations[next] = (referenceScope, snapshot)
                positions[snapshot.instance, default: [:]][key] = next
                next += 1
            case .state?, .signal?, nil: return false
            }
            return true
        }
    }

    struct DiagnosticsReport: Encodable, Sendable {
        let reports: [CrashReport]
        let samples: [URL]
        let logs: [LogLine]
        let unified: EncodedResult<[LogEntry]>
        let unreadable: [EncodedError]
    }

    enum Change: Sendable {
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
                await withTaskCancellationShield { await entry.retireIfUnused() }
                throw error
            }
        }

        static func detach(_ owner: Owner, for process: ProcessInstance, matching session: Session?, from held: inout OrderedDictionary<ProcessInstance, Self>?) -> Self? {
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
            let kept = held?[process].flatMap { slot in slot.session === session ? nil : slot }
            held?[process] = kept
            ended.resolve()
        }

        func retireIfUnused() async {
            switch owners.count {
            case 0:
                stop.continuation.finish()
                _ = await ended.wait()
            default: ()
            }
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
                    case (let counted?, let activity?):
                        .init(
                            state: .running(
                                .init(
                                    status: activity.status, active: activity.active, windows: activity.windows, usage: activity.usage, statusItems: counted.statusItems,
                                    statusItemFailure: counted.statusItemFailure, windowFailure: counted.windowFailure, inputFailure: counted.inputFailure)), language: followed.language,
                            referenceScope: followed.referenceScope)
                    case (nil, _), (_, nil): followed
                    }
                }
            }
        }

        static func states(
            on operations: AsyncStream<@Sendable () async -> Void>.Continuation,
            _ body: @escaping @Sendable (inout Self, AsyncStream<Result<OrderedDictionary<RunningApplication, TrackedState>, AutomationError>>.Continuation) async -> Void
        ) -> AsyncStream<Result<OrderedDictionary<RunningApplication, TrackedState>, AutomationError>> {
            let (states, output) = AsyncStream<Result<OrderedDictionary<RunningApplication, TrackedState>, AutomationError>>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let stop = Deferred<Void, Never>()
            output.onTermination = { _ in stop.resolve() }
            let enqueued = operations.yield {
                await Task.race {
                    var inventory = Self()
                    switch stop.result {
                    case nil where !Task.isCancelled: await body(&inventory, output)
                    case .some, nil: ()
                    }
                    await inventory.retire()
                } against: {
                    await stop.outcome()
                }
                output.finish()
            }
            switch enqueued {
            case .terminated: output.finish()
            default: ()
            }
            return states
        }

        mutating func produce(
            _ changes: some AsyncSequence<Change, Never>, to output: AsyncStream<Result<OrderedDictionary<RunningApplication, TrackedState>, AutomationError>>.Continuation,
            applying apply: (inout Self, Change) async -> Result<OrderedDictionary<RunningApplication, TrackedState>, AutomationError>
        ) async {
            var iterator = chain([Change.recount].async, changes).makeAsyncIterator()
            var delivered: Result<OrderedDictionary<RunningApplication, TrackedState>, AutomationError>?
            var isReading = true
            while isReading, let change = await iterator.next(isolation: #isolation) {
                let next = await apply(&self, change)
                isReading =
                    switch delivered {
                    case next?: true
                    case .some, nil: !output.yield(next).isTerminated
                    }
                delivered = next
            }
        }

        mutating func apply(
            _ change: Change, using connection: Result<ServerConnection, AutomationError>, observing registration: Result<ServerConnection.Notifications, AutomationError>,
            changed: @escaping @Sendable () -> Void, matching: (NSRunningApplication) -> Bool
        ) async {
            switch change {
            case .watched(let instance, let state): watched[instance] = state
            case .released(let instance): watched[instance] = watched[instance].flatMap { tracked in tracked.state.exited != nil ? tracked : nil }
            case .responded(let pid, let isResponsive):
                inputs.keys.filter { process in process.pid == pid && !process.hasExited }.forEach { inputs[$0]?.isPending = .success(!isResponsive) }
                await list(recounting: false, using: connection, observing: registration, changed: changed, matching: matching)
            case .refused(let failure):
                watchFailure = failure
                await list(recounting: false, using: connection, observing: registration, changed: changed, matching: matching)
            case .relist: await list(recounting: false, using: connection, observing: registration, changed: changed, matching: matching)
            case .recount: await list(recounting: true, using: connection, observing: registration, changed: changed, matching: matching)
            }
        }

        private mutating func list(
            recounting: Bool, using connection: Result<ServerConnection, AutomationError>, observing registration: Result<ServerConnection.Notifications, AutomationError>,
            changed: @escaping @Sendable () -> Void, matching: (NSRunningApplication) -> Bool
        ) async {
            do throws(AutomationError) {
                let instances = try await AutomationError.catching { try await RunningApplication.all { application in application.activationPolicy != .prohibited && matching(application) } }
                let catalog = connection.flatMap { server in
                    Result { () throws(AutomationError) in try AutomationError.catching { (server: server, records: try server.windows(reading: [.spaces, .title])) } }
                }
                let subscription: AutomationError? =
                    switch (registration, catalog) {
                    case (.failure(let failure), _): failure
                    case (.success(let events), .success(let listed)):
                        AutomationError.failure { () throws(AutomationError) in try AutomationError.catching { try events.watch(Set(listed.records.ids)) } }
                    case (.success, .failure): nil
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
            let names: [NSAccessibility.Notification] = [.layoutChanged, .uiElementDestroyed]
            let previous = exchange(&statusObservers, with: [:])
            let retained = previous.filter { host, session in hosts.contains(host) && !session.ended.isResolved }
            let watched = await hosts.concurrentMap { host async -> (host: ProcessInstance, session: ApplicationSession.Subscriptions?, failures: [AutomationError]) in
                let asked = client.currentInstant()
                do throws(AccessibilityError) {
                    var session: ApplicationSession.Subscriptions =
                        switch retained[host] {
                        case let held?: held
                        case nil: try await .init(client.worker(for: host), of: host, startingAt: asked, ending: changed) { _ in changed() }
                        }
                    let installed = names.filter(session.receives)
                    let errors = await session.update(names, retryUnsupported: installed.isEmpty, startingAt: asked)
                    switch names.filter(session.receives) {
                    case installed: ()
                    default: changed()
                    }
                    return (host, session, errors.map { AutomationError($0) })
                } catch { return (host, nil, [AutomationError(error)]) }
            }
            let held = watched.compactMap { watch in watch.session.map { (watch.host, $0) } }
            let (idle, active) = held.partitioned { _, session in names.contains(where: session.receives) }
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
    nonisolated let foregroundGrant: ForegroundGrant

    private init(connection: Result<ServerConnection, AutomationError>, tables: URL, foregroundGrant: ForegroundGrant, policy: SessionPolicy) {
        (self.connection, self.tables, self.foregroundGrant, self.policy) = (connection, tables, foregroundGrant, policy)
    }

    // --- [LIFECYCLE]

    public static func withSessions<Value, Failure: Error>(policy: SessionPolicy = SessionPolicy(), _ body: (SessionRegistry) async throws(Failure) -> Value) async throws(Failure) -> Value {
        let tables = (policy.stateDirectory ?? AppIdentity.current.state).appending(component: "locators", directoryHint: .isDirectory)
        let grant = ForegroundGrant(limit: policy.timing.foregroundHold)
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
                }.forEach(FileManager.default.removeItem(at:))
            }
        }
        let logger = Logger(label: String(reflecting: SessionRegistry.self))
        missing.forEach { failure in logger.notice("missing permission", error: failure) }
        [stale, armed, Result(catching: grant.recover)].compactMap(\.failure).forEach { failure in logger.error("session state recovery failed", error: failure) }
        let registry = SessionRegistry(
            connection: Result { () throws(AutomationError) -> ServerConnection in
                try policy.requireValidLimits()
                return try AutomationError.catching { try ServerConnection(accessibility: .init(messagingTimeout: policy.timing.messaging)) }
            }, tables: tables, foregroundGrant: grant, policy: policy)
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

    public static func recoverForeground() throws(AutomationError) { try ForegroundGrant(limit: .zero).recover() }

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
        await entry.session.observe(until: entry.stop.stream, receiving: Self.applicationChanges) { entry.ready.resolve() }
        entry.finish(for: entry.session.instance.process, in: &held)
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
            return try await AutomationError.catching { try await policy.dictionaries.dictionary(of: app, in: installation, prompting: prompting, by: deadline) }
        case nil where prompting: throw .event(.invalidData)
        case nil: return try await AutomationError.catching { try await policy.dictionaries.dictionary(of: installation, by: deadline) }
        }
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
        defer { await detach(app.process, owner: owner, matching: session) }
        try admission()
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
                try [entry].filter { held throws(AutomationError) in try held.claim(owners, for: process, in: &self.held) }.forEach { followers.yield($0.session) }
            }
        }
    }

    private func start(_ instance: RunningApplication, requiring admission: @Sendable () throws(AutomationError) -> Void) async throws(AutomationError) -> HeldSession<ApplicationSession> {
        try AutomationError.catching(instance.requireLive)
        await Permission.request([policy.accessibility.permission(for: instance.bundleIdentifier)].compactMap(\.self), forResponsibleProcess: true)
        let installation = Result { () throws(ApplicationError) in try instance.installation }.success
        try admission()
        let connection = try activeConnection()
        let session = try AutomationError.catching {
            try instance.requireLive()
            return try ApplicationSession(instance, installation: installation, connection: connection, tables: tables, policy: policy, foregroundGrant: foregroundGrant)
        }
        let entry = HeldSession(session: session)
        held?[instance.process] = entry
        pending.continuation.yield { await self.observe(entry) }
        return entry
    }

    public nonisolated func release(_ session: ApplicationSession) async { await detach(session.instance.process, owner: .retained, matching: session) }

    nonisolated func release(_ process: ProcessInstance) async { await detach(process, owner: .retained, matching: nil) }

    private func detach(_ process: ProcessInstance, owner: Owner, matching session: ApplicationSession?) async {
        await withTaskCancellationShield {
            _ = try? await admissions.withLock(for: process) {
                let entry = HeldSession.detach(owner, for: process, matching: session, from: &held)
                await entry?.retireIfUnused()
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
            reports: reports.reports, samples: Array((sampled.success ?? []).prefix(limit)), logs: logs.lines, unified: unified,
            unreadable: (reports.failures + logs.failures + [sampled.failure].compactMap(\.self)).map { error in EncodedError(error, causes: .nested) })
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

    nonisolated func states(of matching: @escaping @Sendable (NSRunningApplication) -> Bool) -> AsyncStream<Result<OrderedDictionary<RunningApplication, TrackedState>, AutomationError>> {
        Inventory.states(on: pending.continuation) { [self] inventory, output in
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
            let registration = notifications(for: Self.applicationChanges)
            let events = [registration.success].compactMap(\.self)
            defer {
                tokens.forEach { token in center.removeObserver(token) }
                running.invalidate()
                events.forEach { $0.cancel() }
                [recount, relist, moved].forEach { $0.finish() }
            }
            let responses = events.async.flatMap { source in source.results() }.compactMap { event -> Change? in
                switch event {
                case .success(.application(let pid, let isResponsive)): return .responded(pid, isResponsive: isResponsive)
                case .success(.window(_, .moved)), .success(.window(_, .resized)), .success(.window(_, .addedToSpace)), .success(.window(_, .removedFromSpace)): moved.yield()
                case .success: relist.yield()
                case .failure(let failure): return .refused(AutomationError(failure))
                }
                return nil
            }
            let changes = merge(
                recounts.map { _ in Change.recount }, merge(relists, geometry.debounce(for: policy.timing.geometryDebounce)).map { _ in Change.relist },
                merge(
                    responses,
                    updates(for: matching).compactMap { update -> Change? in
                        switch update.message {
                        case nil: Change.released(update.instance)
                        case let message?:
                            message.state.map { state in Change.watched(instance: update.instance, state: TrackedState(state: state, language: update.language, referenceScope: update.referenceScope))
                            }
                        }
                    }))
            await inventory.produce(changes, to: output) { [connection] inventory, change in
                await inventory.apply(change, using: connection, observing: registration, changed: { recount.yield() }, matching: matching)
                return inventory.tracked
            }
        }
    }

    nonisolated func reports(of matching: @escaping @Sendable (NSRunningApplication) -> Bool) -> some AsyncSequence<Reports, Never> & Sendable {
        let pending = Mutex(Reports())
        let (pulls, pull) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let holding = Task {
            await updates(for: matching).filter { update in pending.withLock { batch in batch.append(update.message, referenceScope: update.referenceScope) } }.forEach { _ in pull.yield() }
            pull.finish()
        }
        pull.onTermination = { _ in holding.cancel() }
        return pulls.map { _ in pending.withLock { batch in exchange(&batch, with: Reports()) } }.filter { batch in !batch.isEmpty }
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
                                    delivery.yield(Update(instance: session.instance, message: message, language: language, referenceScope: session.referenceScope))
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

extension AsyncStream.Continuation.YieldResult {
    fileprivate var isTerminated: Bool {
        switch self {
        case .terminated: true
        default: false
        }
    }
}

extension SessionPolicy {
    fileprivate func requireValidLimits() throws(AutomationError) {
        let counts = [limits.handles, limits.walk, limits.lineage, limits.projectedAttributes, limits.textRangeLength, limits.menuDepth].map(Double.init)
        let nonnegative = counts + [Double(windowFrameMatchTolerance), timing.geometryDebounce / .seconds(1), timing.observationRest]
        let positive = [timing.messaging, timing.foregroundHold, timing.recording].map { $0 / .seconds(1) }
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
        return chain((refused + [.success(())]).async, merge(transitions, secured)).map { invalidation -> Result<Self, AutomationError> in
            switch invalidation {
            case .success: await Result { () async throws(AutomationError) in try await AutomationError.catching { try await current() } }
            case .failure(let failure): .failure(failure)
            }
        }.removeDuplicates { previous, next in previous.failure == nil && previous == next }
    }
}
