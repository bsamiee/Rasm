internal import AccessibilityControl
internal import AppKit
public import Applications
internal import AsyncAlgorithms
public import CasePaths
internal import CasePathsCore
internal import Concurrency
internal import Encoding
public import Foundation
public import Processes
internal import Search
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @TaggedEncodable public enum LaunchEvent: Sendable {
    case launched(instance: ProcessInstance, identifier: String, created: Bool, replacedOnDisk: Bool)
    case state(state: InstanceState)
    case activated(activation: EncodedResult<ApplicationSession.ActivationState>)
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
        _ installation: Installation, instance selected: ProcessInstance? = nil, within deadline: Duration? = nil, opening documents: [URL] = [],
        with parameters: [String: AppleEventValue] = [:], arguments: [String] = [], environment: [String: String] = [:], newInstance: Bool = false, activate: Bool? = nil
    ) -> some AsyncSequence<LaunchEvent, Never> & Sendable {
        let (events, output) = AsyncStream<LaunchEvent>.makeStream()
        let limit = deadline ?? foregroundGrant.limit
        let clock = ContinuousClock()
        let expiry = clock.now.advanced(by: limit)
        let expired = AutomationError.pastReplyDeadline(limit)
        let lane = Mutex<AsyncStream<LaunchEvent>.Continuation?>(output)
        let emit = { @Sendable (event: LaunchEvent) in lane.withLock { active in _ = active?.yield(event) } }
        let finish = { @Sendable (failure: AutomationError?) in
            let active = lane.withLock { $0.take() }
            _ = failure.map { failure in active?.yield(.failed(failure: failure)) }
            active?.finish()
        }
        let remaining = { @Sendable () throws(AutomationError) -> Duration in
            try AutomationError.checkCancellation()
            let left = clock.now.duration(to: expiry)
            return switch left {
            case ...Duration.zero: throw expired
            default: left
            }
        }
        let timeout = Task {
            do { try await clock.sleep(until: expiry) } catch { return }
            finish(expired)
        }
        let launching = Task {
            defer { timeout.cancel() }
            do throws(AutomationError) {
                _ = try remaining()
                let running = try await AutomationError.catching { try await installation.runningInstances }
                let before = Set(running.map(\.process))
                let destination: RunningApplication? =
                    switch (selected, newInstance, before.count) {
                    case (let process?, false, _) where arguments.isEmpty && environment.isEmpty:
                        try self.instance(process, matching: { $0 == installation.identifier })
                    case (.some, _, _): throw .alreadyRunning
                    case (nil, false, 2...): throw .unmatched(SearchError(subject: "running process", reason: .ambiguous, candidates: before.map(\.rawValue).sorted()))
                    case (nil, _, _): nil
                    }
                switch destination {
                case let app? where !installation.runs(app.application): throw .absent
                default: ()
                }
                let start = { () async throws(AutomationError) in
                    let left = try remaining()
                    let instance =
                        switch destination {
                        case let target?: target
                        case nil:
                            try await AutomationError.catching {
                                try await installation.open(documents: parameters.isEmpty ? documents : [], within: left) { configuration in
                                    configuration.activates = activate == true
                                    configuration.promptsUserIfNeeded = false
                                    configuration.addsToRecentItems = false
                                    configuration.createsNewApplicationInstance = newInstance
                                    configuration.arguments = arguments
                                    configuration.environment = environment
                                }
                            }
                        }
                    let created = destination == nil && !before.contains(instance.process)
                    let installed: Result<Bool, ApplicationError>? =
                        switch created {
                        case true: nil
                        case false: await Result(catching: instance.process.runsInstalledCode)
                        }
                    emit(.launched(instance: instance.process, identifier: installation.identifier, created: created, replacedOnDisk: installed?[case: \.success] == false))
                    installed?[case: \.failure].map { failure in emit(.failed(failure: .event(failure))) }
                    try await self.withSession(for: instance.process, matching: { $0 == installation.identifier }, retaining: true) { session in
                        let opening = destination != nil || !parameters.isEmpty
                        let initial = try await session.launchState(within: remaining(), emitting: emit)
                        switch (opening, initial.running?.prompting) {
                        case (true, false):
                            let opened = await Task.race { () async -> [LaunchEvent] in
                                do throws(AutomationError) {
                                    let left = try remaining()
                                    let reply = try await AutomationError.catching {
                                        try await instance.open(documents, with: parameters, within: left, dictionaries: self.dictionaries)
                                    }
                                    return [.opened(reply: reply)]
                                } catch { return [.failed(failure: error)] }
                            } against: { () async -> Result<[LaunchEvent], Never>? in
                                await session.states().first { state in state.running?.prompting != false }.map { state in .success([.state(state: state)]) }
                            }
                            opened.forEach(emit)
                        default: ()
                        }
                        _ = try remaining()
                        switch (activate, initial.running) {
                        case (true?, .some):
                            let activated = await Result { () async throws(AutomationError) in try await session.activate(clock: clock) }
                            emit(.activated(activation: EncodedResult(activated)))
                        default: ()
                        }
                        let final = await session.update(reconciling: created || activate != true)
                        switch final {
                        case initial: ()
                        default: emit(.state(state: final))
                        }
                    }
                }
                switch activate {
                case true?: try await start()
                case false?, nil:
                    let hold = try await self.foregroundGrant.holding(excluding: { application in
                        switch destination {
                        case let app?: app.isAlive && app.application.isEqual(application)
                        case nil: installation.runs(application) && (!newInstance || !running.contains { $0.application.isEqual(application) && $0.isAlive })
                        }
                    }, start)
                    try hold.value.mapError { $0.adding([hold.released]) }.get()
                    hold.released.map { failure in emit(.failed(failure: failure)) }
                }
                finish(nil)
            } catch { finish(error) }
        }
        output.onTermination = { _ in
            launching.cancel()
            timeout.cancel()
        }
        return events
    }
}

extension ApplicationSession {
    fileprivate func launchState(within remaining: Duration, emitting emit: @escaping @Sendable (LaunchEvent) -> Void) async -> InstanceState {
        let updates = states()
        let settled = await Task.withDeadline(in: min(remaining, policy.messagingTimeout), clock: ContinuousClock()) {
            await updates.removeDuplicates().first { state in
                emit(.state(state: state))
                return switch state {
                case .running(let activity): activity.prompting || activity.status == .responding || activity.windows.contains(where: \.presented)
                case .failed: true
                case .exited(let termination): !termination.reportPending
                }
            }
        }
        return settled ?? state
    }
}
