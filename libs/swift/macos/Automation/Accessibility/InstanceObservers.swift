package import AppKit
import AppleEvents
@unsafe @preconcurrency import ApplicationServices
import AsyncAlgorithms
import CasePaths
import CasePathsCore
import Concurrency
import Diagnostics
import Files
package import OrderedCollections
package import Processes
import Synchronization
import System

// --- [SERVICES] ------------------------------------------------------------------------

package actor InstanceObservers {
    package struct Followed: Sendable {
        let instance: Instance
        let message: InstanceObserver.Message?
        let language: Locale.Language
    }

    package struct Listed: Equatable, Sendable {
        package var state: InstanceState
        package let language: Locale.Language?
    }

    private enum Change: Sendable {
        case listed(Result<OrderedDictionary<Instance, InstanceState>, ApplicationFailure>)
        case watched(instance: Instance, listed: Listed)
        case released(Instance)
    }

    private var held: [ProcessInstance: InstanceObserver] = [:]
    private var reporting: Task<Void, Never>?
    private let followers: Mutex<[UUID: AsyncStream<InstanceObserver>.Continuation]> = Mutex([:])
    private let windowServer: Result<WindowServerConnection, ApplicationFailure>
    private let staleTableRemoval: ApplicationFailure?

    package init() {
        let timed: AXError = AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), Float(messagingTimeout / .seconds(1)))
        windowServer = Result { () throws(ApplicationFailure) in
            guard timed == .success else { throw ApplicationFailure(timed, subject: "Messaging timeout of the system-wide element", process: nil) }
            return try WindowServerConnection()
        }
        do {
            let tables: [URL] =
                try InstanceObserver.tables.ifPresent { () throws -> [URL] in try FileManager.default.contentsOfDirectory(at: InstanceObserver.tables, includingPropertiesForKeys: nil) } ?? []
            for table in tables where ProcessInstance(rawValue: table.lastPathComponent)?.hasExited != false { try FileManager.default.removeItem(at: table) }
            staleTableRemoval = nil
        } catch {
            staleTableRemoval = ApplicationFailure(subject: InstanceObserver.tables.path(percentEncoded: false), cause: error)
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
            try NSWorkspace.shared.instances { (application: NSRunningApplication) -> Bool in application.processIdentifier == process.pid }
                .first { (listed: Instance) -> Bool in listed.process == process }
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

    package func watch(_ instance: Instance) async -> InstanceObserver {
        if let watching = held[instance.process] { return watching }
        let started = InstanceObserver(instance)
        held[instance.process] = started
        if reporting == nil { reporting = Task { await self.report() } }
        let windowed: Set<WindowNotification> = Set(WindowNotification.allCases).subtracting([.secureInputEnabled, .secureInputDisabled])
        await started.start(windows: notices(of: windowed, from: instance.process.pid)) { await self.remove(instance.process, started) }
        followers.withLock { following in
            for follower in following.values { follower.yield(started) }
        }
        return started
    }

    package func finish() async {
        reporting?.cancel()
        let watching: [InstanceObserver] = Array(held.values)
        await withDiscardingTaskGroup { group in
            for watch in watching { group.addTask { await watch.finish() } }
        }
    }

    package func release(_ process: ProcessInstance) async {
        guard let released = held.removeValue(forKey: process) else { return }
        await released.finish()
    }

    private func remove(_ process: ProcessInstance, _ watch: InstanceObserver) { if held[process] === watch { held[process] = nil } }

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
        let reached: [InstanceObserver] = held.filter { (process: ProcessInstance, _: InstanceObserver) -> Bool in
            found[case: \.success].map { (report: DiagnosticReport) -> Bool in report.kind != .crash && report.isWritten(by: process) } ?? true
        }
        .map(\.value)
        for watch in reached { await watch.report(found) }
    }

    private func watched() -> AsyncStream<InstanceObserver> {
        let (stream, continuation) = AsyncStream<InstanceObserver>.makeStream()
        let id = UUID()
        continuation.onTermination = { _ in self.followers.withLock { following in following[id] = nil } }
        followers.withLock { following in following[id] = continuation }
        for watched in held.values { continuation.yield(watched) }
        return stream
    }

    package nonisolated func follow(_ matching: @escaping @Sendable (NSRunningApplication) -> Bool) -> some AsyncSequence<Followed, Never> & Sendable {
        let (output, delivery) = AsyncStream<Followed>.makeStream()
        let following = Task {
            let requested = await self.watched().filter { watch in matching(watch.instance.application) }
            await withDiscardingTaskGroup { group in
                var followed: [ProcessInstance: InstanceObserver] = [:]
                for await watch in requested where followed.updateValue(watch, forKey: watch.instance.process) !== watch {
                    group.addTask {
                        for await message in await watch.messages() { delivery.yield(Followed(instance: watch.instance, message: message, language: await watch.language)) }
                        delivery.yield(Followed(instance: watch.instance, message: nil, language: await watch.language))
                    }
                }
            }
        }
        delivery.onTermination = { _ in following.cancel() }
        return output.share(bufferingPolicy: .unbounded)
    }

    package nonisolated func states(
        of matching: @escaping @Sendable (NSRunningApplication) -> Bool,
        following followed: some AsyncSequence<Followed, Never> & Sendable,
    ) -> some AsyncSequence<Result<OrderedDictionary<Instance, Listed>, ApplicationFailure>, Never> & Sendable {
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
        nonisolated(unsafe) let refcon: Unmanaged<AnyObject> = unsafe Unmanaged.passRetained(recount as AnyObject)
        let hosts: [Result<AXObserver, ApplicationFailure>] = Set(InstanceState.Activity.statusBars(in: InstanceState.Window.all(.optionAll)).map(\.host)).map { host in
            var created: AXObserver?
            let subject = "Status item notifications of \(NSRunningApplication(processIdentifier: host)?.localizedName ?? "the menu bar")"
            let answer: AXError = unsafe AXObserverCreate(
                host,
                { _, _, _, refcon in unsafe (refcon.map { refcon in unsafe Unmanaged<AnyObject>.fromOpaque(refcon).takeUnretainedValue() } as? AsyncStream<Void>.Continuation)?.yield() },
                &created,
            )
            guard answer == .success, let observer = created else { return .failure(ApplicationFailure(answer, subject: subject, process: host)) }
            let application: AXUIElement = AXUIElementCreateApplication(host)
            let refused: AXError? = [kAXLayoutChangedNotification, kAXUIElementDestroyedNotification].map { notification in
                unsafe AXObserverAddNotification(observer, application, notification as CFString, refcon.toOpaque())
            }
            .first { registered in registered != .success }
            guard let refused else {
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
                return .success(observer)
            }
            return .failure(ApplicationFailure(refused, subject: subject, process: host))
        }
        recount.onTermination = { _ in
            relisting.cancel()
            for observation in observations { observation.invalidate() }
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                for observer in hosts.compactMap({ host in host[case: \.success] }) { CFRunLoopSourceInvalidate(AXObserverGetRunLoopSource(observer)) }
                unsafe refcon.release()
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        let refused: [ApplicationFailure] = hosts.compactMap { (host: Result<AXObserver, ApplicationFailure>) -> ApplicationFailure? in host[case: \.failure] } + [staleTableRemoval].compactMap(\.self)
        let refusals = refused.map(Result<Bool, ApplicationFailure>.failure).async
        let recounted = chain(refusals, recounts.map { () -> Result<Bool, ApplicationFailure> in .success(true) })
        let triggers = merge(recounted, relists.map { () -> Result<Bool, ApplicationFailure> in .success(false) })
        let counted: (counts: Result<[pid_t: Int], ApplicationFailure>, change: Change) = (.success([:]), .listed(.success([:])))
        let listed = triggers.reductions(into: counted) { (held: inout (counts: Result<[pid_t: Int], ApplicationFailure>, change: Change), trigger: Result<Bool, ApplicationFailure>) in
            guard case .success(let recount) = trigger else {
                held.change = .listed(trigger.map { _ in [:] })
                return
            }
            let windows: [pid_t: [InstanceState.Window]] = InstanceState.Window.all(.optionAll)
            if recount { held.counts = Result { () throws(ApplicationFailure) in try InstanceState.Activity.statusItems(hostedIn: windows) } }
            let counts: Result<[pid_t: Int], ApplicationFailure> = held.counts
            let running: Result<[Instance], ApplicationFailure> = Result { () throws(ApplicationFailure) in
                try NSWorkspace.shared.instances { application in application.activationPolicy != .prohibited && matching(application) }
            }
            held.change = .listed(
                running.map { (instances: [Instance]) -> OrderedDictionary<Instance, InstanceState> in
                    OrderedDictionary(
                        uniqueKeysWithValues: instances.map { (instance: Instance) -> (Instance, InstanceState) in
                            let activity = InstanceState.Activity(
                                status: instance.application.isFinishedLaunching ? .responding : .launching,
                                pendingEventAge: nil,
                                active: instance.application.isActive,
                                windows: windows[instance.process.pid, default: []],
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
        let driven = followed.compactMap { (followed: Followed) -> Change? in
            guard let message = followed.message else { return .released(followed.instance) }
            return message[case: \.state].map { state in .watched(instance: followed.instance, listed: Listed(state: state, language: followed.language)) }
        }
        let seed: (listed: Result<OrderedDictionary<Instance, InstanceState>, ApplicationFailure>, watched: OrderedDictionary<Instance, Listed>) = (.success([:]), [:])
        let held = merge(listed, driven).reductions(into: seed) {
            (held: inout (listed: Result<OrderedDictionary<Instance, InstanceState>, ApplicationFailure>, watched: OrderedDictionary<Instance, Listed>), change: Change) in
            held.watched.removeAll { _, watched in watched.state.is(\.exited) }
            switch change {
                case .listed(let listing): held.listed = listing
                case .watched(let instance, let listed): held.watched[instance] = listed
                case .released(let instance): held.watched[instance] = nil
            }
        }
        return held.map { held in
            held.listed.map { listing in
                listing.mapValues { state in Listed(state: state, language: nil) }
                    .merging(held.watched) { listed, watched in
                        guard var activity = watched.state[case: \.running] else { return watched }
                        activity.statusItems = listed.state[case: \.running]?.statusItems
                        return Listed(state: .running(activity), language: watched.language)
                    }
            }
        }
        .removeDuplicates()
    }

    package nonisolated func events(from followed: some AsyncSequence<Followed, Never> & Sendable) -> some AsyncSequence<Result<InstanceEvent, ApplicationFailure>, Never> & Sendable {
        followed.compactMap { (followed: Followed) -> Result<InstanceEvent, ApplicationFailure>? in
            switch followed.message {
                case .event(let event): .success(event)
                case .failure(let failure): .failure(failure)
                case .state, .observation, nil: nil
            }
        }
    }

    package nonisolated func observations(from followed: some AsyncSequence<Followed, Never> & Sendable) -> some AsyncSequence<InstanceObserver.Report, Never> & Sendable {
        followed.compactMap { (followed: Followed) -> InstanceObserver.Report? in followed.message?[case: \.observation] }
    }
}
