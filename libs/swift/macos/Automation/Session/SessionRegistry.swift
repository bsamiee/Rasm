internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Desktop
public import Encoding
internal import Files
internal import Foundation
internal import Hosting
internal import Logging
internal import OrderedCollections
internal import Privacy
internal import Processes
internal import Search
internal import Synchronization
internal import System
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

public struct ApplicationIdentity: Codable, Hashable, Sendable {
    let process: ProcessInstance

    init(_ process: ProcessInstance) { self.process = process }

    public var processIdentifier: Int32 { process.pid }

    public init(from decoder: any Decoder) throws(DecodingError) {
        let process = try DecodingError.converting(at: decoder.codingPath) { try ProcessInstance(from: decoder) }
        switch process.pid {
        case 1...: self.init(process)
        default: throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "A process identity requires a positive PID"))
        }
    }

    public func encode(to encoder: any Encoder) throws(EncodingError) { try EncodingError.converting(self, at: encoder.codingPath) { try process.encode(to: encoder) } }
}

// --- [SERVICES] ------------------------------------------------------------------------

struct ScriptingDictionaries: Sendable {
    private let cache = DictionaryCache(
        configuration: .init(cacheDirectory: Bundle.main.bundleIdentifier.map { identifier in URL.cachesDirectory.appending(component: identifier, directoryHint: .isDirectory) }))
    let cachedDefinition: @Sendable (Installation) -> URL?

    func dictionary(of installation: Installation) async throws(AutomationError) -> ScriptingDictionary {
        let running = try AutomationError.catching(as: AutomationError.Reason.init) { () throws(ApplicationError) in try RunningApplication.all(matching: installation.runs) }
        return try await AutomationError.catching(as: AutomationError.Reason.event) { () async throws(ApplicationError) in
            try await cache.dictionary(for: installation, running: Set(running.map(\.process)), fallbackDefinition: cachedDefinition(installation))
        }
    }
}

public actor SessionRegistry {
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
        case refused(AutomationError)
        case watched(instance: RunningApplication, state: TrackedState)
        case released(RunningApplication)
    }

    public enum Target: Sendable {
        case instance(ApplicationIdentity)
        case processIdentifier(Int32)
        case bundleIdentifier(String)
    }

    public final class Attachment: Sendable {
        public let session: ApplicationSession
        private let finish: @Sendable () async -> Void

        fileprivate init(session: ApplicationSession, finish: @escaping @Sendable () async -> Void) { (self.session, self.finish) = (session, finish) }

        deinit {
            let finish = finish
            Task { await finish() }
        }

        public func release() async { await finish() }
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

        mutating func list(_ windows: Result<[InstanceState.Window], AutomationError>, matching: (NSRunningApplication) -> Bool) {
            listed = Result { () throws(AutomationError) in
                let owned = Dictionary(grouping: try windows.get(), by: \.owner)
                let instances = try AutomationError.catching(as: AutomationError.Reason.init) { () throws(ApplicationError) in
                    try RunningApplication.all { application in application.activationPolicy != .prohibited && matching(application) }
                }
                return OrderedDictionary(
                    uniqueKeys: instances,
                    values: instances.map { instance -> InstanceState in
                        switch Result(catching: { () throws(AutomationError) in
                            try AutomationError.catching(as: AutomationError.Reason.init) { () throws(WindowServerError) in try ProcessSerial.of(instance.process.pid)?.pendingEventAge() }.map {
                                _ throws(AutomationError) in try AutomationError.catching(as: AutomationError.Reason.system) { () throws(Errno) in try MainThread(of: instance.process).state }
                            }
                        }) {
                        case .success(let thread):
                            .running(
                                InstanceState.Activity(
                                    status: thread.map { .unresponsive(thread: $0, source: .windowServer) } ?? .init(ready: instance.isFinishedLaunching),
                                    active: instance.isActive, windows: owned[instance.process.pid] ?? [], usage: nil, statusItems: counts.map { counts in counts[instance.process.pid, default: 0] }))
                        case .failure(let failure): .failed(failure: failure)
                        }
                    })
            }
            switch listed {
            case .success(let present): watched.removeAll { instance, tracked in tracked.state.is(\.exited) && present[instance] == nil }
            case .failure: ()
            }
        }
    }

    // --- [CONSTANTS]

    private static let structural: Set<WindowNotification> = [.created, .destroyed, .shown, .hidden, .activeSpaceChanged, .appUnresponsive, .appResponsive]
    private static let geometry: Set<WindowNotification> = [.moved, .resized, .addedToSpace, .removedFromSpace]
    fileprivate static let secureInput: Set<WindowNotification> = [.secureInputEnabled, .secureInputDisabled]

    // --- [STATE]

    private var held: [ProcessInstance: HeldSession]? = [:]
    private let pending = AsyncStream<HeldSession>.makeStream()
    private let admissions = TurnQueue<ProcessInstance>()
    private let launches = TurnQueue<String>()
    private let followers = Broadcast<ApplicationSession>()
    private let connection: Result<ServerConnection, AutomationError>
    private let axWorkers: ProcessAXWorkerPool?
    private let tables: URL
    private let policy: SessionPolicy
    nonisolated let foregroundGrant: ForegroundGrant
    nonisolated let dictionaries: ScriptingDictionaries
    private let refused: [AutomationError]

    // --- [LIFECYCLE]

    private init(
        connection: Result<ServerConnection, AutomationError>, tables: URL, foregroundGrant: ForegroundGrant, dictionaries: ScriptingDictionaries, policy: SessionPolicy, refused: [AutomationError]
    ) {
        (self.connection, self.tables, self.foregroundGrant, self.dictionaries, self.policy, self.refused) = (connection, tables, foregroundGrant, dictionaries, policy, refused)
        axWorkers = connection[case: \.success].map { active in ProcessAXWorkerPool(connectionID: active.sharedConnectionID, policy: AXWorkerPolicy(messagingTimeout: policy.messagingTimeout)) }
    }

    public static func withSessions<Value, Failure: Error>(policy: SessionPolicy = SessionPolicy(), _ body: (SessionRegistry) async throws(Failure) -> Value) async throws(Failure) -> Value {
        let tables = (policy.stateDirectory ?? AppIdentity.current.state).appending(component: "locators", directoryHint: .isDirectory)
        let grant = ForegroundGrant(stateDirectory: (policy.grantDirectory ?? URL.temporaryDirectory).filePath)
        let requested: [Permission] = policy.accessibility == .allApplications ? [.accessibility, .screenCapture] : [.screenCapture]
        let missing = await Permission.request(requested).map(AutomationError.init)
        let stale = Result { () throws(AutomationError) in
            try AutomationError.foundation {
                try (tables.ifPresent { try FileManager.default.contentsOfDirectory(at: tables, includingPropertiesForKeys: nil) } ?? []).filter { table in
                    ProcessInstance(rawValue: table.lastPathComponent).map(\.hasExited) ?? true
                }.forEach(FileManager.default.removeItem(at:))
            }
        }
        let recovered: [AutomationError] = [stale, grant.recover()].compactMap { outcome in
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
                    (name: "recording timeout", invalid: policy.recordingTimeout <= .zero, value: policy.recordingTimeout / .seconds(1))
                ]
                switch values.first(where: \.invalid) {
                case let field?: throw .init(.invalidValue(.number(field.value)))
                case nil: ()
                }
                return switch AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), Float(policy.messagingTimeout / .seconds(1))) {
                case .success: try AutomationError.catching(as: AutomationError.Reason.init) { () throws(WindowServerError) in try ServerConnection() }
                case let refused: throw AutomationError(refused, process: nil)
                }
            }, tables: tables, foregroundGrant: grant, dictionaries: ScriptingDictionaries(cachedDefinition: policy.cachedDefinition), policy: policy, refused: missing + recovered)
        let stop = AsyncStream<Void>.makeStream()
        async let managing: Void = withTaskCancellationShield { await registry.run(until: stop.stream) }
        let outcome = await withTaskCancellationHandler {
            defer { stop.continuation.finish() }
            return await Result { () async throws(Failure) in try await body(registry) }
        } onCancel: {
            stop.continuation.finish()
        }
        await managing
        return try outcome.get()
    }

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
        axWorkers?.shutdown()
        sessions?.values.forEach { entry in entry.stop.continuation.finish() }
    }

    private nonisolated func observe(_ entry: HeldSession) async {
        defer {
            entry.ready.finish()
            entry.ended.finish()
        }
        let owner = entry.session.instance.process.pid
        let notifications = Set(WindowNotification.allCases).subtracting(Self.secureInput)
        let receiving: @Sendable (@escaping @Sendable (Result<Notice, AutomationError>) async -> Void) async -> Void = { deliver in
            await self.watchNotices(of: notifications, from: owner, delivering: deliver)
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

    // --- [NOTICES]

    nonisolated func notices(
        of notifications: Set<WindowNotification>, from owner: pid_t? = nil, bufferingPolicy: AsyncStream<Result<Notice, AutomationError>>.Continuation.BufferingPolicy = .unbounded
    ) -> AsyncStream<Result<Notice, AutomationError>> {
        let (notices, continuation) = AsyncStream<Result<Notice, AutomationError>>.makeStream(bufferingPolicy: bufferingPolicy)
        let watcher = Task {
            await watchNotices(of: notifications, from: owner) { result in _ = continuation.yield(result) }
            continuation.finish()
        }
        continuation.onTermination = { _ in watcher.cancel() }
        return notices
    }

    private nonisolated func watchNotices(of notifications: Set<WindowNotification>, from owner: pid_t?, delivering report: @Sendable (Result<Notice, AutomationError>) async -> Void) async {
        let watched = await Result { () async throws(AutomationError) in
            let connection = try self.connection.get()
            let listed = notifications.isDisjoint(with: WindowNotification.windowed) ? [] : connection.windows(reading: [])
            let observing: [WindowNotification: @Sendable ([CGWindowID]) -> Void] = [
                .created: { windows in connection.addObservedWindows(windows) }, .destroyed: { windows in connection.removeObservedWindows(windows) }
            ]
            connection.addObservedWindows(listed.filter { record in owner.map { owner in owner == record.ownerPID } ?? true }.map(\.id))
            let events = try AutomationError.catching(as: AutomationError.Reason.init) { () throws(WindowServerError) in
                try connection.notifications(for: Set(notifications.compactMap(\.serverNotification)))
            }
            _ = try await AutomationError.catching(
                as: { (error: any Error) in (error as? WindowServerError).map(AutomationError.Reason.init) ?? .foundation(error as NSError) },
                {
                    try await events.compactMap(WindowNotification.parse).filter { parsed in notifications.contains(parsed.notification) }.reduce(into: listed.keyed(by: \.id).mapValues(\.ownerPID)) {
                        @Sendable owners, parsed in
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
                        switch parsed.window {
                        case let window?: owners[window] = parsed.notification == .destroyed ? nil : resolved
                        case nil: ()
                        }
                        switch notice {
                        case let notice?:
                            observing[notice.notification]?([notice.window].compactMap(\.self))
                            await report(.success(notice))
                        case nil: ()
                        }
                    }
                })
        }
        switch watched {
        case .failure(let failure) where failure.reason != .cancelled: await report(.failure(failure))
        case .success, .failure: ()
        }
    }

    // --- [SESSIONS]

    public nonisolated func attach(_ target: Target) async throws(AutomationError) -> Attachment {
        let app: RunningApplication =
            switch target {
            case .instance(let identity): try instance(identity.process, matching: { NSPredicate(value: true) })
            case .processIdentifier(let pid):
                try instance(AutomationError.catching(as: AutomationError.Reason.system) { () throws(Errno) in try ProcessInstance(of: pid) }, matching: { NSPredicate(value: true) })
            case .bundleIdentifier(let identifier):
                switch try matchingBundle(identifier) {
                case let app?: app
                case nil: throw .init(.absent)
                }
            }
        let id = UUID()
        let cancelled = AutomationError(.cancelled)
        let session = try await admissions.perform(for: app.process, cancelled: cancelled) { () async throws(AutomationError) in try await self.attached(to: app, cancelled: cancelled, owner: id) }
        return Attachment(session: session) { [weak self] in await self?.detach(app.process, owner: id, matching: session) }
    }

    private nonisolated func matchingBundle(_ identifier: String) throws(AutomationError) -> RunningApplication? {
        let matches = try AutomationError.catching(as: AutomationError.Reason.init) { () throws(ApplicationError) in
            try RunningApplication.all { application in application.bundleIdentifier == identifier }
        }
        return switch matches.count {
        case 0...1: matches.first
        default: throw .init(.unmatched(SearchError(subject: "running process", reason: .ambiguous, query: identifier, candidates: matches.map(\.process.rawValue).sorted())))
        }
    }

    public nonisolated func session(bundleIdentifier identifier: String) async throws(AutomationError) -> ApplicationSession {
        let cancelled = AutomationError(.cancelled)
        return try await launches.perform(for: identifier, cancelled: cancelled) { () async throws(AutomationError) in try await self.attach(bundleIdentifier: identifier, cancelled: cancelled) }
    }

    private func attach(bundleIdentifier identifier: String, cancelled: AutomationError) async throws(AutomationError) -> ApplicationSession {
        _ = try (held == nil ? Result<ServerConnection, AutomationError>.failure(cancelled) : connection).get()
        let running = try matchingBundle(identifier)
        let instance =
            switch running {
            case let running?: running
            case nil: try await openApplication(identifier)
            }
        return try await session(for: instance)
    }

    private func openApplication(_ identifier: String) async throws(AutomationError) -> RunningApplication {
        let installation =
            switch NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) {
            case let url?: try AutomationError.catching(as: AutomationError.Reason.init) { () throws(ApplicationError) in try Installation(at: url) }
            case nil: throw .init(.absent)
            }
        let held = try await foregroundGrant.holding(excluding: installation.runs) { () async throws(AutomationError) in
            try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(ApplicationError) in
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
        case (.failure(let failure), let released?): throw .init(.attempts([failure, released]))
        }
    }

    nonisolated func session(for instance: RunningApplication) async throws(AutomationError) -> ApplicationSession {
        let cancelled = AutomationError(.cancelled)
        return try await admissions.perform(for: instance.process, cancelled: cancelled) { () async throws(AutomationError) in try await self.attached(to: instance, cancelled: cancelled) }
    }

    private func attached(to instance: RunningApplication, cancelled: AutomationError, owner: UUID? = nil) async throws(AutomationError) -> ApplicationSession {
        let entry =
            switch held.map({ active in active[instance.process] }) {
            case (let entry?)?: entry
            case .some(nil): try start(instance)
            case nil: throw cancelled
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
            throw cancelled
        }
    }

    nonisolated func resolve(_ process: ProcessInstance, matching: () -> NSPredicate) async throws(AutomationError) -> ApplicationSession {
        try await session(for: instance(process, matching: matching))
    }

    public nonisolated func release(_ session: ApplicationSession) async { await release(session.instance.process, matching: session) }

    nonisolated func release(_ process: ProcessInstance, matching session: ApplicationSession? = nil) async { await detach(process, owner: nil, matching: session) }

    private nonisolated func detach(_ process: ProcessInstance, owner: UUID?, matching session: ApplicationSession?) async {
        await withTaskCancellationShield { _ = try? await admissions.perform(for: process, cancellation: .shield) { await self.drop(process, owner: owner, matching: session) } }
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

    private nonisolated func instance(_ process: ProcessInstance, matching: () -> NSPredicate) throws(AutomationError) -> RunningApplication {
        let found: RunningApplication =
            switch Result(catching: { () throws(ApplicationError) in try RunningApplication(process) }) {
            case .success(let found): found
            case .failure(let error) where [.notRunning, .system(.noSuchProcess)].contains(error.reason): throw AutomationError(.absent)
            case .failure(let error): throw AutomationError(error)
            }
        return switch found.application.matches(matching()) {
        case true: found
        case false: throw AutomationError(.outsideClaim)
        }
    }

    private func start(_ instance: RunningApplication) throws(AutomationError) -> HeldSession {
        _ = policy.accessibility == .attachedApplications ? Permission.accessibilityStatus(for: instance.bundleIdentifier, prompt: true) : .granted
        let session = ApplicationSession(instance, connection: try connection.get(), tables: tables, policy: policy, foregroundGrant: foregroundGrant, dictionaries: dictionaries)
        let entry = HeldSession(session: session)
        held?[instance.process] = entry
        pending.continuation.yield(entry)
        return entry
    }

    private func standing(_ session: ApplicationSession) -> ApplicationSession? { held?[session.instance.process].flatMap { entry in entry.session === session ? session : nil } }

    private func remove(_ session: ApplicationSession) {
        switch standing(session) {
        case let session?: held?[session.instance.process] = nil
        case nil: ()
        }
    }

    private func sessions() -> some AsyncSequence<ApplicationSession, Never> & Sendable {
        chain(
            (held.map { active in Array(active.values) } ?? []).async.compactMap { entry -> ApplicationSession? in
                _ = await entry.ready.stream().first { _ in true }
                return await self.standing(entry.session)
            }, followers.stream())
    }

    // --- [DIAGNOSTICS]

    nonisolated func diagnostics(
        of application: (url: URL, instance: ProcessInstance?)?, folders: [LogLine.Folder], since: Duration?, limit: Int, find: String?, matching: () -> NSPredicate
    ) async throws(AutomationError) -> DiagnosticsReport {
        let running = try application?.instance.map { (process: ProcessInstance) throws(AutomationError) -> RunningApplication in try instance(process, matching: matching) }
        let origin: (writes: (CrashReport) -> Bool, source: Result<LogEntry.Source, AutomationError>) =
            switch (running, application) {
            case (let running?, _): ({ report in report.isWritten(by: running.process) }, .success(.process(running.process)))
            case (nil, let application?):
                switch Bundle(url: try AutomationError.catching(as: AutomationError.Reason.init) { () throws(ApplicationError) in try Installation(at: application.url, matching: matching()).url })
                    .flatMap({ bundle in bundle.executableURL.map { executable in (bundle: bundle, executable: executable) } })
                {
                case let installed?: ({ report in report.isWritten(by: installed.bundle) }, .success(.executable(installed.executable)))
                case nil: ({ _ in false }, .failure(AutomationError(.absent)))
                }
            case (nil, nil):
                (
                    { report in report.isWritten(by: Bundle.main) },
                    Result { () throws(AutomationError) -> LogEntry.Source in try .process(AutomationError.catching(as: AutomationError.Reason.process, ProcessInstance.current)) }
                )
            }
        let earliest = [since.map { since in Date.now.addingTimeInterval(-(since / .seconds(1))) }, running?.launchDate].compactMap(\.self).max()
        let floor = earliest ?? .distantPast
        let reports = CrashReport.reports(since: floor, limit: limit, where: origin.writes)
        let sampled = running.map { running in Result { () throws(HostingError) in try ProcessSampler.samples(of: running.process, since: floor) } } ?? .success([])
        let logs = LogLine.newest(in: folders, since: earliest, limit: limit) { line in find.map { text in line.text.localizedCaseInsensitiveContains(text) } ?? true }
        let unified: EncodedResult<[LogEntry]> =
            switch origin.source {
            case .success(let source): EncodedResult(await Result { () async throws(HostingError) in try await LogEntry.history(of: source, since: floor, limit: limit, containing: find) })
            case .failure(let failure): EncodedResult(Result<[LogEntry], AutomationError>.failure(failure))
            }
        return DiagnosticsReport(
            reports: reports.reports, samples: Array((sampled[case: \.success] ?? []).prefix(limit)), logs: logs.lines, unified: unified,
            unreadable: (reports.failures + logs.failures + [sampled[case: \.failure]].compactMap(\.self)).map { error in EncodedError(error: error, causes: .nest) })
    }

    private nonisolated func report() async {
        let logger = Logger(label: String(reflecting: SessionRegistry.self))
        await CrashReport.written(since: .now).forEach { found in
            switch found {
            case .success(let report):
                let reached = (await held ?? [:]).filter { process, _ in report.isWritten(by: process) }.values.map(\.session)
                await withDiscardingTaskGroup { group in
                    reached.forEach { session in group.addTask { await session.emit(.reported(report: report)) } }
                }
            case .failure(let failure): logger.warning("Diagnostic report could not be read", error: failure)
            }
        }
    }

    // --- [STREAMS]

    nonisolated func states(
        of matching: @escaping @Sendable (NSRunningApplication) -> Bool
    ) -> some AsyncSequence<Result<OrderedDictionary<RunningApplication, TrackedState>, AutomationError>, Never> & Sendable {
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
        let listing: @Sendable () -> Result<[InstanceState.Window], AutomationError> = { [connection] in connection.map { connection in InstanceState.Window.listed(in: connection) } }
        let hosts = ServerConnection.statusItemHosts.keys.map { host in
            Result { () throws(AutomationError) -> AXObserverSession in
                let observer = try AutomationError.catching(as: AutomationError.Reason.init) { () throws(WindowServerError) in try AXObserverSession(pid: host) { _, _, _ in recount.yield() } }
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
            extendLifetime(observers)
        }
        let refusals = refused + hosts.compactMap { host in host[case: \.failure] }
        let changes = merge(
            chain((refusals.map(Change.refused) + [.recount]).async, recounts.map { _ in Change.recount }),
            merge(
                relists.map { _ in AutomationError?.none }, notices(of: Self.structural, bufferingPolicy: .bufferingNewest(1)).map { notice in notice[case: \.failure] },
                notices(of: Self.geometry, bufferingPolicy: .bufferingNewest(1)).debounce(for: policy.geometryDebounce).map { notice in notice[case: \.failure] }
            ).map { failure in failure.map(Change.refused) ?? .relist },
            updates(for: matching).compactMap { update -> Change? in
                switch update.message {
                case nil: Change.released(update.instance)
                case let message?: message.state.map { state in Change.watched(instance: update.instance, state: TrackedState(state: state, language: update.language)) }
                }
            })
        return changes.reductions(into: Inventory()) { [axWorkers] inventory, change in
            switch change {
            case .recount:
                let windows = listing()
                inventory.counts =
                    switch axWorkers {
                    case let workers?: await Result { () async throws(AutomationError) in try await InstanceState.Activity.statusItems(using: workers) }
                    case nil: .success([:])
                    }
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LoginSession {
    static func changes(from sessions: SessionRegistry) -> some AsyncSequence<Result<Self, AutomationError>, Never> & Sendable {
        merge(changes().map(Result<Self, AutomationError>.success), sessions.notices(of: SessionRegistry.secureInput).map { notice in notice.map { _ in Self.current() } })
    }

    @discardableResult static func require() throws(AutomationError) -> Self {
        let session = current()
        return switch session.availability {
        case .available: session
        case .notOnConsole: throw .init(.notOnConsole)
        case .screenLocked: throw .init(.screenLocked)
        case .displayAsleep: throw .init(.displayAsleep)
        }
    }
}
