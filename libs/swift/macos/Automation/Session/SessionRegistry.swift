package import AppKit
@unsafe @preconcurrency import ApplicationServices
import Applications
import AsyncAlgorithms
import CasePathsCore
package import Diagnostics
package import Encoding
import Files
package import Host
package import OrderedCollections
package import Processes
import Synchronization
import System

import struct os.OSAllocatedUnfairLock

// --- [SERVICES] ------------------------------------------------------------------------

package actor SessionRegistry {
    // --- [STATE]

    private static let geometryNotifications: Set<WindowNotification> = [.moved, .resized, .addedToSpace, .removedFromSpace]
    private static let structuralNotifications: Set<WindowNotification> = [.created, .destroyed, .shown, .hidden, .activeSpaceChanged, .appUnresponsive, .appResponsive]

    private var held: [ProcessInstance: ApplicationSession] = [:]
    private var reporting: Task<Void, Never>?
    private let followers: Mutex<[UUID: AsyncStream<ApplicationSession>.Continuation]?> = Mutex([:])
    private let windowServer: Result<WindowServerConnection, ApplicationFailure>
    private let staleTableRemoval: ApplicationFailure?

    package init() {
        let timed: AXError = AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), Float(messagingTimeout / .seconds(1)))
        windowServer = Result { () throws(ApplicationFailure) in
            guard timed == .success else { throw ApplicationFailure(timed, subject: "system-wide AX messaging timeout", process: nil) }
            return try WindowServerConnection()
        }
        do {
            let tables: [URL] =
                try ApplicationSession.tables.ifPresent { () throws -> [URL] in try FileManager.default.contentsOfDirectory(at: ApplicationSession.tables, includingPropertiesForKeys: nil) } ?? []
            for table in tables where ProcessInstance(rawValue: table.lastPathComponent)?.hasExited != false { try FileManager.default.removeItem(at: table) }
            staleTableRemoval = nil
        } catch {
            staleTableRemoval = ApplicationFailure(subject: ApplicationSession.tables.path(percentEncoded: false), cause: error)
        }
    }

    nonisolated func notices(of notifications: Set<WindowNotification>, from owner: pid_t? = nil) -> AsyncStream<Result<WindowServerConnection.Notice, ApplicationFailure>> {
        switch windowServer {
            case .success(let connection): connection.notices(of: notifications, from: owner)
            case .failure(let failure):
                AsyncStream { continuation in
                    continuation.yield(.failure(failure))
                    continuation.finish()
                }
        }
    }

    // --- [SESSIONS]

    func instance(_ process: ProcessInstance, matching: @Sendable () -> NSPredicate) throws(ApplicationFailure) -> Instance {
        let running: Instance?
        do throws(ApplicationFailure) {
            running =
                if let session = held[process] {
                    session.instance
                } else {
                    try NSRunningApplication(processIdentifier: process.pid).map { application throws(ApplicationFailure) in try Instance(application) }
                }
        } catch  where error.reason == .system(.noSuchProcess) {
            running = nil
        }
        guard let found = running, found.process == process, !found.application.isTerminated else {
            throw ApplicationFailure(subject: "process \(process.pid)", reason: .absent)
        }
        let application: NSRunningApplication = found.application
        guard Installation.matches(matching(), bundleIdentifier: application.bundleIdentifier, displayName: application.localizedName, bundle: application.bundleURL) else {
            throw ApplicationFailure(subject: application.name, reason: .outsideClaim)
        }
        return found
    }

    func session(for instance: Instance) async -> ApplicationSession {
        if let existing = held[instance.process] { return existing }
        let started = ApplicationSession(instance)
        held[instance.process] = started
        if reporting == nil { reporting = Task { await self.report() } }
        let windowed: Set<WindowNotification> = Set(WindowNotification.allCases).subtracting([.secureInputEnabled, .secureInputDisabled])
        await started.start(windows: notices(of: windowed, from: instance.process.pid)) { await self.remove(instance.process, started) }
        let targets: [AsyncStream<ApplicationSession>.Continuation] = followers.withLock { following in Array((following ?? [:]).values) }
        for follower in targets { follower.yield(started) }
        return started
    }

    package func resolve(_ process: ProcessInstance, matching: @Sendable () -> NSPredicate) async throws(ApplicationFailure) -> ApplicationSession {
        await session(for: try instance(process, matching: matching))
    }

    package func finish() async {
        let reportTask = exchange(&reporting, with: nil)
        reportTask?.cancel()
        let ending: [UUID: AsyncStream<ApplicationSession>.Continuation] = followers.withLock { following in following.take() } ?? [:]
        for follower in ending.values { follower.finish() }
        let active: [ApplicationSession] = Array(held.values)
        await withDiscardingTaskGroup { group in
            for session in active { group.addTask(name: session.instance.application.name) { await session.finish() } }
        }
        await reportTask?.value
    }

    package func release(_ process: ProcessInstance) async {
        guard let released = held.removeValue(forKey: process) else { return }
        await released.finish()
    }

    private func remove(_ process: ProcessInstance, _ session: ApplicationSession) { if held[process] === session { held[process] = nil } }

    private func sessions() -> AsyncStream<ApplicationSession> {
        let (stream, continuation) = AsyncStream<ApplicationSession>.makeStream()
        let id = UUID()
        continuation.onTermination = { [weak self] _ in self?.followers.withLock { following in following?[id] = nil } }
        let listening: Bool = followers.withLock { following in
            following?[id] = continuation
            return following != nil
        }
        if listening {
            for session in held.values { continuation.yield(session) }
        } else {
            continuation.finish()
        }
        return stream
    }

    // --- [DIAGNOSTICS]

    package struct DiagnosticsReport: Encodable, Sendable {
        private enum CodingKeys: CodingKey {
            case reports, samples, logs, unified, unreadable
        }

        let reports: [DiagnosticReport]
        let samples: [URL]
        let logs: [LogLine]
        let unified: EncodedResult<[LogEntry]>
        let unreadable: [any ModuleError]

        package func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(reports, forKey: .reports)
            try fields.encode(samples, forKey: .samples)
            try fields.encode(logs, forKey: .logs)
            try fields.encode(unified, forKey: .unified)
            var failures = fields.nestedUnkeyedContainer(forKey: .unreadable)
            for failure in unreadable { try failures.encode(failure) }
        }
    }

    package nonisolated func diagnostics(
        application: (url: URL, instance: ProcessInstance?)?,
        folders: [LogLine.Folder],
        since: Duration?,
        limit: Int,
        find: String?,
        matching: @escaping @Sendable () -> NSPredicate,
    ) async throws(ApplicationFailure) -> DiagnosticsReport {
        let predicate = matching()
        let running: Instance? = if let process = application?.instance { try await instance(process, matching: matching) } else { nil }
        let bundle: Bundle?
        if running == nil {
            if let application {
                do throws(ApplicationsFailure) {
                    bundle = Bundle(url: try Installation(at: application.url, matching: predicate).url)
                } catch {
                    throw ApplicationFailure(error)
                }
            } else {
                bundle = Bundle.main
            }
        } else {
            bundle = nil
        }
        let owns: (DiagnosticReport) -> Bool =
            switch (running?.process, bundle) {
                case (.some(let process), _): { report in report.isWritten(by: process) }
                case (.none, .some(let bundle)): { report in report.isWritten(by: bundle) }
                case (.none, .none): { _ in false }
            }
        let earliest = [since.map { since in Date.now.addingTimeInterval(-(since / .seconds(1))) }, running?.application.launchDate].compactMap(\.self).max()
        let reports = DiagnosticReport.reports(since: earliest ?? .distantPast, limit: limit, where: owns)
        let (samples, unsampled): ([URL], [ProcessFailure]) =
            switch Result(catching: { () throws(ProcessFailure) -> [URL] in try running?.process.samples(since: earliest ?? .distantPast) ?? [] }) {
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
                    case (nil, let application?, nil): throw ApplicationFailure(subject: application.url.path(percentEncoded: false), reason: .absent)
                }
            return try await LogEntry.history(of: source, since: earliest ?? .distantPast, limit: limit, containing: find)
        }
        let unreadable: [[any ModuleError]] = [reports.failures, logs.failures, unsampled]
        return DiagnosticsReport(reports: reports.reports, samples: samples, logs: logs.lines, unified: EncodedResult(unified), unreadable: unreadable.flatMap(\.self))
    }

    private func report() async {
        let began: Date = .now
        await withDiscardingTaskGroup { group in
            for directory in DiagnosticReport.directories {
                group.addTask(name: directory.path(percentEncoded: false)) {
                    for await found in DiagnosticReport.written(since: began, in: directory) { await self.deliver(found) }
                }
            }
        }
    }

    private func deliver(_ found: Result<DiagnosticReport, DiagnosticFailure>) async {
        let reached: [ApplicationSession] = held.filter { process, _ in
            found[case: \.success].map { report in report.kind != .crash && report.isWritten(by: process) } ?? true
        }
        .map(\.value)
        for session in reached { await session.report(found) }
    }

    // --- [UPDATES]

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
        case listed(Result<OrderedDictionary<Instance, InstanceState>, ApplicationFailure>)
        case watched(instance: Instance, state: TrackedState)
        case released(Instance)
    }

    package nonisolated func updates(for matching: @escaping @Sendable (NSRunningApplication) -> Bool) -> some AsyncSequence<Update, Never> & Sendable {
        let (output, delivery) = AsyncStream<Update>.makeStream()
        let following = Task {
            await withDiscardingTaskGroup { group in
                var followed: [ProcessInstance: ApplicationSession] = [:]
                for await session in await self.sessions()
                where matching(session.instance.application) && followed.updateValue(session, forKey: session.instance.process) !== session {
                    group.addTask(name: session.instance.application.name) {
                        let language: Locale.Language = await session.language
                        let messages = await session.messages().map(Optional.some)
                        for await message in chain(messages, [ApplicationSession.Message?.none].async) {
                            delivery.yield(Update(instance: session.instance, message: message, language: language))
                        }
                    }
                }
            }
        }
        delivery.onTermination = { _ in following.cancel() }
        return output.share(bufferingPolicy: .unbounded)
    }

    package nonisolated func states(
        of matching: @escaping @Sendable (NSRunningApplication) -> Bool,
        following updates: some AsyncSequence<Update, Never> & Sendable,
    ) -> some AsyncSequence<Result<OrderedDictionary<Instance, TrackedState>, ApplicationFailure>, Never> & Sendable {
        let (output, delivery) = AsyncStream<Result<OrderedDictionary<Instance, TrackedState>, ApplicationFailure>>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (recounts, recount) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (relists, relist) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (geometryEvents, geometryEvent) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (noticeFailures, noticeFailure) = AsyncStream<ApplicationFailure>.makeStream()
        let observations: [NSKeyValueObservation] = [
            NSWorkspace.shared.observe(\.runningApplications, options: [.initial]) { _, _ in recount.yield() },
            NSWorkspace.shared.observe(\.frontmostApplication) { _, _ in relist.yield() },
        ]
        let windowed = notices(of: Self.structuralNotifications.union(Self.geometryNotifications))
        let relisting = Task {
            for await notice in windowed {
                switch notice {
                    case .failure(let failure):
                        noticeFailure.yield(failure)
                    case .success(let received):
                        if Self.geometryNotifications.contains(received.notification) {
                            geometryEvent.yield()
                        } else {
                            relist.yield()
                        }
                }
            }
        }
        let debouncedGeometry = Task {
            for await _ in geometryEvents.debounce(for: .milliseconds(100)) { relist.yield() }
        }
        let bars: Result<[InstanceState.Window], ApplicationFailure> = Result { () throws(ApplicationFailure) in try InstanceState.Activity.statusBars(in: InstanceState.Window.all(.optionAll)) }
        let hosts: [Result<AXNotificationObserver, ApplicationFailure>] = Set((bars[case: \.success] ?? []).map(\.owner)).map { host in
            Result { () throws(ApplicationFailure) -> AXNotificationObserver in
                let observer = try AXNotificationObserver(process: host) { _, _, _ in recount.yield() }
                let application: AXUIElement = AXUIElementCreateApplication(host)
                let refused: AXError? = [NSAccessibility.Notification.layoutChanged, .uiElementDestroyed]
                    .map { notification in observer.addNotification(notification, for: application) }
                    .first { registered in registered != .success }
                guard let refused else { return observer }
                throw ApplicationFailure(refused, subject: "status item notifications of \(NSRunningApplication(processIdentifier: host)?.localizedName ?? "menu bar")", process: host)
            }
        }
        let activeObservers: [AXNotificationObserver] = hosts.compactMap { host in host[case: \.success] }
        let refused: [ApplicationFailure] = hosts.compactMap { host in host[case: \.failure] } + [bars[case: \.failure], staleTableRemoval].compactMap(\.self)
        let refusals = refused.map(Result<Bool, ApplicationFailure>.failure).async
        let recounted = chain(refusals, recounts.map { () -> Result<Bool, ApplicationFailure> in .success(true) })
        let triggers = merge(recounted, relists.map { () -> Result<Bool, ApplicationFailure> in .success(false) }, noticeFailures.map(Result<Bool, ApplicationFailure>.failure))
        let counted: (counts: Result<[pid_t: Int], ApplicationFailure>, change: Change) = (.success([:]), .listed(.success([:])))
        let listed = triggers.reductions(into: counted) { held, trigger in
            guard case .success(let recount) = trigger else {
                held.change = .listed(trigger.map { _ in [:] })
                return
            }
            let listing: Result<[InstanceState.Window], ApplicationFailure> = Result { () throws(ApplicationFailure) in try InstanceState.Window.all(.optionAll) }
            if recount { held.counts = Result { () throws(ApplicationFailure) in try InstanceState.Activity.statusItems(hostedIn: listing.get()) } }
            let counts: Result<[pid_t: Int], ApplicationFailure> = held.counts
            let running: Result<(instances: [Instance], windows: [pid_t: [InstanceState.Window]]), ApplicationFailure> = Result { () throws(ApplicationFailure) in
                let instances: [Instance] = try NSWorkspace.shared.instances { application in application.activationPolicy != .prohibited && matching(application) }
                let windows: [InstanceState.Window] = try InstanceState.Window.querySpaces(of: listing.get())
                return (instances, Dictionary(grouping: windows, by: \.owner))
            }
            held.change = .listed(
                running.map { listed in
                    OrderedDictionary(
                        uniqueKeysWithValues: listed.instances.map { instance in
                            let read = Result { () throws(ApplicationFailure) -> InstanceState.Activity in
                                let serial: ProcessSerialNumber? = ProcessSerialNumber(process: instance.process.pid)
                                let pending: Duration? = try serial.flatMap { serial throws(ApplicationFailure) -> Duration? in try serial.pendingEventAge() }
                                let thread: MainThread.Status?
                                do throws(Errno) { thread = try pending.map { _ throws(Errno) -> MainThread.Status in try MainThread(of: instance.process).state } } catch {
                                    throw ApplicationFailure(subject: instance.application.name, reason: .system(error))
                                }
                                let status: InstanceState.Activity.Status =
                                    switch (thread, instance.application.isFinishedLaunching) {
                                        case (let thread?, _): .unresponsive(thread: thread)
                                        case (nil, true): .responding
                                        case (nil, false): .launching
                                    }
                                return InstanceState.Activity(
                                    status: status,
                                    active: instance.application.isActive,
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
        let seed: (listed: Result<OrderedDictionary<Instance, InstanceState>, ApplicationFailure>, watched: OrderedDictionary<Instance, TrackedState>) = (.success([:]), [:])
        let held = merge(listed, activeUpdates).reductions(into: seed) { held, change in
            switch change {
                case .listed(let listing):
                    held.listed = listing
                    held.watched.removeAll { instance, watched in watched.state.is(\.exited) && listing[case: \.success]?[instance] == nil }
                case .watched(let instance, let state): held.watched[instance] = state
                case .released(let instance) where held.watched[instance]?.state.is(\.exited) == false: held.watched[instance] = nil
                case .released: break
            }
        }
        let projected = held.map { held in
            held.listed.map { listing in
                listing.mapValues { state in TrackedState(state: state, language: nil) }
                    .merging(held.watched) { listed, watched in
                        guard var activity = watched.state[case: \.running] else { return watched }
                        activity.statusItems = listed.state[case: \.running]?.statusItems
                        return TrackedState(state: .running(activity), language: watched.language)
                    }
            }
        }
        .removeDuplicates()
        let runner = Task {
            defer {
                relisting.cancel()
                debouncedGeometry.cancel()
                recount.finish()
                relist.finish()
                geometryEvent.finish()
                noticeFailure.finish()
                for observation in observations { observation.invalidate() }
                extendLifetime(activeObservers)
                delivery.finish()
            }
            for await snapshot in projected { delivery.yield(snapshot) }
        }
        delivery.onTermination = { _ in runner.cancel() }
        return output
    }

    package nonisolated func reports(
        from updates: some AsyncSequence<Update, Never> & Sendable
    ) -> some AsyncSequence<(events: [Result<InstanceEvent, ApplicationFailure>], observations: [ApplicationSession.SessionSnapshot]), Never> & Sendable {
        let held = OSAllocatedUnfairLock<[ApplicationSession.Message]>(initialState: [])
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
            let events: [Result<InstanceEvent, ApplicationFailure>] = batch.compactMap { message in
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
    package static func changes(from sessions: SessionRegistry) -> some AsyncSequence<Result<Self, ApplicationFailure>, Never> & Sendable {
        let secureNotices: Set<WindowNotification> = [.secureInputEnabled, .secureInputDisabled]
        let secureInput: AsyncStream<Result<WindowServerConnection.Notice, ApplicationFailure>> = sessions.notices(of: secureNotices)
        let sessionChanges = Self.changes().map { session in Result<Self, ApplicationFailure>.success(session) }
        let secureChanges = secureInput.map { delivered in delivered.map { _ in Self.current() } }
        return merge(sessionChanges, secureChanges).removeDuplicates()
    }

    package static func require(_ subject: String) throws(ApplicationFailure) {
        let reason: ApplicationFailure.Reason? =
            switch current().availability {
                case .available: nil
                case .notOnConsole: .notOnConsole
                case .screenLocked: .screenLocked
                case .displayAsleep: .displayAsleep
            }
        if let reason { throw ApplicationFailure(subject: subject, reason: reason) }
    }
}
