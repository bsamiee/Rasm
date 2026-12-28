internal import AccessibilityControl
internal import AppKit
public import Applications
internal import AsyncAlgorithms
public import CasePaths
internal import CasePathsCore
internal import Concurrency
internal import CoreServices.AE
internal import Encoding
public import Foundation
public import Processes
internal import Search
internal import Synchronization
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @TaggedEncodable public enum LaunchEvent: Sendable {
    case launched(instance: ProcessInstance, identifier: String, created: Bool, replacedOnDisk: Bool)
    case state(state: InstanceState)
    case opened(reply: AppleEventValue)
    case failed(failure: AutomationError)
}

struct LaunchReveal: Sendable {
    let ends: ContinuousClock.Instant

    func next(hidden: Bool, active: Bool, at now: ContinuousClock.Instant) -> (unhides: Bool, watching: Self?) {
        let watches = now < ends
        return (watches && hidden, watches && !hidden && !active ? self : nil)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SessionRegistry {
    public nonisolated func launch(
        _ installation: Installation, within deadline: Duration? = nil, opening documents: [URL] = [], with parameters: [String: AppleEventValue] = [:], arguments: [String] = [],
        environment: [String: String] = [:], newInstance: Bool = false, activate: Bool = false
    ) -> some AsyncSequence<LaunchEvent, Never> & Sendable {
        let (events, output) = AsyncStream<LaunchEvent>.makeStream()
        let files: AppleEventValue = .list(documents.map { document in document.isFileURL ? .file(document) : .text(document.absoluteString) })
        let opening: [String: AppleEventValue]? = parameters.isEmpty ? nil : parameters.merging(["direct": files]) { _, direct in direct }
        let clock = ContinuousClock()
        let expiry = deadline.map { duration in (end: clock.now.advanced(by: duration), failure: AutomationError.pastReplyDeadline(duration)) }
        let lane = Mutex<AsyncStream<LaunchEvent>.Continuation?>(output)
        let emit = { @Sendable (event: LaunchEvent) in lane.withLock { active in _ = active?.yield(event) } }
        let finish = { @Sendable (replies: [LaunchEvent]) in
            let active = lane.withLock { $0.take() }
            replies.forEach { reply in _ = active?.yield(reply) }
            active?.finish()
        }
        @Sendable func remaining() throws(AutomationError) -> Duration? {
            let now = clock.now
            return switch expiry {
            case let expiry? where expiry.end <= now: throw expiry.failure
            default: expiry.map { now.duration(to: $0.end) }
            }
        }
        let timeout = expiry.map { expiry in
            Task {
                do { try await clock.sleep(until: expiry.end) } catch { return }
                finish([.failed(failure: expiry.failure)])
            }
        }
        let launching = Task {
            defer { timeout?.cancel() }
            let launched = await Result { () async throws(AutomationError) -> ApplicationSession? in
                _ = try remaining()
                try await self.activeConnection()
                let running = try await AutomationError.catching { try await installation.runningInstances }
                let before = Set(running.map(\.process))
                switch (newInstance, before.count) {
                case (false, 2...): throw .unmatched(SearchError(subject: "running process", reason: .ambiguous, candidates: before.map(\.rawValue).sorted()))
                default: ()
                }
                let hides = !activate && (newInstance || before.isEmpty)
                let open = { () async throws(ApplicationError) in
                    try await installation.open(documents: opening.map { _ in [] } ?? documents) { configuration in
                        configuration.activates = activate
                        configuration.promptsUserIfNeeded = false
                        configuration.addsToRecentItems = false
                        configuration.hides = hides
                        configuration.createsNewApplicationInstance = newInstance
                        configuration.arguments = arguments
                        configuration.environment = environment
                    }
                }
                let start = { () async throws(AutomationError) -> ApplicationSession? in
                    try await self.activeConnection()
                    _ = try remaining()
                    let instance = try await AutomationError.catching {
                        switch hides {
                        case true: try await withTaskCancellationShield(operation: open)
                        case false: try await open()
                        }
                    }
                    let created = !before.contains(instance.process)
                    let reveal = hides && created
                    let attached = await Result { () async throws(AutomationError) -> ApplicationSession in
                        try AutomationError.checkCancellation()
                        let installed: Result<Bool, ApplicationError>? =
                            switch created {
                            case true: nil
                            case false: await Result(catching: instance.process.runsInstalledCode)
                            }
                        emit(.launched(instance: instance.process, identifier: installation.identifier, created: created, replacedOnDisk: installed?[case: \.success] == false))
                        switch installed {
                        case .failure(let failure)?: emit(.failed(failure: .event(failure)))
                        case .success?, nil: ()
                        }
                        return try await self.session(for: instance)
                    }
                    let session = try attached.mapError { failure in
                        switch reveal && instance.isAlive && instance.isHidden && !instance.application.unhide() {
                        case true: failure.adding([.refused])
                        case false: failure
                        }
                    }.get()
                    await session.addOpenCommandDocuments(documents)
                    let settled = await session.states().removeDuplicates().first { state in
                        emit(.state(state: state))
                        return switch state {
                        case .running(let activity): activity.prompting || (activity.status != .launching && instance.isFinishedLaunching)
                        case .failed: true
                        case .exited(let termination): !termination.reportPending
                        }
                    }
                    do throws(AutomationError) {
                        switch (activate, reveal, settled) {
                        case (true, _, .running?): _ = try await session.activate()
                        case (false, true, _) where instance.isAlive: try await session.revealAfterLaunch()
                        default: ()
                        }
                    } catch { emit(.failed(failure: error)) }
                    try AutomationError.checkCancellation()
                    let final = await session.update(reconciling: created || !activate)
                    switch final {
                    case let updated where updated != settled: emit(.state(state: updated))
                    default: ()
                    }
                    return switch (settled, final) {
                    case (.running(let prior)?, .running(let activity)) where !prior.prompting && !activity.prompting: session
                    default: nil
                    }
                }
                let hold: (value: Result<ApplicationSession?, AutomationError>, released: AutomationError?) =
                    switch activate {
                    case true: (await Result(catching: start), nil)
                    case false:
                        try await self.foregroundGrant.holding(
                            excluding: { application in installation.runs(application) && !(newInstance && running.contains { $0.application.isEqual(application) && $0.isAlive }) }, start)
                    }
                switch (hold.value, hold.released) {
                case (.failure(let failure), let released): throw failure.adding([released])
                case (.success(let session), nil): return session
                case (.success(let session), let failure?):
                    emit(.failed(failure: failure))
                    return session
                }
            }
            let replies: [LaunchEvent] =
                switch (launched, opening) {
                case (.failure(let failure), _): [.failed(failure: failure)]
                case (.success(let session?), let arguments?):
                    await Task.race { () async -> [LaunchEvent] in
                        do throws(AutomationError) {
                            try await session.requireOpen()
                            let left = try remaining()
                            do throws(ApplicationError) {
                                let reply = try await session.instance.send(
                                    .event(class: AEEventClass(kCoreEventClass), id: AEEventID(kAEOpenDocuments)), arguments, within: left, dictionaries: self.dictionaries)
                                return [.opened(reply: reply)]
                            } catch { return error.errors.map { failure in .failed(failure: .event(failure)) } }
                        } catch { return [.failed(failure: error)] }
                    } against: { () async -> Result<[LaunchEvent], Never>? in
                        let stopped = await session.states().first { state in state.running?.prompting != false }
                        return .success(stopped.map { state in [.state(state: state)] } ?? [])
                    }
                case (.success(nil), _), (.success, nil): []
                }
            finish(replies)
        }
        output.onTermination = { _ in
            launching.cancel()
            timeout?.cancel()
        }
        return events
    }
}

extension ApplicationSession {
    fileprivate func revealAfterLaunch() async throws(AutomationError) {
        revealing = LaunchReveal(ends: .now.advanced(by: policy.launchRevealLimit))
        switch instance.isHidden {
        case true where !instance.application.unhide(): throw .refused
        case true where await Task.withDeadline(in: policy.messagingTimeout, { [instance] in await instance.wait(for: \.isHidden, equals: false) }) != true && instance.isHidden:
            try requireOpen()
            throw .readBack(.bool(true))
        default: ()
        }
    }
}
