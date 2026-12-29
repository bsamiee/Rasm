internal import AccessibilityControl
internal import AppKit
public import Applications
public import CasePaths
internal import CasePathsCore
internal import Concurrency
public import Encoding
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SessionRegistry {
    public nonisolated func launch(
        _ installation: Installation, instance selected: ProcessInstance? = nil, within deadline: Duration? = nil, opening documents: [URL] = [], with parameters: [String: AppleEventValue] = [:],
        arguments: [String] = [], environment: [String: String] = [:], newInstance: Bool = false, activate: Bool? = nil
    ) -> some AsyncSequence<LaunchEvent, Never> & Sendable {
        let (events, output) = AsyncStream<LaunchEvent>.makeStream()
        let limit = deadline ?? foregroundGrant.limit
        let clock = ContinuousClock()
        let expiry = clock.now.advanced(by: limit)
        let expired = AutomationError.pastReplyDeadline(limit)
        let lane = Mutex((output: Optional(output), state: InstanceState?.none))
        let emit = { @Sendable (event: LaunchEvent) in
            lane.withLock { active in
                switch event {
                case .state(let state) where active.state == state: return
                case .state(let state): active.state = state
                default: ()
                }
                _ = active.output?.yield(event)
            }
        }
        let finish = { @Sendable (failure: AutomationError?) in
            let active = lane.withLock { $0.output.take() }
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
                let running: [RunningApplication] =
                    switch selected {
                    case nil: try await AutomationError.catching { try await installation.runningInstances }
                    case .some: []
                    }
                let destination: RunningApplication? =
                    switch (selected, newInstance, running.count) {
                    case (let process?, false, _) where arguments.isEmpty && environment.isEmpty: try self.instance(process, matching: { $0 == installation.identifier })
                    case (.some, _, _): throw .alreadyRunning
                    case (nil, false, 2...): throw .unmatched(SearchError(subject: "running process", reason: .ambiguous, candidates: running.map(\.process.rawValue).sorted()))
                    case (nil, false, 1) where !parameters.isEmpty && arguments.isEmpty && environment.isEmpty: running.first
                    case (nil, _, _): nil
                    }
                switch destination {
                case let app? where !installation.runs(app.application): throw .absent
                default: ()
                }
                let request = try AutomationError.catching { destination != nil || !parameters.isEmpty ? try RunningApplication.OpenRequest(documents, with: parameters) : nil }
                let workspaceDocuments = request == nil ? documents : []
                let start = { () async throws(AutomationError) in
                    _ = try remaining()
                    let instance =
                        switch destination {
                        case let target?: target
                        case nil:
                            try await AutomationError.catching {
                                try await installation.open(documents: workspaceDocuments, existing: running, by: expiry) { configuration in
                                    configuration.activates = activate == true
                                    configuration.promptsUserIfNeeded = false
                                    configuration.addsToRecentItems = false
                                    configuration.createsNewApplicationInstance = newInstance
                                    configuration.arguments = arguments
                                    configuration.environment = environment
                                }
                            }
                        }
                    let created = destination == nil && !running.contains(instance)
                    let installed: Result<Bool, ApplicationError>? =
                        switch created {
                        case true: nil
                        case false: await Result(catching: instance.process.runsInstalledCode)
                        }
                    emit(.launched(instance: instance.process, identifier: installation.identifier, created: created, replacedOnDisk: installed?[case: \.success] == false))
                    _ = installed?[case: \.failure].map { failure in emit(.failed(failure: .event(failure))) }
                    try await self.withSession(for: instance.process, matching: { $0 == installation.identifier }) { session async throws(AutomationError) in
                        await session.addOpenCommandDocuments(workspaceDocuments)
                        try await session.launchState(within: remaining(), emitting: emit)
                        _ = try remaining()
                        switch activate {
                        case true?:
                            let activated = await Result { () async throws(AutomationError) in try await session.activate(clock: clock) }
                            emit(.activated(activation: EncodedResult(activated)))
                        default: ()
                        }
                        switch request {
                        case let request?: await session.deliver(request, by: expiry, emitting: emit)
                        case nil: ()
                        }
                        emit(.state(state: await session.update(reconciling: created || activate != true)))
                    }
                }
                let (started, released): (Result<Void, AutomationError>, AutomationError?) =
                    switch activate {
                    case true?: (await Result(catching: start), nil)
                    case false?, nil:
                        try await self.foregroundGrant.holding(
                            excluding: { application in
                                switch destination {
                                case let app?: app.application.isEqual(application) && app.isAlive
                                case nil: installation.runs(application) && (!newInstance || !running.contains { $0.application.isEqual(application) && $0.isAlive })
                                }
                            }, start)
                    }
                try started.mapError { activate == true ? $0 : $0.adding([released]) }.get()
                _ = released.map { failure in emit(.failed(failure: failure)) }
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
    fileprivate func deliver(_ request: RunningApplication.OpenRequest, by deadline: ContinuousClock.Instant, emitting emit: @escaping @Sendable (LaunchEvent) -> Void) async {
        do throws(AutomationError) {
            try requireOpen()
            switch isPrompting {
            case true: throw .refused
            case false: ()
            }
            let changes = states()
            await Task.race { [instance, policy] in
                do throws(ApplicationError) {
                    let reply = try await request.send(to: instance, by: deadline, dictionaries: policy.dictionaries) { documents in await self.addOpenCommandDocuments(documents) }
                    emit(.opened(reply: reply))
                } catch { emit(.failed(failure: AutomationError(error))) }
            } against: {
                await changes.first { $0.exited != nil || $0.running?.prompting == true }.map { state in
                    emit(.state(state: state))
                    return .success(())
                }
            }
        } catch { emit(.failed(failure: error)) }
    }

    fileprivate func launchState(within remaining: Duration, emitting emit: @escaping @Sendable (LaunchEvent) -> Void) async {
        let initial = state
        emit(.state(state: initial))
        let ready = { @Sendable (state: InstanceState) -> Bool in
            switch state {
            case .running(let activity): activity.prompting || activity.status == .responding || activity.windows.contains(where: \.presented)
            case .failed: true
            case .exited(let termination): !termination.reportPending
            }
        }
        switch ready(initial) {
        case true: return
        case false:
            let updates = states()
            let limit = min(remaining, policy.messagingTimeout)
            _ = await Task.withDeadline(in: limit, clock: ContinuousClock()) { [applicationRoot] in
                await Task.race {
                    _ = await updates.first { state in
                        emit(.state(state: state))
                        return ready(state)
                    }
                } against: { () async -> Result<Void, Never>? in
                    let asked = ContinuousClock.now
                    do throws(AccessibilityError) {
                        _ = try await applicationRoot.attribute(.role)(timeout: limit)
                        await self.recordAccessibilityReply(true, asked: asked)
                        return .success(())
                    } catch { return nil }
                }
            }
        }
    }
}
