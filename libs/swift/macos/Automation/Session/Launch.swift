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
internal import Security
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @TaggedEncodable public enum LaunchEvent: Sendable {
    case launched(instance: ProcessInstance, identifier: String, created: Bool, replacedOnDisk: Bool)
    case state(state: InstanceState)
    case activated(activation: EncodedResult<ApplicationSession.ActivationState>)
    case opened(reply: AppleEventValue)
    case failed(failure: AutomationError)

    static func publication<C: Clock<Duration>>(
        _ output: AsyncStream<Self>.Continuation, within limit: Duration, clock: C
    ) -> (expiry: C.Instant, emit: @Sendable (Self) -> Void, finish: @Sendable (AutomationError?) -> Void) {
        let expiry = clock.now.advanced(by: limit)
        let publishing = Mutex((queue: SerialQueue<Self?>(), state: InstanceState?.none, finished: false))
        let publish = { @Sendable (next: Result<Self, AutomationError>?) in
            publishing.withLock { held in
                switch next {
                case _ where held.finished: return
                case _ where clock.now >= expiry: held.queue.append(.failed(failure: .pastReplyDeadline(limit)))
                case .success(let event)?:
                    switch event {
                    case .state(let state) where held.state == state: return
                    case .state(let state): held.state = state
                    default: break
                    }
                    held.queue.append(event)
                    return
                case .failure(let failure)?: held.queue.append(.failed(failure: failure))
                case nil: break
                }
                held.finished = true
                held.queue.append(nil)
            }
            sequence(state: false) { owns in publishing.withLock { $0.queue.next(&owns) } }.forEach { event in
                switch event {
                case let event?: output.yield(event)
                case nil: output.finish()
                }
            }
        }
        return (expiry, { publish(.success($0)) }, { publish($0.map(Result.failure)) })
    }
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
        let (expiry, emit, finish) = LaunchEvent.publication(output, within: limit, clock: clock)
        let requireTime = { @Sendable () throws(AutomationError) in
            try AutomationError.checkCancellation()
            try AutomationError.require(clock.now < expiry, .pastReplyDeadline(limit))
        }
        do throws(AutomationError) { try requireTime() } catch {
            output.yield(.failed(failure: error))
            output.finish()
            return events
        }
        let activates = activate == true
        let launch = { @Sendable () async in
            func matchesInstallation(_ identifier: String?) -> Bool { identifier == installation.identifier }
            do throws(AutomationError) {
                try requireTime()
                let running = selected == nil ? try await AutomationError.catching { try await installation.runningInstances } : []
                try requireTime()
                let destination: RunningApplication? =
                    switch (selected, newInstance, running.count) {
                    case (let process?, false, _) where arguments.isEmpty && environment.isEmpty: try self.instance(process, matching: matchesInstallation)
                    case (.some, _, _): throw .alreadyRunning
                    case (nil, false, 2...): throw .unmatched(SearchError(subject: "running process", reason: .ambiguous, candidates: running.map(\.process.rawValue).sorted()))
                    case (nil, false, 1) where !parameters.isEmpty && arguments.isEmpty && environment.isEmpty: running.first
                    case (nil, _, _): nil
                    }
                try AutomationError.require(destination.map { installation.runs($0.application) } ?? true, .absent)
                let request = try AutomationError.catching { destination != nil || !parameters.isEmpty ? try RunningApplication.OpenRequest(documents, with: parameters) : nil }
                let workspaceDocuments = request == nil ? documents : []
                let start = { () async throws(AutomationError) in
                    try requireTime()
                    let instance =
                        switch destination {
                        case let target?: target
                        case nil:
                            try await AutomationError.catching {
                                try await installation.open(documents: workspaceDocuments, existing: running, by: expiry) { configuration in
                                    configuration.activates = activates
                                    configuration.promptsUserIfNeeded = false
                                    configuration.addsToRecentItems = false
                                    configuration.createsNewApplicationInstance = newInstance
                                    configuration.arguments = arguments
                                    configuration.environment = environment
                                }
                            }
                        }
                    try requireTime()
                    let created = destination == nil && !running.contains(instance)
                    let installed: Result<Bool, ApplicationError>? = created ? nil : await Result(catching: instance.process.runsInstalledCode)
                    try requireTime()
                    emit(.launched(instance: instance.process, identifier: installation.identifier, created: created, replacedOnDisk: installed?.success == false))
                    switch installed?.failure {
                    case .security(let status, _)? where status.code == errSecCSUnsigned: break
                    case let failure?: emit(.failed(failure: .event(failure)))
                    case nil: break
                    }
                    try await self.withSession(for: instance.process, matching: matchesInstallation, requiring: requireTime) { session async throws(AutomationError) in
                        await session.addOpenCommandDocuments(workspaceDocuments)
                        switch try await session.launchState(until: expiry, clock: clock, requiring: requireTime, emitting: emit) {
                        case .running:
                            try requireTime()
                            let activation = activates ? await Result { () async throws(AutomationError) in try await session.activate(clock: clock, until: expiry) } : nil
                            switch activation {
                            case let activation?: emit(.activated(activation: EncodedResult(activation)))
                            case nil: break
                            }
                            try requireTime()
                            switch request {
                            case let request?: emit(await session.deliver(request, by: expiry))
                            case nil: ()
                            }
                            try requireTime()
                            emit(.state(state: await session.update(reconciling: created || !activates)))
                        case .exited, .failed: break
                        }
                    }
                }
                let hold: (value: Result<Void, AutomationError>, released: AutomationError?) =
                    try await activates
                    ? (Result(catching: start), nil)
                    : self.foregroundGrant.holding(
                        excluding: { application in
                            switch destination {
                            case let app?: app.matches(application)
                            case nil: installation.runs(application) && (!newInstance || !running.contains { $0.matches(application) })
                            }
                        }, requiring: requireTime, start)
                try hold.value.joined(with: hold.released)
                finish(nil)
            } catch { finish(error) }
        }
        let launching = Task {
            await Task.race(launch) {
                do { try await clock.sleep(until: expiry) } catch { return nil }
                finish(nil)
                return .success(())
            }
        }
        output.onTermination = { _ in launching.cancel() }
        return events
    }
}

extension ApplicationSession {
    static func launchState<C: Clock<Duration>>(
        initial: InstanceState, updates: some AsyncSequence<InstanceState, Never> & Sendable, until end: C.Instant, clock: C, emitting emit: @escaping @Sendable (LaunchEvent) -> Void,
        readingRole: @escaping @Sendable () async -> Bool
    ) async {
        emit(.state(state: initial))
        _ =
            initial.isReady || Task.isCancelled
            ? nil
            : await Task.withDeadline(at: end, clock: clock) {
                await Task.race {
                    _ = await updates.prefix { _ in !Task.isCancelled }.first { state in
                        emit(.state(state: state))
                        return state.isReady
                    }
                } against: {
                    let answered = Task.isCancelled ? false : await readingRole()
                    return answered ? .success(()) : nil
                }
            }
    }

    fileprivate func launchState(
        until expiry: ContinuousClock.Instant, clock: ContinuousClock, requiring requireTime: @Sendable () throws(AutomationError) -> Void, emitting emit: @escaping @Sendable (LaunchEvent) -> Void
    ) async throws(AutomationError) -> InstanceState {
        try requireTime()
        let end = min(expiry, clock.now.advanced(by: policy.timing.messaging))
        await Self.launchState(initial: state, updates: states(), until: end, clock: clock, emitting: emit) { [self] in
            let asked = accessibility.currentInstant()
            let role =
                asked < end
                ? await Result { () async throws(AccessibilityError) in
                    try await applicationRoot.access(timeout: asked.duration(to: end), startingAt: asked) { raw throws(AccessibilityError) in try raw.role }
                } : nil
            return role?.success.flatMap(\.self) == nil ? false : await recordAccessibilityReply(true, asked: asked, until: end)
        }
        switch state {
        case .exited(let termination) where termination.reportPending:
            try requireTime()
            let remaining = states()
            _ = await Task.withDeadline(at: expiry, clock: clock) { await remaining.first { $0.exited?.reportPending == false } }
        default: break
        }
        emit(.state(state: state))
        return state
    }

    fileprivate func deliver(_ request: RunningApplication.OpenRequest, by deadline: ContinuousClock.Instant) async -> LaunchEvent {
        do throws(AutomationError) {
            try requireOpen()
            try AutomationError.require(!isPrompting, .refused)
            let changes = states()
            return await Task.race { [instance, policy] in
                do throws(ApplicationError) {
                    let reply = try await request.send(to: instance, by: deadline, dictionaries: policy.dictionaries) { documents in await self.addOpenCommandDocuments(documents) }
                    return .opened(reply: reply)
                } catch { return .failed(failure: AutomationError(error)) }
            } against: {
                await changes.first { $0.exited != nil || $0.running?.prompting == true }.map { state in .success(.state(state: state)) }
            }
        } catch { return .failed(failure: error) }
    }
}

extension InstanceState {
    fileprivate var isReady: Bool {
        switch self {
        case .running(let activity): activity.prompting || activity.status == .responding || activity.windows.contains(where: \.presented)
        case .failed: true
        case .exited(let termination): !termination.reportPending
        }
    }
}
