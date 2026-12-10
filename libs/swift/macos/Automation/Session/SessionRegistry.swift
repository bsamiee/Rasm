package import AppKit
@unsafe @preconcurrency import ApplicationServices.HIServices
package import Applications
import AsyncAlgorithms
import CasePathsCore
import Concurrency
import Desktop
package import Diagnostics
import Encoding
import Errors
import Files
package import Foundation
package import OrderedCollections
package import Processes
import Synchronization
import System
import WindowServer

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
        let instance: Instance
        let message: ApplicationSession.Message?
        let language: Locale.Language
    }

    package struct TrackedState: Equatable, Sendable {
        package var state: InstanceState
        package let language: Locale.Language?
    }

    private enum Change: Sendable {
        case listed(Result<OrderedDictionary<Instance, InstanceState>, AutomationError>)
        case watched(instance: Instance, state: TrackedState)
        case released(Instance)
    }

    // --- [CONSTANTS]

    private static let geometryNotifications: Set<WindowNotification> = [.moved, .resized, .addedToSpace, .removedFromSpace]
    private static let structuralNotifications: Set<WindowNotification> = [
        .created, .destroyed, .shown, .hidden, .activeSpaceChanged, .appUnresponsive, .appResponsive,
    ]

    // --- [STATE]

    private var held: [ProcessInstance: ApplicationSession] = [:]
    private var reporting: Task<Void, Never>?
    private let followers: Mutex<[UUID: AsyncStream<ApplicationSession>.Continuation]?> = Mutex([:])
    private let serverConnection: Result<ServerConnection, AutomationError>
    private let staleTableRemoval: AutomationError?

    // --- [INITIALIZATION]

    package init() {
        let timed: AXError = AXUIElementCreateSystemWide().setMessagingTimeout(Float(messagingTimeout / .seconds(1)))
        serverConnection = Result { () throws(AutomationError) in
            guard timed == .success else {
                throw AutomationError(timed, subject: "system-wide AX messaging timeout", process: nil)
            }
            do throws(WindowServerError) {
                return try ServerConnection()
            } catch {
                throw AutomationError(error)
            }
        }
        staleTableRemoval =
            switch Result(catching: { () throws -> Void in
                let tables: [URL] =
                    try ApplicationSession.tables.ifPresent { () throws -> [URL] in
                        try FileManager.default.contentsOfDirectory(at: ApplicationSession.tables, includingPropertiesForKeys: nil)
                    } ?? []
                for table in tables where ProcessInstance(rawValue: table.lastPathComponent)?.hasExited != false {
                    try FileManager.default.removeItem(at: table)
                }
            }) {
                case .success:
                    nil
                case .failure(let error):
                    AutomationError(subject: ApplicationSession.tables.path(percentEncoded: false), cause: error)
            }
    }

    // --- [NOTICES]

    nonisolated func notices(of notifications: Set<WindowNotification>, from owner: pid_t? = nil) -> AsyncStream<Result<Notice, AutomationError>> {
        switch serverConnection {
            case .failure(let failure):
                return AsyncStream { continuation in
                    continuation.yield(.failure(failure))
                    continuation.finish()
                }
            case .success(let connection):
                let slsKinds = Set(notifications.compactMap(\.serverNotification))
                let isWindowed = !notifications.isDisjoint(with: WindowNotification.windowed)
                let catalog = WindowCatalog(connection: connection)
                let (stream, continuation) = AsyncStream<Result<Notice, AutomationError>>.makeStream()
                let watcher = Task {
                    if isWindowed, let owner {
                        let initial = catalog.allWindows(options: []).filter { record in record.ownerPID == owner }.map(\.id)
                        connection.addObservedWindows(initial)
                    }
                    let events = connection.notifications(for: slsKinds)
                    for await event in events {
                        guard let parsed = WindowNotification.parse(event), notifications.contains(parsed.notification) else { continue }
                        switch (parsed.window, parsed.owner, owner) {
                            case (let window?, _, let expected?):
                                let windowOwner = catalog.window(id: window)?.ownerPID
                                guard windowOwner == expected || parsed.notification == .destroyed else { continue }
                                if parsed.notification == .created { connection.addObservedWindows([window]) }
                                if parsed.notification == .destroyed { connection.removeObservedWindows([window]) }
                                continuation.yield(.success(Notice(notification: parsed.notification, window: window, owner: windowOwner)))
                            case (let window?, _, nil):
                                if parsed.notification == .created { connection.addObservedWindows([window]) }
                                if parsed.notification == .destroyed { connection.removeObservedWindows([window]) }
                                continuation.yield(.success(Notice(notification: parsed.notification, window: window, owner: nil)))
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
                    continuation.finish()
                }
                continuation.onTermination = { _ in watcher.cancel() }
                return stream
        }
    }

    // --- [SESSIONS]

    func instance(_ process: ProcessInstance, matching: @Sendable () -> NSPredicate) throws(AutomationError) -> Instance {
        let lookup: Result<Instance?, AutomationError> =
            if let session = held[process] {
                .success(session.instance)
            } else {
                Result { () throws(ApplicationError) -> Instance? in
                    try RunningApplication.all { application in application.processIdentifier == process.pid }.first
                }
                .mapError(AutomationError.init)
            }
        let running: Instance? =
            switch lookup {
                case .success(let found): found
                case .failure(let error) where error.reason == .system(.noSuchProcess): nil
                case .failure(let error): throw error
            }
        guard let found = running, found.process == process, !found.isTerminated else {
            throw AutomationError(subject: "process \(process.pid)", reason: .absent)
        }
        guard matching().evaluate(with: found.application) else {
            throw AutomationError(subject: found.displayName, reason: .outsideClaim)
        }
        return found
    }

    func session(for instance: Instance) async -> ApplicationSession {
        if let active = held[instance.process] { return active }
        let connection: ServerConnection =
            switch serverConnection {
                case .success(let active):
                    active
                case .failure:
                    switch Result(catching: { () throws(WindowServerError) in try ServerConnection() }) {
                        case .success(let opened): opened
                        case .failure(let error): preconditionFailure("Unable to open WindowServer connection: \(error)")
                    }
            }
        let started = ApplicationSession(instance, connection: connection)
        held[instance.process] = started
        let windowed: Set<WindowNotification> = Set(WindowNotification.allCases).subtracting([.secureInputEnabled, .secureInputDisabled])
        await started.start(windows: notices(of: windowed, from: instance.process.pid)) { [weak self] in
            await self?.remove(instance.process, started)
        }
        let targets: [AsyncStream<ApplicationSession>.Continuation] = followers.withLock { following in Array((following ?? [:]).values) }
        for target in targets { target.yield(started) }
        if reporting == nil {
            reporting = Task { await self.report() }
        }
        return started
    }

    package func resolve(_ process: ProcessInstance, matching: @Sendable () -> NSPredicate) async throws(AutomationError) -> ApplicationSession {
        try await session(for: instance(process, matching: matching))
    }

    package func finish() async {
        let reportTask = exchange(&reporting, with: nil)
        reportTask?.cancel()
        let ending: [UUID: AsyncStream<ApplicationSession>.Continuation] = followers.withLock { following in following.take() } ?? [:]
        for continuation in ending.values { continuation.finish() }
        let active: [ApplicationSession] = Array(held.values)
        held.removeAll()
        await withDiscardingTaskGroup { group in
            for session in active { group.addTask { await session.finish() } }
        }
        await reportTask?.value
    }

    package func release(_ process: ProcessInstance) async {
        guard let session = held.removeValue(forKey: process) else { return }
        await session.finish()
    }

    private func remove(_ process: ProcessInstance, _ session: ApplicationSession) {
        if held[process] === session { held[process] = nil }
    }

    private func sessions() -> AsyncStream<ApplicationSession> {
        let (stream, continuation) = AsyncStream<ApplicationSession>.makeStream()
        let id = UUID()
        let current = Array(held.values)
        let listening: Bool = followers.withLock { following in
            guard following != nil else { return false }
            following?[id] = continuation
            return true
        }
        for session in current { continuation.yield(session) }
        if listening {
            continuation.onTermination = { [weak self] _ in
                _ = self?.followers.withLock { following in following?.removeValue(forKey: id) }
            }
        } else {
            continuation.finish()
        }
        return stream
    }

    // --- [DIAGNOSTICS]

    package nonisolated func diagnostics(
        application: (url: URL, instance: ProcessInstance?)?,
        folders: [LogLine.Folder],
        since: Duration?,
        limit: Int,
        find: String?,
        matching: @escaping @Sendable () -> NSPredicate,
    ) async throws(AutomationError) -> DiagnosticsReport {
        let predicate = matching()
        let running: Instance? = if let process = application?.instance { try await instance(process, matching: matching) } else { nil }
        let bundle: Bundle? =
            switch (running, application) {
                case (nil, let app?):
                    switch Result(catching: { () throws(ApplicationError) in try Installation(at: app.url, matching: predicate).url }) {
                        case .success(let url): Bundle(url: url)
                        case .failure(let error): throw AutomationError(error)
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
        let (samples, unsampled): ([URL], [DiagnosticError]) =
            switch Result(catching: { () throws(DiagnosticError) -> [URL] in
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
                    case (nil, let application?, nil): throw AutomationError(subject: application.url.path(percentEncoded: false), reason: .absent)
                }
            return try await LogEntry.history(of: source, since: earliest ?? .distantPast, limit: limit, containing: find)
        }
        let unreadable: [[any ModuleError]] = [reports.failures, logs.failures, unsampled]
        return DiagnosticsReport(
            reports: reports.reports,
            samples: samples,
            logs: logs.lines,
            unified: EncodedResult(unified),
            unreadable: unreadable.flatMap(\.self).map { error in EncodedError(error: error) },
        )
    }

    private func report() async {
        let began: Date = .now
        for await found in CrashReport.written(since: began) {
            await deliver(found)
        }
    }

    private func deliver(_ found: Result<CrashReport, DiagnosticError>) async {
        let reached: [ApplicationSession] = held.filter { process, _ in
            switch found {
                case .success(let report): report.isWritten(by: process)
                case .failure: true
            }
        }.values.map(\.self)
        for session in reached {
            await session.report(found)
        }
    }

    // --- [STREAMS]

    package nonisolated func updates(for matching: @escaping @Sendable (NSRunningApplication) -> Bool) -> some AsyncSequence<Update, Never> & Sendable {
        let (output, delivery) = AsyncStream<Update>.makeStream()
        let following = Task {
            await withDiscardingTaskGroup { group in
                var followed: [ProcessInstance: ApplicationSession] = [:]
                for await session in await self.sessions() {
                    guard matching(session.instance.application), followed[session.instance.process] == nil else { continue }
                    followed[session.instance.process] = session
                    group.addTask {
                        let language: Locale.Language = await session.language
                        let messages = await session.messages().map(Optional.some)
                        for await message in chain(messages, [nil].async) {
                            delivery.yield(Update(instance: session.instance, message: message, language: language))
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
    ) -> some AsyncSequence<Result<OrderedDictionary<Instance, TrackedState>, AutomationError>, Never> & Sendable {
        let (output, delivery) = AsyncStream<Result<OrderedDictionary<Instance, TrackedState>, AutomationError>>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (recounts, recount) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (relists, relist) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (geometryEvents, geometryEvent) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (noticeFailures, noticeFailure) = AsyncStream<AutomationError>.makeStream()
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
            for await _ in geometryEvents.debounce(for: .milliseconds(50)) {
                relist.yield()
            }
        }
        let catalogResult: Result<WindowCatalog, AutomationError> = serverConnection.map(WindowCatalog.init(connection:))
        let connectionID: Int32 =
            switch serverConnection {
                case .success(let connection): connection.sharedConnectionID
                case .failure: 0
            }
        let bars: Result<[InstanceState.Window], AutomationError> = catalogResult.flatMap { catalog in
            Result { () throws(AutomationError) in
                try InstanceState.Activity.statusBars(in: InstanceState.Window.all(.optionAll, catalog: catalog))
            }
        }
        let hosts: [Result<ElementObservation, AutomationError>] = Set((bars[case: \.success] ?? []).map(\.owner)).map { host in
            Result { () throws(AutomationError) in
                let observer = try ElementObservation(process: host, connectionID: connectionID) { _, _, _ in recount.yield() }
                let application = AXUIElement.application(for: host)
                let refused: AXError? = [NSAccessibility.Notification.layoutChanged, .uiElementDestroyed]
                    .map { name in observer.addNotification(name, for: application) }
                    .first { answer in answer != .success }
                if let refused {
                    let hostName = ServerConnection.processDisplayName(of: host) ?? "menu bar"
                    throw AutomationError(refused, subject: "status item notifications of \(hostName)", process: host)
                }
                return observer
            }
        }
        let activeObservers: [ElementObservation] = hosts.compactMap { host in host[case: \.success] }
        let refused: [AutomationError] = hosts.compactMap { host in host[case: \.failure] } + [bars[case: \.failure], staleTableRemoval].compactMap(\.self)
        let refusals = refused.map(Result<Bool, AutomationError>.failure).async
        let recounted = chain(refusals, recounts.map { () -> Result<Bool, AutomationError> in .success(true) })
        let triggers = merge(recounted, relists.map { () -> Result<Bool, AutomationError> in .success(false) }, noticeFailures.map(Result<Bool, AutomationError>.failure))
        let counted: (counts: Result<[pid_t: Int], AutomationError>, change: Change) = (.success([:]), .listed(.success([:])))
        let listed = triggers.reductions(into: counted) { held, trigger in
            guard case .success(let recount) = trigger else {
                held.change = .listed(trigger.map { _ in [:] })
                return
            }
            let listing: Result<[InstanceState.Window], AutomationError> = catalogResult.flatMap { catalog in
                Result { () throws(AutomationError) in
                    try InstanceState.Window.all(.optionAll, catalog: catalog)
                }
            }
            if recount {
                held.counts = Result { () throws(AutomationError) in
                    try InstanceState.Activity.statusItems(hostedIn: listing.get())
                }
            }
            let counts: Result<[pid_t: Int], AutomationError> = held.counts
            let running: Result<(instances: [Instance], windows: [pid_t: [InstanceState.Window]]), AutomationError> = Result { () throws(AutomationError) in
                let instances: [Instance] =
                    switch Result(catching: { () throws(ApplicationError) in
                        try RunningApplication.all { application in application.activationPolicy != .prohibited && matching(application) }
                    }) {
                        case .success(let apps): apps
                        case .failure(let error): throw AutomationError(error)
                    }
                let windows: [InstanceState.Window] = try listing.get()
                return (instances, Dictionary(grouping: windows, by: \.owner))
            }
            held.change = .listed(
                running.map { listed in
                    OrderedDictionary(
                        uniqueKeysWithValues: listed.instances.map { instance in
                            let read = Result { () throws(AutomationError) -> InstanceState.Activity in
                                let serial: ProcessSerial? = ProcessSerial(process: instance.process.pid)
                                let pending: Duration? = try AutomationError.mapping { try serial?.pendingEventAge() }
                                let thread: MainThread.Status? =
                                    switch Result(catching: { () throws(Errno) -> MainThread.Status? in
                                        try pending.map { _ throws(Errno) -> MainThread.Status in try MainThread(of: instance.process).state }
                                    }) {
                                        case .success(let status): status
                                        case .failure(let error): throw AutomationError(subject: instance.displayName, reason: .system(error))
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
        let seed: (listed: Result<OrderedDictionary<Instance, InstanceState>, AutomationError>, watched: OrderedDictionary<Instance, TrackedState>) = (.success([:]), [:])
        let held = merge(listed, activeUpdates).reductions(into: seed) { held, change in
            switch change {
                case .listed(let listing):
                    held.listed = listing
                    let items: OrderedDictionary<Instance, InstanceState>? =
                        if case .success(let items) = listing { items } else { nil }
                    held.watched.removeAll { instance, watched in
                        watched.state.is(\.exited) && items?[instance] == nil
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
    ) -> some AsyncSequence<(events: [Result<InstanceEvent, AutomationError>], observations: [ApplicationSession.SessionSnapshot]), Never> & Sendable {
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
            let events: [Result<InstanceEvent, AutomationError>] = batch.compactMap { message in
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
    package static func changes(from sessions: SessionRegistry) -> some AsyncSequence<Result<Self, AutomationError>, Never> & Sendable {
        let secureNotices: Set<WindowNotification> = [.secureInputEnabled, .secureInputDisabled]
        let secureInput: AsyncStream<Result<SessionRegistry.Notice, AutomationError>> = sessions.notices(of: secureNotices)
        let sessionChanges = Self.changes().map { session in Result<Self, AutomationError>.success(session) }
        let secureChanges = secureInput.map { delivered in delivered.map { _ in Self.current() } }
        return merge(sessionChanges, secureChanges)
    }

    package static func require(_ subject: String) throws(AutomationError) {
        let reason: AutomationError.Reason? =
            switch Self.current().availability {
                case .notOnConsole: .notOnConsole
                case .screenLocked: .screenLocked
                case .displayAsleep: .displayAsleep
                case .available: nil
            }
        if let reason {
            throw AutomationError(subject: subject, reason: reason)
        }
    }
}
