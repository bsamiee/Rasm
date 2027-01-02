internal import AccessibilityControl
internal import AppKit
public import Applications
public import CasePaths
internal import CasePathsCore
internal import Concurrency
public import Darwin
public import Encoding
public import Foundation
internal import MemberwiseInit
public import Processes
internal import Security
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LaunchOptions: Sendable {
    public var arguments: [String] = []
    public var environment: [String: String] = [:]
    public var createsNewInstance: Bool = false
    public var activates: Bool = false
    public var hides: Bool = false
    public var hidesOthers: Bool = false
    public var isForPrinting: Bool = false
    public var promptsUserIfNeeded: Bool = false
    public var addsToRecentItems: Bool = false
    public var requiresUniversalLinks: Bool = false
    public var architecture: cpu_type_t = CPU_TYPE_ANY
    public var stateRestoration: Installation.StateRestoration = .discard

    fileprivate var configuresProcess: Bool { !arguments.isEmpty || !environment.isEmpty }

    @MainActor func apply(to configuration: NSWorkspace.OpenConfiguration) {
        (configuration.arguments, configuration.environment, configuration.architecture) = (arguments, environment, architecture)
        (configuration.createsNewApplicationInstance, configuration.activates) = (createsNewInstance, activates)
        (configuration.hides, configuration.hidesOthers, configuration.isForPrinting) = (hides, hidesOthers, isForPrinting)
        (configuration.promptsUserIfNeeded, configuration.addsToRecentItems, configuration.requiresUniversalLinks) = (promptsUserIfNeeded, addsToRecentItems, requiresUniversalLinks)
    }
}

@CasePathable @TaggedEncodable public enum LaunchEvent: Sendable {
    case launched(instance: ProcessInstance, identifier: String, created: Bool, replacedOnDisk: Bool)
    case state(state: InstanceState)
    case activated(activation: EncodedResult<ApplicationSession.ActivationState>)
    case opened(reply: AppleEventValue)
    case failed(failure: AutomationError)

    static func publication<C: Clock<Duration>>(
        _ output: AsyncStream<Self>.Continuation, within limit: Duration, clock: C
    ) -> (expiry: C.Instant, emit: @Sendable (Self?) -> Void, finish: @Sendable (AutomationError?) -> Void) {
        let expiry = clock.now.advanced(by: limit)
        let publishing = Mutex((queue: SerialQueue<Self?>(), state: InstanceState?.none, finished: false))
        let publish = { @Sendable (event: Self?, isLast: Bool) in
            publishing.withLock { held in
                let isExpired = clock.now >= expiry
                let state = event?[case: \.state]
                let isRepeated = state != nil && state == held.state
                let next = isExpired ? .failed(failure: .pastReplyDeadline(limit)) : isRepeated ? nil : event
                let ends = isExpired || isLast
                let queued: [Self?] = held.finished ? [] : [next].filter { $0 != nil } + (ends ? [nil] : [])
                queued.forEach { entry in held.queue.append(entry) }
                (held.state, held.finished) = (state ?? held.state, held.finished || ends)
            }
            sequence(state: false) { owns in publishing.withLock { $0.queue.next(&owns) } }.forEach { event in
                switch event {
                case let event?: output.yield(event)
                case nil: output.finish()
                }
            }
        }
        return (expiry, { publish($0, false) }, { publish($0.map(Self.failed(failure:)), true) })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SessionRegistry {
    public nonisolated func launch(
        _ installation: Installation, instance selected: ProcessInstance? = nil, within deadline: Duration? = nil, opening documents: [URL] = [], with parameters: [String: AppleEventValue] = [:],
        options: LaunchOptions = .init()
    ) -> some AsyncSequence<LaunchEvent, Never> & Sendable {
        let (events, output) = AsyncStream<LaunchEvent>.makeStream()
        let limit = deadline ?? foregroundPermit.limit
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
        let launch = { @Sendable () async in
            func matchesInstallation(_ identifier: String?) -> Bool { identifier == installation.identifier }
            do throws(AutomationError) {
                try requireTime()
                let running = selected == nil ? try await AutomationError.catching { try await installation.runningInstances(by: expiry) } : []
                try requireTime()
                let destination: RunningApplication? =
                    switch (selected, options.createsNewInstance, running.count) {
                    case (let process?, false, _) where !options.configuresProcess: try self.instance(process, matching: matchesInstallation)
                    case (.some, _, _): throw .alreadyRunning
                    case (nil, false, 2...): throw .ambiguousInstances(running)
                    case (nil, false, 1) where !parameters.isEmpty && !options.configuresProcess: running.first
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
                                try await installation.open(documents: workspaceDocuments, existing: running, by: expiry, stateRestoration: options.stateRestoration, configure: options.apply)
                            }
                        }
                    try requireTime()
                    let created = destination == nil && !running.contains(instance)
                    let installed: Result<Bool, SecurityError>? = created ? nil : await Result(catching: RunningCode.process(instance.process).matchesStaticCode)
                    try requireTime()
                    emit(.launched(instance: instance.process, identifier: installation.identifier, created: created, replacedOnDisk: installed?.success == false))
                    emit(installed?.failure.flatMap { failure in failure[case: \.status]?.0.code == errSecCSUnsigned ? nil : .failed(failure: .event(ApplicationError(failure))) })
                    try await self.withSession(for: instance.process, matching: matchesInstallation, requiring: requireTime) { session async throws(AutomationError) in
                        await session.addOpenCommandDocuments(workspaceDocuments)
                        let isRunning = try await session.launchState(until: expiry, clock: clock, requiring: requireTime, emitting: emit).running != nil
                        try requireTime()
                        let activation = options.activates && isRunning ? await Result { () async throws(AutomationError) in try await session.activate(clock: clock, until: expiry) } : nil
                        emit(activation.map { .activated(activation: EncodedResult($0)) })
                        try requireTime()
                        emit(await session.deliver(isRunning ? request : nil, by: expiry))
                        try requireTime()
                        emit(isRunning ? .state(state: await session.update(reconciling: created || !options.activates)) : nil)
                    }
                }
                let hold: (value: Result<Void, AutomationError>, released: AutomationError?) =
                    try await options.activates
                    ? (Result(catching: start), nil)
                    : self.foregroundPermit.holding(
                        excluding: { application in
                            switch destination {
                            case let app?: app.matches(application)
                            case nil: installation.runs(application) && (!options.createsNewInstance || !running.contains { $0.matches(application) })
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
        _ = await Task.withDeadline(at: initial.isReady || Task.isCancelled ? clock.now : end, clock: clock) {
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
        let end = min(expiry, clock.now.advanced(by: policy.requests.messagingTimeout))
        await Self.launchState(initial: state, updates: states(), until: end, clock: clock, emitting: emit) { [self] in
            let asked = accessibility.currentInstant()
            let role =
                asked < end
                ? await Result { () async throws(AccessibilityError) in
                    try await applicationRoot.access(timeout: asked.duration(to: end), startingAt: asked) { raw throws(AccessibilityError) in try raw.role }
                } : nil
            return role?.success.flatMap(\.self) == nil ? false : await recordAccessibilityReply(true, asked: asked, until: end)
        }
        let updates = states()
        let reported = await Task.withDeadline(at: expiry, clock: clock) { await updates.first { state in state.exited?.reportPending != true } }
        let reached = reported.flatMap(\.self) ?? state
        emit(.state(state: reached))
        return reached
    }

    fileprivate func deliver(_ request: RunningApplication.OpenRequest?, by deadline: ContinuousClock.Instant) async -> LaunchEvent? {
        switch request {
        case nil: return nil
        case let request?:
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
