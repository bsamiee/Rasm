package import AppKit
import AppleEvents
@unsafe @preconcurrency import ApplicationServices
import AsyncAlgorithms
import CAutomation
import CasePathsCore
import Concurrency
package import Diagnostics
package import Encoding
import Files
package import OrderedCollections
package import Processes
import Synchronization
import System

// --- [SERVICES] ------------------------------------------------------------------------

package actor SessionRegistry {
    package struct Update: Sendable {
        let instance: Instance
        let message: ApplicationSession.Message?
        let language: Locale.Language
    }

    package struct TrackedState: Equatable, Sendable {
        package var state: InstanceState
        package let language: Locale.Language?
    }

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

    private enum Change: Sendable {
        case listed(Result<OrderedDictionary<Instance, InstanceState>, ApplicationFailure>)
        case watched(instance: Instance, state: TrackedState)
        case released(Instance)
    }

    private var held: [ProcessInstance: ApplicationSession] = [:]
    private var reporting: Task<Void, Never>?
    private let followers: Mutex<[UUID: AsyncStream<ApplicationSession>.Continuation]> = Mutex([:])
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

    package func instance(_ process: ProcessInstance, matching: @Sendable () -> NSPredicate) async throws(ApplicationFailure) -> Instance {
        let listed = { @Sendable () throws(ApplicationFailure) -> Instance? in
            try NSWorkspace.shared.instances { application in application.processIdentifier == process.pid }
                .first { listed in listed.process == process }
        }
        var found: Instance? = held[process]?.instance
        if found == nil { found = try listed() }
        if found == nil, !process.hasExited {
            let (listings, listing) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let observation: NSKeyValueObservation = NSWorkspace.shared.observe(\.runningApplications, options: [.initial]) { _, _ in listing.yield() }
            defer { observation.invalidate() }
            let waited: Instance?? = try await Task.withTimeout(NSAppleEventDescriptor.replyDeadline, clock: ContinuousClock()) { () async throws(ApplicationFailure) -> Instance? in
                for await _ in merge(listings, process.exits().map { (_: Result<ProcessExit, Errno>) -> Void in () }) {
                    if let running = try listed() { return running }
                    if process.hasExited { return nil }
                }
                return nil
            }
            found = waited.flatMap(\.self)
        }
        let missing: ApplicationFailure.Reason =
            switch (process.hasExited, Task.isCancelled) {
                case (true, _): .absent
                case (false, true): .cancelled
                case (false, false): .pastReplyDeadline(NSAppleEventDescriptor.replyDeadline)
            }
        guard let found else { throw ApplicationFailure(subject: "process \(process.pid)", reason: missing) }
        let application: NSRunningApplication = found.application
        guard matching().evaluate(bundleIdentifier: application.bundleIdentifier, displayName: application.localizedName, bundle: application.bundleURL) else {
            throw ApplicationFailure(subject: application.name, reason: .outsideClaim)
        }
        return found
    }

    package func session(for instance: Instance) async -> ApplicationSession {
        if let existing = held[instance.process] { return existing }
        let started = ApplicationSession(instance)
        held[instance.process] = started
        if reporting == nil { reporting = Task { await self.report() } }
        let windowed: Set<WindowNotification> = Set(WindowNotification.allCases).subtracting([.secureInputEnabled, .secureInputDisabled])
        await started.start(windows: notices(of: windowed, from: instance.process.pid)) { await self.remove(instance.process, started) }
        followers.withLock { following in
            for follower in following.values { follower.yield(started) }
        }
        return started
    }

    package func resolve(_ process: ProcessInstance, matching: @Sendable () -> NSPredicate) async throws(ApplicationFailure) -> ApplicationSession {
        await session(for: try await instance(process, matching: matching))
    }

    package func diagnostics(
        application: (url: URL, instance: ProcessInstance?)?,
        folders: [LogFolder],
        since: Double?,
        limit: Int,
        find: String?,
        matching: @escaping @Sendable () -> NSPredicate,
    ) async throws(ApplicationFailure) -> DiagnosticsReport {
        let predicate = matching()
        let running: Instance? = if let process = application?.instance { try await instance(process, matching: matching) } else { nil }
        let bundle: Bundle? =
            try running == nil
            ? application.map { application throws(ApplicationFailure) in Bundle(url: try Installation(at: application.url, matching: predicate).url) } ?? Bundle.main : nil
        let (owns, source): ((DiagnosticReport) -> Bool, LogEntry.Source?) =
            switch (running?.process, bundle) {
                case (.some(let process), _): ({ report in report.isWritten(by: process) }, .process(process.pid))
                case (.none, .some(let bundle)): ({ report in report.isWritten(by: bundle) }, bundle.executableURL.map(LogEntry.Source.executable))
                case (.none, .none): ({ _ in false }, nil)
            }
        let earliest = [since.map { since in Date.now.addingTimeInterval(-since) }, running?.application.launchDate].compactMap(\.self).max()
        let reports = DiagnosticReport.reports(since: earliest ?? .distantPast, limit: limit, where: owns)
        let (samples, unsampled): ([URL], [ProcessFailure]) =
            switch Result(catching: { () throws(ProcessFailure) -> [URL] in try running?.process.samples(since: earliest ?? .distantPast) ?? [] }) {
                case .success(let found): (Array(found.prefix(limit)), [])
                case .failure(let failure): ([], [failure])
            }
        let logs = LogLine.newest(in: folders, since: earliest, limit: limit) { line in find.map { text in line.text.localizedCaseInsensitiveContains(text) } ?? true }
        let unified = await Result { () async throws(any Error) -> [LogEntry] in
            guard let source else { throw ApplicationFailure(subject: (application?.url ?? Bundle.main.bundleURL).path(percentEncoded: false), reason: .absent) }
            return try await LogEntry.history(of: source, since: earliest, limit: limit, containing: find)
        }
        let unreadable: [[any ModuleError]] = [reports.failures, logs.failures, unsampled]
        return DiagnosticsReport(reports: reports.reports, samples: samples, logs: logs.lines, unified: EncodedResult(unified), unreadable: unreadable.flatMap(\.self))
    }

    package func finish() async {
        reporting?.cancel()
        let active: [ApplicationSession] = Array(held.values)
        await withDiscardingTaskGroup { group in
            for session in active { group.addTask { await session.finish() } }
        }
    }

    package func release(_ process: ProcessInstance) async {
        guard let released = held.removeValue(forKey: process) else { return }
        await released.finish()
    }

    private func remove(_ process: ProcessInstance, _ session: ApplicationSession) { if held[process] === session { held[process] = nil } }

    private func report() async {
        let began: Date = .now
        await withDiscardingTaskGroup { group in
            for directory in DiagnosticReport.directories {
                group.addTask {
                    for await found in DiagnosticReport.written(since: began, in: directory) { await self.deliver(found) }
                }
            }
        }
    }

    private func deliver(_ found: Result<DiagnosticReport, ProcessFailure>) async {
        let reached: [ApplicationSession] = held.filter { process, _ in
            found[case: \.success].map { report in report.kind != .crash && report.isWritten(by: process) } ?? true
        }
        .map(\.value)
        for session in reached { await session.report(found) }
    }

    private func sessions() -> AsyncStream<ApplicationSession> {
        let (stream, continuation) = AsyncStream<ApplicationSession>.makeStream()
        let id = UUID()
        continuation.onTermination = { _ in self.followers.withLock { following in following[id] = nil } }
        followers.withLock { following in following[id] = continuation }
        for session in held.values { continuation.yield(session) }
        return stream
    }

    package nonisolated func updates(for matching: @escaping @Sendable (NSRunningApplication) -> Bool) -> some AsyncSequence<Update, Never> & Sendable {
        let (output, delivery) = AsyncStream<Update>.makeStream()
        let following = Task {
            let requested = await self.sessions().filter { session in matching(session.instance.application) }
            await withDiscardingTaskGroup { group in
                var followed: [ProcessInstance: ApplicationSession] = [:]
                for await session in requested where followed.updateValue(session, forKey: session.instance.process) !== session {
                    group.addTask {
                        for await message in await session.messages() { delivery.yield(Update(instance: session.instance, message: message, language: await session.language)) }
                        delivery.yield(Update(instance: session.instance, message: nil, language: await session.language))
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
        let (output, delivery) = AsyncStream<Result<OrderedDictionary<Instance, TrackedState>, ApplicationFailure>>.makeStream()
        let (recounts, recount) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (relists, relist) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observations: [NSKeyValueObservation] = [
            NSWorkspace.shared.observe(\.runningApplications, options: [.initial]) { _, _ in recount.yield() },
            NSWorkspace.shared.observe(\.frontmostApplication) { _, _ in relist.yield() },
        ]
        let windowed = notices(of: Set(WindowNotification.allCases).subtracting([.reordered, .appUnresponsive, .appResponsive, .secureInputEnabled, .secureInputDisabled]))
        let relisting = Task {
            for await notice in windowed where notice.is(\.success) { relist.yield() }
        }
        let hosts: [Result<AXNotificationObserver, ApplicationFailure>] = Set(InstanceState.Activity.statusBars(in: InstanceState.Window.all(.optionAll)).map(\.owner)).map { host in
            let subject = "status item notifications of \(NSRunningApplication(processIdentifier: host)?.localizedName ?? "menu bar")"
            let observer = AXNotificationObserver(pid: host) { _, _, _ in recount.yield() }
            guard observer.status == .success else { return .failure(ApplicationFailure(observer.status, subject: subject, process: host)) }
            let application: AXUIElement = AXUIElementCreateApplication(host)
            let refused: AXError? = [NSAccessibility.Notification.layoutChanged, .uiElementDestroyed]
                .map { notification in observer.addNotification(notification, for: application) }
                .first { registered in registered != .success }
            guard let refused else {
                observer.startOnMainRunLoop()
                return .success(observer)
            }
            observer.invalidate()
            return .failure(ApplicationFailure(refused, subject: subject, process: host))
        }
        let activeObservers: [AXNotificationObserver] = hosts.compactMap { $0[case: \.success] }
        let refused: [ApplicationFailure] = hosts.compactMap { $0[case: \.failure] } + [staleTableRemoval].compactMap(\.self)
        let refusals = refused.map(Result<Bool, ApplicationFailure>.failure).async
        let recounted = chain(refusals, recounts.map { () -> Result<Bool, ApplicationFailure> in .success(true) })
        let triggers = merge(recounted, relists.map { () -> Result<Bool, ApplicationFailure> in .success(false) })
        let counted: (counts: Result<[pid_t: Int], ApplicationFailure>, change: Change) = (.success([:]), .listed(.success([:])))
        let listed = triggers.reductions(into: counted) { held, trigger in
            guard case .success(let recount) = trigger else {
                held.change = .listed(trigger.map { _ in [:] })
                return
            }
            let windows: [InstanceState.Window] = InstanceState.Window.all(.optionAll, options: [.spaces])
            if recount { held.counts = Result { () throws(ApplicationFailure) in try InstanceState.Activity.statusItems(hostedIn: windows) } }
            let counts: Result<[pid_t: Int], ApplicationFailure> = held.counts
            let running: Result<[Instance], ApplicationFailure> = Result { () throws(ApplicationFailure) in
                try NSWorkspace.shared.instances { application in application.activationPolicy != .prohibited && matching(application) }
            }
            held.change = .listed(
                running.map { instances in
                    OrderedDictionary(
                        uniqueKeysWithValues: instances.map { instance in
                            let activity = InstanceState.Activity(
                                status: instance.application.isFinishedLaunching ? .responding : .launching,
                                active: instance.application.isActive,
                                windows: windows.filter { row in row.owner == instance.process.pid },
                                usage: nil,
                                statusItems: counts.map { counts in counts[instance.process.pid, default: 0] },
                            )
                            return (instance, .running(activity))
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
            held.watched.removeAll { _, watched in watched.state.is(\.exited) }
            switch change {
                case .listed(let listing): held.listed = listing
                case .watched(let instance, let state): held.watched[instance] = state
                case .released(let instance): held.watched[instance] = nil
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
                recount.finish()
                relist.finish()
                for observation in observations { observation.invalidate() }
                for observer in activeObservers { observer.invalidate() }
                delivery.finish()
            }
            for await snapshot in projected { delivery.yield(snapshot) }
        }
        delivery.onTermination = { _ in runner.cancel() }
        return output
    }

    package nonisolated func events(from updates: some AsyncSequence<Update, Never> & Sendable) -> some AsyncSequence<Result<InstanceEvent, ApplicationFailure>, Never> & Sendable {
        updates.compactMap { update in
            switch update.message {
                case .event(let event): .success(event)
                case .failure(let failure): .failure(failure)
                case .state, .observation, nil: nil
            }
        }
    }

    package nonisolated func observations(from updates: some AsyncSequence<Update, Never> & Sendable) -> some AsyncSequence<ApplicationSession.ObservedSnapshot, Never> & Sendable {
        updates.compactMap { update in update.message?[case: \.observation] }
    }
}
